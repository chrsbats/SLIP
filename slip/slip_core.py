"""Start with execute, evaluate and operands. Follow the same call two ways:

    >>> from slip.slip_syntax import parse
    >>> scope = language_scope()
    >>> prefix, infix = bind(parse("add 5 1; 5 + 1"), scope).stacks
    >>> prefix == [add, 5, 1]
    True
    >>> infix[1].target is add
    True
    >>> evaluate(prefix[::-1], scope), evaluate(infix[::-1], scope)
    (6, 6)

Binding saves terms in source order. Each evaluation pops its own reversed
copy. A prefix call starts with no arguments; a pipe starts with the result
on its left. Both calls reach the same Python function with the same values.
"""

import inspect
import operator
import re
import struct
import weakref
from collections import UserList
from collections.abc import Mapping, MutableMapping, Sequence
from contextlib import ExitStack
from contextvars import ContextVar
from dataclasses import dataclass, field, fields, replace
from enum import Enum
from functools import partial
from types import MethodType
from uuid import uuid4

from .slip_resolvers import (
    OWNED, PRIVATE, Resolver, ShadowList, WorkingRoot, active_services, check_read, check_write,
    clone_data, current_owner, reading, shadow_write,
)
from .slip_persistence import (
    metadata as read_metadata, metadata_changed, metadata_field,
    object_identity, same_record, stored_id,
)


_MISSING = object()


# Execution: a block returns the result of its last expression.


def execute(code, scope):
    result = None
    saved = code.prepared(scope)
    for index, expression in enumerate(code if saved is None else saved):
        try:
            prepared = convert(expression, scope) \
                if saved is None else expression
            result = evaluate(prepared[::-1], scope)
        except Exception as error:
            location = dict(code.locations[index]) \
                if index < len(code.locations) else {}
            location["file"] = code.source_path or scope.meta.get(
                "source_path", "<script>",
            )
            lines = code.source_text.splitlines()
            line = location.get("line", 0)
            location["source"] = lines[line - 1] \
                if 0 < line <= len(lines) else ""
            if not getattr(error, "slip_trace", None):
                error.slip_trace = []
                error.error_token = {
                    key: location[key] for key in ("line", "col", "text")
                    if key in location
                }
            error.slip_trace.append(location)
            raise
    return result


def evaluate(stack, scope, first=_MISSING):
    """Read the head once, then pass its result down the pipeline."""
    last = first
    # Updates such as `i: + 1` already supply the first value.
    if first is _MISSING:
        if not stack:
            return None
        head = stack.pop()
        match head:
            case Get():
                last = head.read(scope)
                if head.selects_function and callable(last) \
                        and not isinstance(last, (Mapping, Sequence)):
                    last = invoke(last, [], scope, stack)
            case SetName() | Write():
                last = head(scope, stack)
            case _ if callable(head):
                last = head(*operands([], stack, scope))
            case _ if isinstance(head, _IMPLICIT):
                if isinstance(head, Pipe):
                    raise TypeError("Pipe requires a left input")
                # A prefix context reader precedes its function.
                last = invoke(stack.pop(), [], scope, stack, context=head)
            case _:
                last = head

    while stack:
        pipe = stack.pop()
        if not isinstance(pipe, Pipe):
            raise TypeError(f"Expected a pipe, got {pipe!r}")
        prepared = pipe.prepared
        if prepared is None:
            if pipe.reader is not None:
                last = invoke(pipe.reader(scope), [last], scope, stack)
                continue
            # A shared alias may have acquired a new target since binding.
            prepared = pipe.bind(scope)
        function, context = prepared
        if context is None:
            last = function(*operands([last], stack, scope))
        else:
            last = invoke(function, [last], scope, stack, context=context)
    return last


def operands(args, stack, scope):
    """Append positional arguments through the next pipe or group end."""
    while stack and not isinstance(stack[-1], Pipe):
        term = stack.pop()
        args.append(term.read(scope) if isinstance(term, Get) else term)
    return args


def add(left, right):
    if is_list(left):
        return [*left, *right] if is_list(right) else [*left, right]
    return left + right


def is_list(value):
    return isinstance(value, Sequence) and not isinstance(
        value, (str, bytes, bytearray),
    )


def read(value, scope):
    return value.read(scope) if isinstance(value, Get) else value


# Prepared terms: a Get reads one value; a Pipe starts the next call.


@dataclass(eq=False)
class Get:
    read: object
    selects_function: bool = False


@dataclass
class Context:
    """Read implicit arguments for the next function in the expression."""
    read: object


@dataclass(init=False)
class Pipe:
    """Read a live target or retain a function and its argument reader."""
    _target: object
    _reader: object
    prepared: tuple[object, Context | None] | None = field(
        default=None, compare=False, repr=False,
    )

    def __init__(self, target=None, reader=None):
        self._target = target
        self._reader = reader

    @property
    def reader(self):
        return self._reader

    @reader.setter
    def reader(self, read):
        self._reader = read
        self.prepared = None

    @property
    def target(self):
        return self._target

    @target.setter
    def target(self, function):
        self._target = function
        self.prepared = None

    def bind(self, scope):
        if self._reader is None and self.prepared is None:
            self.prepared = self._target, call_context(self._target, scope)
        return self.prepared


_IMPLICIT = (Context, Pipe)


# A function can ask for the caller's Scope or take over the operand stack.


def invoke(function, args, scope, stack=None, *, context=_MISSING):
    """Call a function supplied as a value, possibly a pipe alias."""
    if isinstance(function, Pipe):
        function = function.target
    if context is _MISSING:
        context = call_context(function, scope)
    if context is None:
        return function(*operands(args, stack, scope))
    keywords = context.read(args, stack, scope)
    return function(*args, **keywords)


@Context
def scope_arguments(args, stack, scope):
    operands(args, stack, scope)
    return {"scope": scope}


@Context
def stack_arguments(args, stack, scope):
    return {"stack": stack if stack is not None else []}


@Context
def lazy_arguments(args, stack, scope):
    return {"scope": scope, "stack": stack if stack is not None else []}


# Control flow: the function decides which operands to read and blocks to run.


def conditional(*values, stack, scope):
    if len(values) > 3:
        raise TypeError("if takes a condition and one or two branches")
    if not values and not stack:
        raise TypeError("Expected at least 1 arguments, got 0")
    condition = values[0] if values else read(stack.pop(), scope)
    # A host call supplies values. Source branches are still unevaluated.
    branches = list(values[1:])
    supplied = len(branches)
    while len(branches) < 2 and stack and not isinstance(stack[-1], Pipe):
        branches.append(stack.pop())
    if not branches:
        raise TypeError("Expected at least 2 arguments for if")
    accepted = execute(condition, scope) if isinstance(condition, Code) \
        else condition
    index = 0 if accepted else 1
    if index >= len(branches):
        return None
    selected = branches[index]
    if index >= supplied:
        selected = read(selected, scope)
    return execute(selected, scope) if isinstance(selected, Code) else selected


def while_loop(condition, body, *, scope):
    if body.prepared(scope) is None:
        names = local_names(body)
        if condition.prepared(scope) is None:
            condition = bind_expressions(condition, scope, names)
        body = bind_expressions(body, scope, names=names)
    elif condition.prepared(scope) is None:
        condition = bind_expressions(
            condition, scope, local_names(body._symbols()),
        )
    result = None
    while execute(condition, scope):
        result = execute(body, scope)
    return result


def logical(name, first=_MISSING, second=_MISSING, *, stack, scope):
    if first is _MISSING:
        if not stack or isinstance(stack[-1], Pipe):
            raise TypeError(f"{name} requires a left operand")
        first = read(stack.pop(), scope)
    if second is _MISSING and (not stack or isinstance(stack[-1], Pipe)):
        raise TypeError(f"{name} requires a right operand")
    if bool(first) == (name == "and"):
        return read(stack.pop(), scope) if second is _MISSING else second
    if second is _MISSING:
        stack.pop()
    return first


logical_and = partial(logical, "and")
logical_or = partial(logical, "or")


# Binding: turn symbolic rows into the lists that evaluate consumes.
# In `x + 1`, capture the operation behind + and read parameter x at each call.


def bind(code, scope, locals=None, *, shadowed=(), dynamic=False):
    """Bind an independently editable Code value in its definition Scope."""
    if code.prepared(scope) is not None:
        return code
    names = tuple(p.name for p in locals.parameters) \
        if isinstance(locals, Sig) else tuple(locals or ())
    shadowed = (*shadowed, _MISSING) if dynamic else tuple(shadowed)
    template = bind_expressions(code, scope, names, shadowed)
    return template.literal((names, shadowed))


def bind_expressions(code, scope, parameters=(), shadowed=(), *, names=None):
    """Discover declarations first, then resolve each expression in order."""
    # A caller may still hold any raw row. Only unexposed literals already
    # have a private snapshot that can safely back the prepared lists.
    code = code._snapshot if code._rows is None else code_value(code)
    if names is None:
        if isinstance(parameters, Sig):
            parameters = (p.name for p in parameters.parameters)
        names = local_names(code, set(parameters or ()))
    shadowed = set(shadowed)
    blocks = []

    body = discover(code, scope, names, shadowed, blocks)
    # A later binder can shadow a capture in an earlier nested block.
    for block, local, rows in blocks:
        block._stacks = [
            convert(source, scope, local, shadowed=shadowed, discovered=row)
            for source, row in zip(block, rows)
        ]
    return body


def convert(source, scope, locals=None, *, shadowed=(), dynamic=False,
            discovered=None):
    """Resolve symbols into a flat row of values, getters and functions."""
    # Top-level statements bind individually, in execution order.
    if dynamic:
        shadowed = {*shadowed, _MISSING}
    if discovered is None:
        discovered = discover_row(source, scope, locals, shadowed)
    row, head, bare = discovered

    def path(term):
        return convert_path(term, scope, locals, shadowed=shadowed)

    # An operation needing implicit arguments emits its reader first.
    result = []

    def resolve(i, symbol):
        value = row[i]
        match symbol:
            case Group():
                return Get(partial(execute, value))
            case Code() if locals is not None:
                # Edited blocks must still read enclosing parameters live.
                binding = tuple(locals), tuple(shadowed)
                return Get(lambda scope: value.literal(binding))
            case Sig(where=None, return_annotation=None, logic=None, types=[]) \
                    if all(not p.is_typed for p in value.parameters):
                # A plain binder needs fresh parameter records, no syntax walk.
                names = tuple(p.name for p in value.parameters)
                return Get(lambda scope: Sig(names, value.rest))
            case Sig() | PathLiteral():
                # The result is editable data, never the prepared source term.
                return Get(lambda scope: code_value(value))
            case Collection(kind=kind):
                make = {"dict": make_dict, "list": make_list}.get(kind)
                if make is None:
                    make = partial(make_bytes, kind)
                return Get(partial(make, value))
            case Template():
                fields = [
                    Get(partial(execute, part)) if isinstance(part, Code)
                    else part for part in value
                ]
                return Get(partial(interpolate, fields))
            case MultiPath():
                puts = [setter(path(p)) for p in symbol.paths]
                result.append(lazy_arguments)
                return partial(assign_many, puts)
            case Path() if not isinstance(value, Path):
                captured = capture(symbol, value, scope, shadowed)
                if i == head and type(captured) is Get:
                    captured.selects_function = not bare
                return captured
            case Path(mode=mode):
                location = path(symbol)
                if location.keys and isinstance(location.keys[0], Locator):
                    if mode in ("set", "post", "del"):
                        result.append(lazy_arguments)
                    return resource_operation(location, scope, mode == "pipe")
                if mode == "set":
                    write = bind_write(location)
                    write.update = i + 1 < len(row) and is_pipe(row[i + 1])
                    return write
                if mode == "del":
                    if len(source) != 1:
                        raise SyntaxError(
                            "del-path cannot be part of a larger expression",
                        )
                    result.append(scope_arguments)
                    return bind_delete(location)
                read = path_access(location)
                if mode == "pipe":
                    return Pipe(reader=read)
                return Get(read, selects_function=i == head and not bare)
            case _:
                return value

    for i, symbol in enumerate(source):
        value = resolve(i, symbol)
        if i == head:
            if type(value) is Get:
                if bare and value.selects_function:
                    value = Get(value.read)
            elif callable(value):
                if bare or isinstance(value, (Mapping, Sequence)):
                    value = Get(lambda scope, fn=value: fn)
                elif (reader := call_context(value, scope)) is not None:
                    result.append(reader)
        result.append(value)
    return result


# Discovery: a call like `foreach {x} items [...]` can introduce a local x.
# Passing foreach as an argument cannot. Identify calls before taking captures.


def discover(code, scope, names, shadowed, blocks):
    """Keep the references used to identify binders for resolution."""
    body = Code(code)
    body.template = False
    rows = [
        discover_row(row, scope, names, shadowed, body, blocks)
        for row in body
    ]
    blocks.append((body, names, rows))
    return body


def discover_row(source, scope, locals, shadowed, owner=None, blocks=None):
    """Find the prefix position, pipe aliases and names introduced by calls."""
    def nested(code, *, isolated=False, template=True):
        if owner is None:
            return bind_expressions(code, scope, locals, shadowed)
        names = local_names(code, locals.copy()) if isolated else locals
        child = discover(code, scope, names, shadowed, blocks)
        if template and child.template:
            owner.template = True
        return child

    row = list(source)
    head = 0
    prefix = None
    for i, value in enumerate(source):
        target = None
        match value:
            case MultiPath() | Path(mode="set" | "post" | "del"):
                if i == head:
                    head += 1
                continue
            case Path():
                row[i], target = resolve_word(value, scope, locals)
            case Group():
                if owner is not None and injection(value):
                    owner.template = True
                row[i] = nested(value)
            case Code() if locals is not None:
                row[i] = nested(value)
            case Collection(code=items):
                row[i] = nested(items, isolated=True)
            case Template(parts=parts):
                row[i] = [
                    nested(part, isolated=True, template=False)
                    if isinstance(part, Code) else part for part in parts
                ]
            case Pipe():
                target = function_target(value, piped=True)
                if value.reader is not None:
                    target = _MISSING
                elif target is not None:
                    value.bind(scope)
            case _ if i == head and type(value) is not Get:
                target = value
        if owner is None:
            continue
        if i and is_pipe(row[i]):
            # Even a lone pipe after a destination can update an old value.
            binding_names(target, source, i, head, shadowed, piped=True)
        elif i == head:
            prefix = target
    # Only now do we know if the next word was an alias. In `f |g`, f
    # supplies a value; in `x: f arg`, f can introduce names in this scope.
    bare = head + 1 < len(row) and is_pipe(row[head + 1])
    if owner is not None and head + 1 < len(row) and not bare:
        binding_names(prefix, source, head, head, shadowed)
    return row, head, bare


def resolve_word(path, scope, locals):
    """Return the prepared term and its possible binder (unknown or data included)."""
    if len(path.keys) != 1 or type(path.keys[0]) is not str:
        return path, _MISSING
    key = path.keys[0]
    found = lexical(key, scope, locals)
    piped = path.mode == "pipe"
    alias = isinstance(found, Pipe)
    if piped and alias:
        raise TypeError("Cannot explicitly pipe an already piped alias")
    function = function_target(found, piped=alias)
    if function is not None:
        return (Pipe(function) if piped else found), function
    read = operator.attrgetter("root") if key == "/" else \
        named_access(key, key.startswith("."))
    if piped or alias:
        return Pipe(reader=read), _MISSING
    unknown = found is _MISSING or isinstance(found, Get)
    return Get(read), _MISSING if unknown else None


def local_names(code, names=None):
    """Collect names before capture, including writes later in a loop body.

    Groups and ordinary blocks share this set. It records no destinations:
    e.g. [x, box.x, .x] still needs three distinct setters.
    """
    if names is None:
        names = set()
    for expression in code:
        for term in expression:
            if isinstance(term, Path) and term.mode == "set":
                if len(term.keys) == 1 and isinstance(term.keys[0], str):
                    names.add(term.keys[0])
            elif isinstance(term, MultiPath):
                names.update(path.keys[0] for path in term.paths
                             if len(path.keys) == 1
                             and isinstance(path.keys[0], str))
            elif isinstance(term, Code):
                local_names(term, names)
    return names


def binding_names(function, expression, index, head, names, *, piped=False):
    """A binder declares which argument supplies the names it introduces."""
    if function is _MISSING:
        names.add(_MISSING)
        return
    if not callable(function):
        return
    position = getattr(function, "meta", {}).get("binds")
    if position is None:
        return
    if type(position) is not int or position < 0:
        raise ValueError("binds must name a nonnegative argument index")
    if piped and position == 0:
        # A pipe gets its first argument from the left. Only a bare input
        # can supply a signature we know without running the preceding call.
        value = expression[head] if index == head + 1 else None
    else:
        offset = index + position + (0 if piped else 1)
        value = expression[offset] if offset < len(expression) else None
    if isinstance(value, Sig):
        names.update(p.name for p in value.parameters)
    else:
        names.add(_MISSING)  # The binding signature is supplied at runtime.


def is_pipe(term):
    match term:
        case Pipe():
            return True
        case Path(mode=m):
            return m not in ("get", "set", "post", "del")
    return False


def capture(symbol, value, scope, shadowed):
    """Keep a known callable unless a nearer binding can take its place."""
    name = symbol.keys[0]
    shadowable = name in shadowed or _MISSING in shadowed
    match value:
        case Get():
            return value
        case Pipe():
            if value.reader is not None:
                return value
            if not shadowable:
                value.bind(scope)
                return value
            # An alias captures the pipe itself; explicit |op captures op.
            target = value if symbol.mode == "get" else value.target
            return Pipe(reader=partial(captured_value, name, target, scope))
        case _ if shadowable:
            return Get(partial(captured_value, name, value, scope))
        case _:
            return value


def captured_value(name, captured, definition, scope):
    """Check the receiving frame first, never follow a rebound outer name."""
    current = scope
    seen = None
    while current is not None:
        value = _local_value(local_bindings(current), name)
        if value is not _MISSING:
            return dereference(value, scope)
        if current is definition:
            break
        parent = current.parent
        if parent is definition:
            break
        # Only an intervening frame needs a walk to the lexical boundary.
        if seen is None:
            seen = set()
            root = definition.root
        seen.add(id(current))
        current = parent
        if current is root:
            break
        if id(current) in seen:
            raise ValueError("Cyclic prototype chain")
    return captured


def lexical(key, scope, locals):
    """Look up a possible capture once. Never follow a live reference."""
    if key.startswith(".") or (locals and key in locals):
        return _MISSING
    try:
        return scope.lookup(key)
    except KeyError:
        return _MISSING


def is_function(value):
    return function_target(value) is not None


def function_target(value, piped=None):
    if piped is None:
        piped = isinstance(value, Pipe)
    if piped:
        value = value.target
    if callable(value) and not isinstance(value, (Mapping, Sequence)):
        return value


def injection(group):
    if len(group) == 1 and group[0]:
        head = group[0][0]
        if isinstance(head, Path) and head.keys in (["inject"], ["splice"]):
            return head.keys[0]


# Native signatures tell us which implicit arguments a function needs.


def call_context(function, scope):
    """Only keyword-only context injection depends on the Python signature."""
    bound = getattr(function, "_slip_context", None)
    if bound is not None:
        return bound
    # Each method lookup creates a new bound object. Its signature belongs
    # to the implementation, distinct from the unbound function's signature.
    if type(function) is MethodType:
        owner = function.__func__
        key = (id(owner), "bound")
    else:
        owner = function
        key = id(function)
    signatures = scope.signatures
    cached = signatures.get(key)
    if cached is not None and cached[0]() is owner:
        return cached[1]
    if inspect.isbuiltin(function) and function.__self__ is not None \
            and not inspect.ismodule(function.__self__):
        # Built-in methods expose no stable __func__.
        return bind_context(function)
    context = bind_context(function)

    def discard(reference):
        if signatures.get(key, (None,))[0] is reference:
            del signatures[key]

    try:
        signatures[key] = weakref.ref(owner, discard), context
    except TypeError:
        pass  # Some native callables cannot be weakly referenced.
    return context


def bind_context(function):
    if inspect.iscoroutinefunction(function) or inspect.iscoroutinefunction(
        getattr(function, "__call__", None),
    ):
        raise TypeError("Async functions are unsupported by synchronous SLIP")
    parameters = inspect.signature(function).parameters.values()
    keywords = {p.name for p in parameters if p.kind == p.KEYWORD_ONLY}
    if "stack" in keywords:
        return lazy_arguments if "scope" in keywords else stack_arguments
    if "scope" in keywords:
        return scope_arguments


# Scopes: look in the current frame first, then follow its parent.

_CONTEXT_KEYS = ("source_dir", "imports")


class Scope(MutableMapping):
    building_dict = False

    def __init__(self, values=(), parent=None, caller=None, *,
                 _inherit_keys=_CONTEXT_KEYS):
        self.bindings = dict(values)
        if "meta" in self.bindings:
            raise ValueError("meta is reserved for scope metadata")
        self.meta = {"parent": parent, "caller": caller, "type-id": id(self)}
        if not isinstance(parent, Scope):
            self.effects = []
            self.signatures = {}
            return
        self.effects = parent.effects
        self.signatures = parent.signatures
        self.inherit(parent, _inherit_keys)

    def inherit(self, source, keys=_CONTEXT_KEYS):
        if type(source) is Scope and type(source.meta) is dict:
            for key in keys:
                value = source.meta.get(key, _MISSING)
                if value is not _MISSING:
                    self.meta[key] = value
        else:
            # Host reads can change subsequent fields, even on overwrite.
            for key in _CONTEXT_KEYS:
                if key in source.meta:
                    self.meta[key] = source.meta[key]

    def __getitem__(self, key):
        return self.lookup(scope_key(key))

    def lookup(self, key):
        if key == "meta":
            return self.meta
        if key == "__slip__":
            raise KeyError(key)
        try:
            if "lexical" in self.meta:
                # run-with borrows a receiver, including its prototype.
                return member_value(self.bindings, key, scope=self)
            return self.bindings[key]
        except KeyError:
            return inherited_value((self, self.meta, True), key, self)

    def __setitem__(self, key, value):
        self.bind_name(scope_key(key), value)

    def bind_name(self, key, value):
        if key == "this" and not self.building_dict:
            raise SyntaxError("`this` is reserved for resolver transactions")
        borrowed = "lexical" in self.meta
        if borrowed and type(self.bindings) in OWNED:
            check_write(self.bindings)
        self.bindings[key] = value
        if borrowed:
            metadata_changed(self.bindings, key)
        return value

    def __delitem__(self, key):
        self.delete_name(scope_key(key))

    def delete_name(self, key):
        if key == "this":
            raise SyntaxError("`this` is reserved for resolver transactions")
        borrowed = "lexical" in self.meta
        if borrowed and type(self.bindings) in OWNED:
            check_write(self.bindings)
        del self.bindings[key]
        if borrowed:
            metadata_changed(self.bindings, key)

    def __iter__(self):
        return iter(self.bindings)

    def __len__(self):
        return len(self.bindings)

    def __contains__(self, key):
        return member_owner((self, self.meta, True), key, self) is not None

    def __eq__(self, other):
        return self is other

    @property
    def parent(self):
        return self.meta["parent"]

    @parent.setter
    def parent(self, parent):
        self.meta["parent"] = parent

    @property
    def root(self):
        scope = self
        seen = set()
        while isinstance(parent := scope.parent, Scope):
            if id(scope) in seen:
                raise ValueError("Cyclic prototype chain")
            seen.add(id(scope))
            scope = parent
        return scope


def local_bindings(scope):
    """Find the frame's own mapping without following inherited names."""
    local = scope.bindings
    while isinstance(local, Scope):
        local = local.bindings
    return local


def make_scope(values=()):
    if is_scope(values):
        return values
    result = values if isinstance(values, MutableMapping) else dict(values)
    if "meta" in result:
        raise ValueError("meta is reserved for scope metadata")
    if type(result) in OWNED:
        check_write(result)
    result["meta"] = {"parent": None, "caller": None,
                      "type-id": uuid4().int, "name": None}
    metadata_changed(result, "meta")
    return result


def scope_metadata(value, *, reflect=_MISSING, mapping=False):
    if isinstance(value, Scope):
        return value.meta
    return _mapping_metadata(value, reflect, mapping=mapping)


def scope_parts(value, known=None, *, frame=None):
    """A classified mapping is either a native frame or a data mapping."""
    if known and value is known[0]:
        return known
    if frame or (frame is None and isinstance(value, Scope)):
        return value, value.meta, True
    return value, _mapping_metadata(value, mapping=frame is False), False


def _mapping_metadata(value, reflect=_MISSING, *, mapping=False):
    backing = value.data if type(value) is ScopeMetadata else value
    metadata, serialized = read_metadata(backing, mapping=mapping)
    # The marker can be shared. Its lexical environment belongs to this read.
    if serialized and reflect is not _MISSING:
        return ScopeMetadata(value, reflect, metadata)
    return metadata


def is_scope(value):
    return scope_metadata(value) is not None


def _local_value(bindings, name):
    """Only plain dicts guarantee that get respects key visibility."""
    if type(bindings) is dict:
        return bindings.get(name, _MISSING)
    return bindings[name] if name in bindings else _MISSING


def _lexical_scopes(scope, root=None):
    pending, seen = [scope], set()
    while pending:
        current = pending.pop()
        if not isinstance(current, Scope) or id(current) in seen:
            continue
        seen.add(id(current))
        lexical = _local_value(current.meta, "lexical")
        if lexical is not _MISSING:
            pending.append(lexical)
        elif current is not root:
            pending.append(current.parent)
        if isinstance(current.bindings, Scope):
            # A targeted execution namespace precedes the overlay's caller.
            pending.append(current.bindings)
        else:
            yield current


def _prototype_binding(name, scope, known=None, *, root=None):
    for current in _lexical_scopes(scope, root):
        value = _local_value(current.bindings, name)
        if value is _MISSING:
            continue
        parts = scope_parts(value, known)
        if parts[1] is not None or "lexical" not in current.meta:
            return parts
    return _MISSING, None, False


def scope_parent(value, scope=None):
    metadata = scope_metadata(value)
    if metadata is None:
        return None
    return _reflected_parent(metadata, scope)


def scope_chain(current, scope, known=None, *, lookup=False):
    """Walk from a classified receiver, resolving only its parents."""
    if current[1] is None:
        return
    yield current
    # A local hit never traverses a link or needs cycle tracking.
    seen = {object_identity(current[0])}
    while True:
        value, metadata, frame = current
        if lookup and frame:
            scope = value
            parent = value.parent
            if isinstance(parent, Scope):
                current = parent, parent.meta, True
            else:
                current = _resolve_parent(parent, scope, known, root=value)
        else:
            parent = metadata_field(metadata, "parent")
            current = _resolve_parent(parent, scope, known)
        if current[1] is None:
            return
        identity = object_identity(current[0])
        if identity in seen:
            raise ValueError("Cyclic prototype chain")
        seen.add(identity)
        yield current


def inherited_value(current, name, scope):
    chain = scope_chain(current, scope, lookup=True)
    next(chain)  # The local read already missed.
    for value, metadata, frame in chain:
        if frame and type(value).lookup is not Scope.lookup:
            return value.lookup(name)
        try:
            if frame and "lexical" in metadata:
                return member_value(value.bindings, name, scope=value)
            return (value.bindings if frame else value)[name]
        except KeyError:
            continue
    raise KeyError(name)


def _resolve_parent(parent, scope, known=None, *, root=None):
    """Resolve the parent once, retaining metadata and native frame status."""
    if isinstance(parent, str):
        if not parent:
            raise TypeError("Expected a prototype name")
        if scope is None:
            raise ValueError("Prototype lookup requires an execution scope")
        parts = _prototype_binding(parent, scope, known, root=root)
        if parts[0] is _MISSING:
            result = make_scope()
            data = result["meta"]
            data["name"] = parent
            if root is None:
                root = scope.root
            root.bind_name(parent, result)
            return result, data, False
        if parts[1] is None:
            raise TypeError(f"Expected scope prototype: {parent}")
        return parts
    if parent is None:
        return None, None, False
    parts = (parent, _mapping_metadata(parent), False) if root is not None \
        else scope_parts(parent, known)
    if parts[1] is None:
        raise TypeError("Expected a Scope parent or prototype name")
    return parts


def same_scope(current, known):
    """An exact match reuses the known parts; aliases can share an ID."""
    if current is known:
        return True
    left, left_meta, _ = current
    right, right_meta, _ = known
    if same_record(left, right):
        return True
    if left_meta is None or right_meta is None:
        return False
    identity = metadata_field(left_meta, "type-id")
    return identity is not None \
        and identity == metadata_field(right_meta, "type-id")


def _checked_parent(child, parent, scope):
    if parent is None:
        return None
    known = scope_parts(parent, child)
    if known[1] is None:
        raise TypeError("Expected a Scope parent")
    for ancestor in scope_chain(known, scope, child):
        if same_scope(ancestor, child):
            raise ValueError("Cyclic prototype chain")
    return known


def set_scope_parent(value, parent, scope=None, *, once=False):
    if type(value) in OWNED:
        check_write(value)
    frame = isinstance(value, Scope)
    metadata = value.meta if frame else _mapping_metadata(value, scope)
    if metadata is None:
        raise TypeError("Expected a Scope")
    if once and _reflected_parent(metadata, scope) is not None:
        raise ValueError("Inheritance may only be set once")
    if isinstance(metadata, ScopeMetadata):
        metadata["parent"] = parent
        return
    _checked_parent((value, metadata, frame), parent, scope)
    metadata["parent"] = parent
    metadata_changed(metadata, "parent")


def _set_named_parent(metadata, known, scope):
    metadata_changed(metadata, "prototype")
    if known is None:
        metadata.pop("prototype", None)
        return
    name = metadata_field(known[1], "name")
    if isinstance(name, str) and name:
        if same_scope(_prototype_binding(name, scope, known), known):
            metadata["prototype"] = name
            return
        shadowed = {name}
    else:
        shadowed = set()

    # Only the first visible binding of each name can identify the parent.
    for current in _lexical_scopes(scope):
        bindings = current.bindings
        overlay = "lexical" in current.meta
        for key in bindings:
            if not isinstance(key, str) or not key or key in shadowed:
                continue
            candidate = scope_parts(bindings[key], known)
            if overlay and candidate[1] is None:
                continue
            if same_scope(candidate, known):
                metadata["prototype"] = key
                return
            shadowed.add(key)
    raise ValueError("Stored prototypes require a bound name")


class ScopeMetadata(MutableMapping):
    """Runtime metadata access over one object's serialized Scope marker."""

    def __init__(self, value, scope, data):
        self.value, self.scope = value, scope
        self.data = data

    def __getitem__(self, key):
        if key == "parent":
            return _reflected_parent(self.data, self.scope)
        if key == "caller":
            return self.data.get(key)
        if key == "type-id":
            return metadata_field(
                self.data, key, stored_id(self.value, id(self.value)),
            )
        return self.data[key]

    def __setitem__(self, key, value):
        if type(self.data) in OWNED:
            check_write(self.data)
        if key == "parent":
            child = self.value, self.data, False
            known = _checked_parent(child, value, self.scope)
            _set_named_parent(self.data, known, self.scope)
        else:
            self.data[key] = value
            metadata_changed(self.data, key)

    def __delitem__(self, key):
        if type(self.data) in OWNED:
            check_write(self.data)
        if key == "parent":
            _set_named_parent(self.data, None, self.scope)
        else:
            del self.data[key]
            metadata_changed(self.data, key)

    def __iter__(self):
        return iter(dict.fromkeys(("parent", "caller", "type-id", *self.data)))

    def __len__(self):
        return sum(1 for _ in self)


def _reflected_parent(metadata, scope):
    if isinstance(metadata, ScopeMetadata):
        metadata = metadata.data
    return _resolve_parent(metadata_field(metadata, "parent"), scope)[0]


def local_items(value, metadata=_MISSING, frame=None):
    if metadata is _MISSING:
        _, metadata, frame = scope_parts(value)
    if frame:
        return value.bindings.items()
    if metadata is not None:
        return visible_items(value)
    return value.items()


def visible_items(value):
    for key, item in value.items():
        if key not in ("meta", "__slip__"):
            if type(item) in _CHECK_READ:
                check_private_read(item)
            yield key, item


def _scope_keys(value):
    _, metadata, frame = scope_parts(value)
    if metadata is None:
        return None
    keys = value.bindings if frame else value.keys()
    return (key for key in keys if key not in ("meta", "__slip__"))


def local_keys(value):
    keys = _scope_keys(value)
    return value.keys() if keys is None else keys


def iterate(value):
    keys = _scope_keys(value)
    return iter(value) if keys is None else keys


def length(value):
    keys = _scope_keys(value)
    return len(value) if keys is None else sum(1 for _ in keys)


def has_member(value, key, scope=None):
    parts = scope_parts(value)
    if parts[2] and type(value).__contains__ is not Scope.__contains__:
        return key in value
    return member_owner(parts, key, scope) is not None


def member_owner(parts, key, scope):
    """Locate a field without fetching it, respecting host lookup overrides."""
    value, metadata, _ = parts
    if metadata is None:
        return parts if key in value else None
    if type(key) is not str:
        key = scope_key(key)
    if key in ("meta", "__slip__"):
        return None
    override = None
    for current in scope_chain(parts, scope):
        value, metadata, frame = current
        if frame and not override and type(value).lookup is not Scope.lookup:
            override = current
        if frame and "lexical" in metadata:
            if has_member(value.bindings, key, scope):
                return override or current
        elif key in (value.bindings if frame else value):
            return override or current


# Symbolic values: Code keeps editable source separate from prepared rows.


class Code(UserList):
    """A literal shares a snapshot until someone asks for editable rows.

    Raw Code owns its rows. A literal starts with only a snapshot, then
    keeps both its private rows and the snapshot they were prepared from.
    """

    _edited_in = None
    _binding = None  # Only editable literals can rebind after an edit.

    def __init__(self, expressions=()):
        self._rows = list(expressions)
        self._snapshot = None
        self._stacks = None
        self.template = True
        self.source_path = getattr(expressions, "source_path", None)
        self.source_text = getattr(expressions, "source_text", "")
        self.locations = getattr(expressions, "locations", [])

    def literal(self, binding):
        value = Code.__new__(Code)
        value._snapshot = self
        value._rows = None
        value._binding = binding
        value.template = self.template
        value.source_path = self.source_path
        value.source_text = self.source_text
        value.locations = self.locations
        return value

    def _symbols(self):
        """Read-only input for preparing code in a different scope."""
        return self._snapshot if self._rows is None else self

    def __copy__(self):
        # A shallow copy shares rows, just like copying an ordinary list.
        value = type(self)(self)
        value._snapshot = self._snapshot
        value._edited_in = self._edited_in
        value._binding = self._binding
        if self._binding is None:
            value._stacks = self._stacks
        value.template = self.template
        return value

    @property
    def data(self):
        if self._rows is None:
            self._rows = [[code_value(item) for item in row]
                          for row in self._snapshot]
            self.template = True
        return self._rows

    @data.setter
    def data(self, rows):
        self._rows = rows

    def __iter__(self):
        return iter(self.data)

    def __getitem__(self, key):
        return self.data[key]

    def __len__(self):
        return len(self._snapshot if self._rows is None else self._rows)

    @property
    def stacks(self):
        return self.prepared()

    def prepared(self, scope=None):
        """Inspect saved work, or refresh edited Code for execution."""
        if self._binding is None:
            return self._stacks
        if self._rows is None:
            return self._snapshot._stacks

        # Even a row saved before the last execution can change again.
        if self._snapshot is not None:
            if not _same_syntax(self, self._snapshot):
                self._snapshot = None
            elif scope is None or self._edited_in is None or self._edited_in() is scope:
                return self._snapshot._stacks
        if scope is None:
            return None

        names, shadowed = self._binding
        self._snapshot = bind_expressions(
            self, scope, names, shadowed=shadowed,
        )
        self._edited_in = weakref.ref(scope)
        return self._snapshot._stacks


class Group(Code):
    pass


class IString(str):
    pass


@dataclass
class Template:
    parts: list


@dataclass
class Collection:
    kind: str
    code: Code


class Locator(str):
    """An unquoted scheme token, distinct from a quoted data key."""


class Navigation(Enum):
    PARENT = ".."
    CURRENT = "./"
    IDENTITY = "::"


@dataclass
class Path:
    keys: list
    mode: str = "get"
    options: Code | None = None
    # Converted paths retain the Python kinds of their bound keys.
    kinds: tuple = field(default=(), repr=False, compare=False)


@dataclass
class MultiPath:
    paths: list


@dataclass
class PathLiteral:
    path: Path

    def scope_key(self):
        path = self.path
        if (path.mode == "get" and len(path.keys) == 1
                and isinstance(path.keys[0], str)):
            return path.keys[0]
        return self


def scope_key(key):
    return key.scope_key() if isinstance(key, PathLiteral) else key


@dataclass
class Query:
    code: Code
    predicate: bool = False

    def matches(self, value, reference, scope, reads=None):
        if is_list(value):
            for index, item in enumerate(value):
                if type(item) is Resolver and reads is not None:
                    item.owner.hold_read(reads)
                if execute(self.code, Scope({".": item}, scope)):
                    yield (value, index, int), item
        elif execute(self.code, Scope({".": value}, scope)):
            yield reference, value


@dataclass
class Slice:
    start: Code | None = None
    end: Code | None = None

    def read(self, scope):
        start = execute(self.start, scope) if self.start else None
        end = execute(self.end, scope) if self.end else None
        return slice(start, end)


# Paths: prepare the steps once, then walk the current objects at each read.


def convert_path(path, scope, locals, *, shadowed=(), dynamic=False):
    if dynamic:
        shadowed = {*shadowed, _MISSING}

    def nested(code):
        if code is not None:
            return bind_expressions(code, scope, locals, shadowed)

    keys, kinds = [], []
    for key in path.keys:
        if isinstance(key, str):
            kind = str
        elif isinstance(key, Query):
            code = nested(key.code)
            if key.predicate:
                stacks = code.stacks
                first = stacks[0] if stacks else None
                if first and isinstance(first[0], Pipe):
                    first.insert(0, Get(partial(read_name, ".")))
                key = Query(code, True)
                kind = Query
            else:
                key = Get(partial(execute, code))
                kind = Get
        elif isinstance(key, Group):
            key = Get(partial(execute, nested(key)))
            kind = Get
        elif isinstance(key, Slice):
            key = Slice(nested(key.start) if key.start else None,
                        nested(key.end) if key.end else None)
            kind = Slice
        else:
            kind = Get if isinstance(key, Get) else type(key)
        keys.append(key)
        kinds.append(kind)
    options = None
    if path.options is not None and (
        path.mode == "del" or (keys and isinstance(keys[0], Locator))
    ):
        options = nested(path.options)
    return Path(keys, path.mode, options, tuple(kinds))


def path_access(path, *, write=False):
    """Bind a reader or locator. A direct name write needs no locator."""
    keys, kinds = path.keys, path.kinds
    by_value = Navigation.IDENTITY in keys
    if write and by_value:
        def reject(scope):
            raise PermissionError("Cannot write across an identity boundary: Identity paths are read-only")
        return reject

    if keys and keys[0] == "/":
        keys, kinds = keys[1:], kinds[1:]
        return lambda scope: walk(scope.root, keys, kinds, scope, write=write, by_value=by_value)
    if not keys or kinds[0] is not str:
        if keys and kinds[0] is Get:
            start, keys, kinds = keys[0].read, keys[1:], kinds[1:]
            return lambda scope: walk(start(scope), keys, kinds, scope,
                                      write=write, by_value=by_value)
        return lambda scope: walk(scope, keys, kinds, scope, write=write, by_value=by_value)

    name = keys[0]
    if write and name == "this" and len(keys) > 1:
        tail, tail_kinds = keys[1:], kinds[1:]

        def committed(scope):
            owner = current_owner.get()
            if owner is None or scope.lookup("this") is not owner.working:
                raise PermissionError("Committed writes require a resolver transaction")
            return walk(owner.working, tail, tail_kinds, scope, write=True)
        return committed
    return named_access(name, name.startswith("."), keys[1:], kinds[1:], write, by_value)


def named_access(name, relative, keys=(), kinds=(), write=False, by_value=False):
    if relative:
        if name != ".":
            keys = (name[1:], *keys)
            kinds = (str, *kinds)
        elif write and not keys:
            return lambda scope: (scope, name, str)
        name = "."
    if not keys:
        return None if write else partial(read_name, name)
    return lambda scope: walk(
        scope.lookup(name), keys, kinds, scope,
        (scope, name, str), write, by_value,
    )


def read_name(name, scope):
    return dereference(scope.lookup(name), scope)


def get_path(path, scope):
    return path_access(path)(scope)


def computed_kind(key):
    """Only a computed key needs classification during a walk."""
    for kind in (str, PathLiteral, Query, Slice, slice):
        if isinstance(key, kind):
            return kind
    return None


_selection_reads = ContextVar("selection_reads", default=None)


def walk(value, keys, kinds, scope, reference=None, write=False, by_value=False):
    """A location retains its container, key and bound key kind."""
    remaining = zip(keys, kinds)
    for position, (key, kind) in enumerate(remaining):
        if isinstance(value, Get):
            if write:
                raise PermissionError("References and cells are read-only")
            value = dereference(value.read(scope), scope)
        if type(value) is Resolver and not write and value.owner not in reading.get():
            reads = _selection_reads.get()
            if reads is None:
                with value.owner.committed_read():
                    return walk(value, keys[position:], kinds[position:], scope,
                                reference, False, by_value)
            value.owner.hold_read(reads)
        if kind is Navigation:
            if key is Navigation.PARENT:
                reference, value = parent_location(value, scope)
            continue
        if kind is Get:
            key = key.read(scope)
            kind = computed_kind(key)
        if kind is str and type(value) is not dict and is_list(value):
            locations = [((item, key, str), _MISSING) for item in value]
            break
        if kind is Query:
            break
        if kind is Slice or kind is slice:
            selection = key.read(scope) if kind is Slice else key
            if write and kind is Slice and position == len(keys) - 1:
                return value, selection, slice
            locations = [((value, i, int), _MISSING)
                         for i in range(len(value))[selection]]
            break
        if write and position == len(keys) - 1:
            return value, key, kind
        if position + 1 < len(keys):
            reference = value, key, kind
        value = member_value(value, key, kind, scope=scope)
    else:
        if write:
            if reference is None:
                raise KeyError("Empty write path")
            return reference
        result = dereference(value, scope)
        if by_value:
            return clone_data(result)
        if type(result) in _CHECK_READ:
            check_private_read(result)
        return result

    if write:
        if kind is Query:
            locations = list(key.matches(value, reference, scope))
        return targets(locations, remaining, scope) if position + 1 < len(keys) else locations
    # A selection can introduce new owners after the scalar walk. Keep
    # each committed read through the last selected value and its copy.
    with ExitStack() as stack:
        # A predicate can reach an owner through an ordinary record or
        # helper. Its nested walks belong to the outer selection too.
        reads = _selection_reads.get()
        if reads is None:
            reads = stack
            stack.callback(_selection_reads.reset, _selection_reads.set(reads))
        if kind is Query:
            locations = list(key.matches(value, reference, scope, reads))
        if not by_value and type(value) in _CHECK_READ:
            check_private_read(value)
        locations = targets(locations, remaining, scope, reads)
        values = list(selected_values(locations, scope, public=not by_value, reads=reads))
        return clone_data(values) if by_value else values


def dereference(value, scope):
    while isinstance(value, Get):
        value = value.read(scope)
    return value


def member_value(value, key, kind=str, *, scope=None):
    if type(value) is dict and "meta" not in value and "__slip__" not in value:
        return value[key]
    name = key.scope_key() if kind is PathLiteral else key
    if isinstance(value, Scope):
        return value.lookup(name)
    reflect = scope if name == "meta" else _MISSING
    metadata = _mapping_metadata(value, reflect)
    if metadata is not None:
        if name == "meta":
            return metadata
        if name == "__slip__":
            raise KeyError(name)
        try:
            return value[name]
        except KeyError:
            return inherited_value((value, metadata, False), name, scope)
    if hasattr(type(value), "__getitem__"):
        return value[key]
    if name == "methods" and callable(value):
        return getattr(value, "methods", [])
    return getattr(value, key)


def parent_location(value, scope):
    metadata = scope_metadata(value, reflect=scope)
    parent = None if metadata is None else _reflected_parent(metadata, scope)
    if parent is None:
        raise KeyError("Parent path requires a scope with a parent")
    return (metadata, "parent", str), parent


def selected_values(locations, scope, *, public=False, reads=None):
    """Reuse values already read by a predicate or parent step."""
    for ref, value in locations:
        if value is _MISSING:
            container, key, kind = ref
            if type(container) is Resolver and reads is not None:
                container.owner.hold_read(reads)
            value = member_value(container, key, kind, scope=scope)
        if type(value) is Resolver and reads is not None:
            value.owner.hold_read(reads)
        if public and type(value) in _CHECK_READ:
            check_private_read(value)
        yield value


def targets(locations, remaining, scope, reads=None):
    """Extend selected locations, reading each receiver as it is reached."""
    for key, kind in remaining:
        if kind is Get:
            key = key.read(scope)
            kind = computed_kind(key)
        values = selected_values(locations, scope, reads=reads)
        if kind is str:
            locations = [((item, key, str), _MISSING) for v in values
                         for item in (v if is_list(v) else (v,))]
        elif kind is Query:
            locations = [match for (ref, _), v in zip(locations, values)
                         for match in key.matches(v, ref, scope, reads)]
        elif kind in (Slice, slice):
            locations = []
            for v in values:
                selection = key.read(scope) if kind is Slice else key
                locations.extend(((v, i, int), _MISSING)
                                 for i in range(len(v))[selection])
        elif key is Navigation.PARENT:
            locations = [parent_location(v, scope) for v in values]
        elif kind is not Navigation:
            # Only literal CURRENT and IDENTITY skip this step.
            locations = [((v, key, kind), _MISSING) for v in values]
    return locations


# Assignment: `i: i + 1` evaluates the tail; `i: + 1` supplies i as its input.


@dataclass
class SetName:
    name: str
    update: bool = False

    def __call__(self, scope, stack):
        if self.update:
            try:
                current = scope.lookup(self.name)
            except KeyError:
                current = _MISSING
            value = update_value(current, stack, scope)
        else:
            value = evaluate(stack, scope)
        return self.put(value, scope)

    def put(self, value, scope):
        if isinstance(value, Lambda):
            value, _ = define_method(local_bindings(scope), self.name, value)
        elif isinstance(value, Mapping):
            name_scope(value, self.name, scope)
        return scope.bind_name(self.name, value)


@dataclass(eq=False)
class Write:
    location: object
    update: bool = False
    rooted: bool = False

    def __call__(self, scope, stack):
        location = self.location(scope)
        if not isinstance(location, list):
            container, key, kind = location
            if self.update:
                value = update_member(location, stack, scope)
            else:
                value = evaluate(stack, scope)
            return store(container, key, kind, value, rooted=self.rooted)
        if not location:
            stack.clear()
            return []
        if self.update:
            # Only vector updates replay the right-hand side.
            expression = stack.copy()
            stack.clear()
            results = []
            for ref, old in location:
                value = update_member(ref, expression.copy(), scope, old)
                results.append(store(*ref, value, rooted=self.rooted))
            return results
        value = evaluate(stack, scope)
        if is_list(value):
            if len(value) != len(location):
                raise ValueError("Vector assignment requires matching lengths")
            values = value
        else:
            values = [value] * len(location)
        # A vector assignment carries one graph across the owner boundary.
        memo = {} if self.rooted else None
        return [store(*ref, item, rooted=self.rooted, memo=memo)
                for (ref, _), item in zip(location, values)]

    def put(self, value, scope):
        location = self.location(scope)
        if isinstance(location, list):
            memo = {} if self.rooted else None
            return [store(*ref, value, rooted=self.rooted, memo=memo) for ref, _ in location]
        return store(*location, value, rooted=self.rooted)


def update_member(location, stack, scope, current=_MISSING):
    """An update uses the selected value, or reads the destination once."""
    if current is _MISSING:
        try:
            current = member_value(*location, scope=scope)
        except KeyError:
            pass  # A new binding stores the pipe as an alias.
    return update_value(current, stack, scope)


def update_value(current, stack, scope):
    if current is not _MISSING and not isinstance(current, Pipe):
        return evaluate(stack, scope, first=current)
    if len(stack) != 1:
        raise TypeError("Pipe requires a left input")
    pipe = stack.pop()
    if pipe.reader is None:
        return pipe
    target = pipe.reader(scope)
    return target if isinstance(target, Pipe) else Pipe(target)


def bind_write(path):
    """Only member paths can select multiple destinations."""
    locate = path_access(path, write=True)
    if locate is not None:
        return Write(locate, rooted=path.keys[0] == "this")
    return SetName(path.keys[0])


def assign_many(setters, values=_MISSING, *, stack, scope):
    if values is _MISSING:
        values = evaluate(stack, scope)
    if not is_list(values) or len(values) != len(setters):
        raise TypeError(f"Destructuring requires {len(setters)} values")
    for put, value in zip(setters, values):
        put(value, scope)
    return values


def setter(path):
    if path.keys and isinstance(path.keys[0], Locator):
        return lambda value, scope: resource_write(
            path, scope.root.lookup("put"), value, stack=[], scope=scope,
        )
    return bind_write(path).put


def install_method(owner, key, kind, method):
    # The preceding turn may have created or restored this name.
    if key in owner.working:
        raise PermissionError("Cannot replace resolver state with a method")
    return store(owner.working, key, kind, method, rooted=True)


def define_method(local, key, method, rooted=False):
    """Extend only a local generic. Captured references see the new method."""
    previous = local.get(key) if isinstance(local, Mapping) else None
    if not isinstance(previous, Generic):
        return Generic([method]), False
    if rooted:
        shadow_write(previous.implementations, None, method)
        return previous, True
    elif type(previous.implementations) in OWNED:
        check_write(previous.implementations)
    previous.implementations.append(method)
    return previous, True


def name_scope(value, name, frame):
    if value is frame or isinstance(value, Scope):
        value.meta.setdefault("name", name)
    elif type(value) is not dict or value:
        metadata = _mapping_metadata(value, mapping=True)
        if metadata is not None and stored_id(metadata) is None \
                and metadata.get("name", _MISSING) is None:
            metadata["name"] = name


def store(container, key, kind, result, *, rooted=False, memo=None):
    """Write one member at its original location."""
    frame = isinstance(container, Scope)
    storage = symbol_storage(container) if type(container) in _SYMBOL_TYPES else container
    if not rooted and type(storage) in OWNED:
        if type(container) is Resolver and isinstance(result, Transaction):
            owner = result.owner(container)
            if owner is current_owner.get():
                return install_method(owner, key, kind, result)
            return owner.request(partial(install_method, owner, key, kind, result))
        check_write(storage)
    if isinstance(result, Lambda):
        local = local_bindings(container) if frame else container
        result, extended = define_method(local, key, result, rooted)
        if rooted and extended:
            return result  # Only the method list changed.
    if rooted:
        return shadow_write(storage if isinstance(container, Code) else container, key, result, memo)
    if kind is str and isinstance(result, Mapping):
        if frame:
            name_scope(result, key, container)
        elif result is not container and isinstance(result, Scope):
            result.meta.setdefault("name", key)
    if frame and type(container).__setitem__ is Scope.__setitem__:
        name = key.scope_key() if kind is PathLiteral else key
        return container.bind_name(name, result)
    container[key] = result
    if not frame:
        metadata_changed(container, key)
    return result


def bind_delete(path):
    locate = path_access(path, write=True)
    rooted = path.keys[0] == "this"

    def delete(*, scope):
        location = locate(scope) if locate else (scope, path.keys[0], str)
        if isinstance(location, list):
            result = None
            # Descending indexes retain the original sequence targets.
            for ref, old in reversed(location):
                result = remove(*ref, old, rooted=rooted)
        else:
            result = remove(*location, rooted=rooted)
        if path.options is not None:
            make_dict(path.options, scope)
        return result

    return delete


def remove(container, key, kind, value=_MISSING, *, rooted=False):
    storage = symbol_storage(container) if type(container) in _SYMBOL_TYPES else container
    if not rooted and type(storage) in OWNED:
        check_write(storage)
    frame = isinstance(container, Scope)
    if value is _MISSING:
        if frame and type(container).__getitem__ is Scope.__getitem__:
            name = key.scope_key() if kind is PathLiteral else key
            value = container.lookup(name)
        else:
            value = container[key]
    if rooted:
        shadow_write(storage if isinstance(container, Code) else container, key)
        return value
    # A getter can edit a path literal or replace the deleter.
    if frame and type(container).__delitem__ is Scope.__delitem__:
        container.delete_name(key.scope_key() if kind is PathLiteral else key)
    else:
        del container[key]
        if not frame:
            metadata_changed(container, key)
    return value


# A locator starts a path at a resource rather than a local name.


def resource_operation(path, scope, explicit):
    name = "get" if explicit else {
        "get": "get", "set": "put", "del": "del", "post": "post",
    }[path.mode]
    operation = scope.root.lookup(name)
    context = call_context(operation, scope)
    if name == "get":
        reader = partial(resource_read, path, operation, context=context)
        return Pipe(reader=reader) if explicit else Get(reader)
    return partial(resource_write, path, operation, context=context)


def resource_read(path, get, scope, *, context=_MISSING):
    options = make_dict(path.options, scope) \
        if path.options is not None else {}
    value = invoke(get, [path.keys[0], options], scope, context=context)
    return walk(value, path.keys[1:], path.kinds[1:], scope,
                by_value=Navigation.IDENTITY in path.keys)


def resource_write(path, operation, *values, stack, scope, context=_MISSING):
    if len(path.keys) != 1:
        raise ValueError("Resource writes require a locator without a query")
    options = make_dict(path.options, scope) \
        if path.options is not None else {}
    args = [path.keys[0]]
    if path.mode != "del":
        if len(values) > 1:
            raise TypeError("Resource write requires one value")
        args.append(values[0] if values else evaluate(stack, scope))
    response = invoke(operation, [*args, options], scope, context=context)
    return args[1] if path.mode == "set" else response


# Functions: bind the body in its definition Scope and give each call a frame.


def fn(sig, body, *, scope):
    if sig.rest == "this" or any(
        p.name == "this" and (i or not p.is_typed)
        for i, p in enumerate(sig.parameters)
    ):
        raise SyntaxError("`this` is reserved: use this: Owner as the first parameter")
    parameters = [
        Parameter(p.name, resolve_type(p.annotation, scope, defer=True),
                  p.is_typed)
        for p in sig.parameters
    ]
    function = Transaction if parameters and parameters[0].name == "this" else Lambda
    return function(Sig(parameters, sig.rest, sig.where, sig.return_annotation),
                    body, scope)


@dataclass(eq=False)
class Parameter:
    name: str
    annotation: object = None
    is_typed: bool = False

    def __post_init__(self):
        self.is_typed = self.is_typed or self.annotation is not None

    def __eq__(self, other):
        if not isinstance(other, Parameter):
            return NotImplemented
        return self.name == other.name and self.is_typed == other.is_typed \
            and same_annotation(self.annotation, other.annotation)

    def __contains__(self, key):
        return key == "name" or (key == "type" and self.is_typed)

    def __getitem__(self, key):
        if key == "type" and not self.is_typed:
            raise KeyError(key)
        return getattr(self, "annotation" if key == "type" else key)

    def __setitem__(self, key, value):
        if key == "type":
            self.is_typed = True
        setattr(self, "annotation" if key == "type" else key, value)

    def __delitem__(self, key):
        if key != "type" or not self.is_typed:
            raise KeyError(key)
        self.annotation, self.is_typed = None, False


def same_annotation(left, right):
    if left is right:
        return True
    a, b = scope_parts(left), scope_parts(right)
    if a[1] is None or b[1] is None:
        return a[1] is b[1] and left == right
    return same_scope(a, b)


@dataclass(eq=False)
class Sig:
    parameters: list = field(default_factory=list)
    rest: str | None = None
    where: Code | None = None
    return_annotation: object = None
    logic: str | None = None
    types: list = field(default_factory=list)

    @property
    def positional(self):
        return [p.name for p in self.parameters if not p.is_typed]

    @property
    def keywords(self):
        return {p.name: p.annotation for p in self.parameters if p.is_typed}

    @property
    def param_order(self):
        return [(p.name, p.annotation) for p in self.parameters]

    def __getitem__(self, key):
        return getattr(self, key.replace("-", "_"))

    def __setitem__(self, key, value):
        setattr(self, key.replace("-", "_"), value)

    def __post_init__(self):
        self.parameters = [
            Parameter(p) if isinstance(p, str) else p
            for p in self.parameters
        ]

    def __eq__(self, other):
        if not isinstance(other, Sig):
            return NotImplemented
        return self.parameters == other.parameters \
            and self.rest == other.rest and self.where == other.where \
            and self.logic == other.logic \
            and same_annotation(self.return_annotation,
                                other.return_annotation) \
            and len(self.types) == len(other.types) \
            and all(same_annotation(left, right)
                    for left, right in zip(self.types, other.types))

    def bind(self, args, parent, caller):
        if not self.accepts(len(args)):
            raise TypeError("No matching method: argument count")
        return self.frame(args, parent, caller)

    def accepts(self, count):
        required = len(self.parameters)
        return count == required if self.rest is None else count >= required

    def arguments(self, positional, named, host):
        """Order values for this method, ignoring unrelated host keys."""
        values = list(positional)
        unused = set(named)
        for parameter in self.parameters[len(positional):]:
            name = parameter.name
            if name in unused:
                values.append(named[name])
                unused.remove(name)
            elif name in host:
                values.append(host[name])
            else:
                return None
        if self.rest and (self.rest in unused or self.rest in host):
            rest = named[self.rest] if self.rest in unused else host[self.rest]
            if len(positional) > len(self.parameters) or not is_list(rest):
                return None
            values.extend(rest)
            unused.discard(self.rest)
        return None if unused else values

    def match(self, args, scope):
        """None rejects the call. Only typed parameters need scores."""
        if not self.accepts(len(args)):
            return None
        scores = ()
        for index, parameter in enumerate(self.parameters):
            if not parameter.is_typed:
                continue
            annotation = parameter.annotation
            if annotation is None:
                annotation = "none"
            score = specificity(args[index], annotation, scope)
            if score is None:
                return None
            if not scores:
                scores = [0] * len(self.parameters)
            scores[index] = score
        return scores

    def frame(self, args, parent, caller):
        # A call uses its definition's directory but its caller's import chain.
        inherit = ("source_dir",) if caller is not None else _CONTEXT_KEYS
        values = zip([p.name for p in self.parameters], args)
        if self.rest is not None:
            values = [*values, (self.rest, list(args[len(self.parameters):]))]
        frame = Scope(values, parent, caller, _inherit_keys=inherit)
        if caller is not None:
            frame.effects = caller.effects
            frame.meta["imports"] = caller.meta.get("imports", ())
        return frame


@dataclass(eq=False)
class Lambda:
    _slip_context = scope_arguments
    sig: Sig
    body: Code
    definition_scope: Scope
    meta: dict = field(default_factory=dict)

    def __getitem__(self, key):
        if key == "methods":
            return [self]
        if key not in ("meta", "sig", "body"):
            raise KeyError(key)
        return getattr(self, key)

    def __post_init__(self):
        parent, sig = self.definition_scope, self.sig
        local = {p.name for p in sig.parameters}
        if sig.rest:
            local.add(sig.rest)
        local_names(self.body._symbols(), local)
        self.code = bind_expressions(self.body, parent, names=local)
        if self.code.source_path is None:
            self.code.source_path = parent.meta.get("source_path")
        self.meta.update(type=sig, parent=parent)
        default = [sig.where] if sig.where else []
        guards = self.meta.setdefault("guards", default)
        self.guards = [bind(Code(g), parent, local) for g in guards]

    @property
    def stacks(self):
        return self.code.stacks

    def __call__(self, *args, scope):
        return self.run(self.sig.bind(args, self.definition_scope, scope))

    def run(self, frame):
        try:
            return execute(self.code, frame)
        except Return as returned:
            return returned.value


class Transaction(Lambda):
    def __call__(self, *args, scope):
        return Generic([self])(*args, scope=scope)

    def owner(self, receiver):
        if type(receiver) is WorkingRoot:
            receiver = receiver.base
        services = active_services.get()
        owner = services.roots.get(id(receiver)) if services else None
        if owner is None:
            raise TypeError("this: is reserved for resolver transactions")
        return owner


# Dispatch: choose one of the functions stored under the same name.


@dataclass(eq=False)
class Generic:
    implementations: list
    meta: dict = field(default_factory=dict)
    handler: object = None
    interface: list = field(default_factory=list)

    @property
    def methods(self):
        if not self.interface:
            return self.implementations
        if not self.implementations:
            return self.interface
        return self.interface + self.implementations

    def __getitem__(self, key):
        if key not in ("methods", "meta"):
            raise KeyError(key)
        return getattr(self, key)

    _slip_context = scope_arguments

    def __call__(self, *args, scope, named=None, host=(), submit=False, queued=None, rejected=()):
        """Route transaction-only calls by receiver. Match in queue order."""
        methods = self.implementations
        if rejected:
            # A mixed call may have run ordinary guards before joining the queue.
            methods = [fn for fn in methods if fn not in rejected]
        if methods and type(methods[0]) is Transaction and queued is None:
            receiver = args[0] if args else (named or {}).get("this")
            if type(receiver) in (Resolver, WorkingRoot) and (
                len(methods) == 1 or all(type(fn) is Transaction for fn in methods)
            ):
                owner = methods[0].owner(receiver)
                return owner.dispatch(self, args, scope, named, host, submit)

        matches = []
        for fn in methods:
            values = args
            if named is not None:
                values = fn.sig.arguments(args, named, host)
                if values is None:
                    continue
            scores = fn.sig.match(values, fn.definition_scope)
            if scores is None:
                continue
            if len(methods) == 1 and type(fn) is Lambda \
                    and not fn.guards and not submit:
                return fn.run(fn.sig.frame(values, fn.definition_scope, scope))
            matches.append((scores, fn, values))
        if len(matches) > 1:
            matches.sort(key=method_rank)
            matches.reverse()  # Highest rank, newest among ties.

        if submit and (not matches or not isinstance(matches[0][1], Transaction)):
            raise TypeError("No matching method for resolver submission")
        return self.select(matches, args, scope, named, host, submit, queued)

    def select(self, matches, args, scope, named, host, submit, queued=None):
        for index, (_, fn, values) in enumerate(matches):
            if type(fn) is Transaction:
                owner = fn.owner(values[0])
                if queued is not owner:
                    rejected = [method for _, method, _ in matches[:index]] if index else ()
                    return owner.dispatch(self, args, scope, named, host, submit, rejected)
                values = [owner.working, *values[1:]]
            if fn.guards:
                # Guards can mutate or retain their own frame.
                frame = fn.sig.frame(values, fn.definition_scope, scope)
                if not all(execute(g, frame) for g in fn.guards):
                    continue
            frame = fn.sig.frame(values, fn.definition_scope, scope)
            return fn.run(frame)
        if self.handler is not None:
            names = {} if named is None else dict(named)
            if host:
                for method in self.interface:
                    for p in method.sig.parameters:
                        if p.name in host:
                            names[p.name] = host[p.name]
                    rest = method.sig.rest
                    if rest and rest in host:
                        names[rest] = host[rest]
            return invoke(self.handler, [list(args), names], scope)
        raise TypeError(self.mismatch(args, {id(fn) for _, fn, _ in matches}))

    def mismatch(self, args, candidates):
        labels = {Scope: "scope", PathLiteral: "path", Code: "code",
                  str: "string", IString: "i-string", bool: "boolean",
                  type(None): "none"}
        names = ["scope" if is_scope(arg)
                 else labels.get(type(arg), type(arg).__name__)
                 for arg in args]
        message = "No matching method\nargs: (" + ", ".join(names)
        message += ")\ncandidates:"
        for method in self.methods:
            parameters = []
            for parameter in method.sig.parameters:
                annotation = parameter.annotation
                if isinstance(annotation, PathLiteral):
                    annotation = ".".join(map(str, annotation.path.keys))
                elif isinstance(annotation, Scope):
                    annotation = "scope"
                elif isinstance(annotation, Sig):
                    annotation = "signature"
                text = parameter.name
                if parameter.is_typed:
                    text += ": " + str(annotation)
                parameters.append(text)
            if method.sig.rest:
                parameters.append(method.sig.rest + "...")
            reason = "argument count/type mismatch"
            if id(method) in candidates:
                reason = "guard did not pass"
            message += "\n- {" + ", ".join(parameters) + "}: " + reason
        return message


def method_rank(match):
    """Prefer typed, then fixed arity, then specificity, then guards."""
    scores, fn, _ = match
    typed = bool(scores)
    fixed = fn.sig.rest is None
    specificity = scores if typed else len(fn.sig.parameters)
    return typed, fixed, specificity, bool(fn.guards)


_EXACT_TYPES = {
    "int": int, "float": float, "string": str, "i-string": IString,
    "boolean": bool, "sig": Sig, "code": Code, "path": PathLiteral,
    "none": type(None),
}


def specificity(value, annotation, scope=None, *, kind=None):
    if annotation is None:
        return 0
    if kind is None:
        if isinstance(annotation, PathLiteral):
            kind = PathLiteral
        elif isinstance(annotation, Sig):
            kind = Sig
        elif scope is not None and isinstance(annotation, Path):
            try:
                annotation, kind = resolve_spec(
                    annotation, scope, is_path=True,
                )
            except KeyError:
                return None
    if kind is Sig and annotation.logic:
        scores = [specificity(value, item, scope) for item in annotation.types]
        if annotation.logic == "and":
            return min(scores) if all(s is not None for s in scores) else None
        return max((s for s in scores if s is not None), default=None)
    if kind is PathLiteral:
        annotation = annotation.path.keys[0]
    known = None if isinstance(annotation, str) else scope_parts(annotation)
    if known and known[1] is not None:
        chain = scope_chain(scope_parts(value, known), scope, known)
        for distance, current in enumerate(chain):
            if same_scope(current, known):
                return 1000 - distance
        return None
    if annotation == "id":
        matches = isinstance(value, str) and value.startswith("id:")
        return 2 if matches else None
    if annotation == "number":
        return 1 if type(value) in (int, float) else None
    if annotation == "function":
        return 1 if is_function(value) else None
    if annotation == "list":
        return 1 if is_list(value) else None
    if annotation == "scope":
        return 1 if is_scope(value) else None
    if annotation == "dict":
        if not isinstance(value, Mapping):
            return None
        return 1 if scope_metadata(value, mapping=True) is None else None
    return 1 if type(value) is _EXACT_TYPES.get(annotation) else None


def resolve_type(annotation, scope, *, defer=False):
    return resolve_spec(annotation, scope, defer=defer)[0]


def resolve_spec(annotation, scope, *, defer=False, is_path=False):
    """Return the resolved value and the kind of type constraint, if any."""
    if not is_path and isinstance(annotation, PathLiteral):
        annotation = annotation.path
        is_path = True
    if is_path or isinstance(annotation, Path):
        path = annotation
        builtin = {"int", "float", "number", "string", "i-string", "id",
                   "boolean", "list", "dict", "scope", "code", "sig",
                   "function", "path", "none"}
        if (len(path.keys) == 1 and isinstance(path.keys[0], str)
                and path.keys[0] in builtin):
            return PathLiteral(path), PathLiteral
        try:
            annotation = get_path(convert_path(path, scope, None), scope)
        except KeyError:
            if defer:
                return path, None
            raise
        if isinstance(annotation, PathLiteral):
            return annotation, PathLiteral
    if isinstance(annotation, Sig):
        if annotation.logic:
            annotation = Sig(logic=annotation.logic, types=[
                resolve_type(item, scope, defer=defer)
                for item in annotation.types
            ])
        return annotation, Sig
    return annotation, None


# Returns, failures and effects cross expression boundaries.


class Return(BaseException):
    def __init__(self, value):
        self.value = value


class Failure(Exception):
    def __init__(self, error):
        self.error = error
        super().__init__(error["message"])


def error_details(error):
    if isinstance(error, Failure):
        return dict(error.error)
    name = re.sub(r"(.)([A-Z][a-z]+)", r"\1-\2", type(error).__name__)
    name = re.sub(r"([a-z0-9])([A-Z])", r"\1-\2", name).lower()
    return {
        "kind": PathLiteral(Path([
            "syntax" if isinstance(error, SyntaxError) else "runtime",
        ])),
        "code": PathLiteral(Path([name])), "message": str(error), "data": None,
    }


def return_value(value=_MISSING, *, stack=None, scope=None):
    if value is _MISSING:
        value = read(stack.pop(), scope) if stack else None
    if stack:
        raise TypeError(
            "return takes at most one value; "
            "wrap complex return expressions in parentheses",
        )
    raise Return(value)


def fail(code, data=_MISSING):
    if data is _MISSING:
        code, data = PathLiteral(Path(["error"])), code
    if isinstance(code, str):
        code = PathLiteral(Path([code]))
    if isinstance(code, Path):
        code = PathLiteral(code)
    if not isinstance(code, PathLiteral):
        raise TypeError("Failure code must be a path or string")
    from .slip_syntax import format_path

    if current_owner.get() is not None:
        data = clone_data(data)
    raise Failure({
        "kind": PathLiteral(Path(["domain"])), "code": code, "data": data,
        "message": data.get("message", format_path(code.path))
        if isinstance(data, Mapping) else str(data),
    })


def do(code, *, scope):
    start = len(scope.effects)
    try:
        value = execute(code, scope)
        status, details = "ok", None
    except Exception as error:
        status, value, details = "err", None, error_details(error)
    return {
        "status": PathLiteral(Path([status])), "value": value,
        "error": details, "effects": list(scope.effects[start:]),
    }


def emit(topics, *messages, scope):
    message = (
        messages[0] if len(messages) == 1 else " ".join(map(str, messages))
    )
    effect = {
        "topics": topics if isinstance(topics, list) else [topics],
        "message": message,
    }
    scope.effects.append(clone_data(effect) if current_owner.get() else effect)


def run(code, *, scope):
    return run_with(code, _MISSING, scope=scope)


def run_with(code, target, *, scope):
    if target is _MISSING:
        frame = Scope(parent=scope.root)
        frame.effects = scope.effects
    else:
        frame = Scope(parent=scope, caller=scope, _inherit_keys=())
        frame.bindings = target
        frame.effects = scope.effects
        frame.meta["lexical"] = current_scope(scope=scope)
    frame.inherit(scope)
    if code.template:
        code = expand(code._symbols(), scope)
    return execute(bind_expressions(code, frame), frame)


def current_scope(*, scope):
    return scope.meta.get("lexical", scope)


def invoke_named(function, args, named, scope, host=()):
    if isinstance(function, Pipe):
        function = function.target
    if isinstance(function, Lambda):
        function = Generic([function])
    if not isinstance(function, Generic):
        raise TypeError("Named arguments require a SLIP signature")
    return function(*args, scope=scope, named=named, host=host)


def call(function, args=(), named=_MISSING, *, scope):
    if isinstance(args, Mapping) and named is _MISSING:
        args, named = (), args
    if not is_list(args):
        raise TypeError("call expects a list or dictionary")
    if named is not _MISSING and not isinstance(named, Mapping):
        raise TypeError("call expects a dictionary of named arguments")
    has_names = named is not _MISSING and bool(named)
    if isinstance(function, str):
        from .slip_syntax import to_path
        function = to_path(function)
    if isinstance(function, PathLiteral):
        path = function.path
        if path.mode == "set" and not (
            path.keys and isinstance(path.keys[0], Locator)
        ):
            if has_names or len(args) != 1:
                raise TypeError("Set path requires one value")
            return setter(convert_path(path, scope, None))(args[0], scope)
        # A prepared context reader precedes its original callable.
        function = read(convert([function.path], scope)[-1], scope)
    if has_names:
        return invoke_named(function, args, named, scope)
    if isinstance(function, Write):
        if len(args) != 1:
            raise TypeError("Set path requires one value")
        return function.put(args[0], scope)
    if not callable(function) and not isinstance(function, Pipe):
        raise TypeError("Expected a callable target")
    return invoke(function, args, scope)


# Construction: evaluate stored expressions to build data or new Code.


def make_list(code, scope):
    return [
        evaluate(expr[::-1], scope) for expr in code.stacks
    ]


def make_dict(code, scope):
    target = Scope(parent=scope)
    target.building_dict = True  # `this` can be a named argument key.
    execute(code, target)
    return target.bindings


def make_bytes(kind, code, scope):
    values = make_list(code, scope)
    formats = {"u8": "B", "u16": "H", "u32": "I", "u64": "Q",
               "i8": "b", "i16": "h", "i32": "i", "i64": "q",
               "f32": "f", "f64": "d"}
    try:
        if kind == "b1":
            bits = "".join("1" if value else "0" for value in values)
            bits += "0" * (-len(bits) % 8)
            return bytes(int(bits[i:i + 8], 2) for i in range(0, len(bits), 8))
        if kind not in formats:
            raise TypeError(f"Unknown byte-stream type: {kind}")
        if kind.startswith("u") or kind == "i8":
            mask = (1 << int(kind[1:])) - 1
            values = [int(value) & mask for value in values]
            if kind == "i8":
                return bytes(values)
        elif kind.startswith("i"):
            values = [int(value) for value in values]
        return struct.pack("<" + formats[kind] * len(values), *values)
    except (TypeError, ValueError, OverflowError, struct.error) as error:
        raise TypeError(f"Invalid value for {kind} byte stream: {error}") \
            from error


def interpolate(parts, scope):
    return IString("".join([str(read(part, scope)) for part in parts]))


def expand(code, scope):
    """Fill explicit inject/splice groups while retaining symbolic source."""
    output = type(code)()
    output.source_text, output.source_path = code.source_text, code.source_path
    for index, expression in enumerate(code):
        location = code.locations[index] if index < len(code.locations) else {}
        terms = []
        for term in expression:
            special = injection(term) if isinstance(term, Group) else None
            if special:
                if len(term[0]) != 2:
                    raise TypeError(
                        f"{special} takes one value; group nested expressions",
                    )
                value = read(convert(term[0], scope)[1], scope)
                if special == "splice":
                    if isinstance(value, Code):
                        if len(expression) != 1:
                            raise TypeError("Code splice requires a statement")
                        expanded = expand(value, scope)
                        output.extend(expanded)
                        output.locations.extend(
                            expanded.locations or [location] * len(expanded),
                        )
                    else:
                        terms.extend(value)
                else:
                    terms.append(value)
            elif isinstance(term, Code):
                terms.append(expand(term, scope))
            elif isinstance(term, Collection):
                terms.append(Collection(
                    term.kind, expand(term.code, scope),
                ))
            else:
                terms.append(term)
        if terms:
            output.append(terms)
            output.locations.append(location)
    return output


_SYNTAX = (Collection, Template, Path, MultiPath, PathLiteral, Query,
           Slice, Parameter, Sig)
_SYMBOL_TYPES = frozenset((*_SYNTAX, Code, Group))
_CHECK_READ = _SYMBOL_TYPES.union(PRIVATE)


def symbol_storage(value):
    return value._rows if isinstance(value, Code) else vars(value)


def check_private_read(value):
    storage = symbol_storage(value) if type(value) in _SYMBOL_TYPES else value
    if type(storage) in PRIVATE:
        check_read(storage)


def _same_items(left, right):
    return len(left) == len(right) and all(
        _same_syntax(a, b) for a, b in zip(left, right)
    )


def _same_syntax(left, right):
    if left is right:
        return True
    if type(left) is not type(right):
        return False
    if isinstance(left, Code):
        return len(left) == len(right) and all(
            _same_items(a, b) for a, b in zip(left, right)
        )
    if isinstance(left, _SYNTAX):
        for f in fields(left):
            a, b = getattr(left, f.name), getattr(right, f.name)
            if isinstance(a, (list, ShadowList)) and isinstance(b, (list, ShadowList)):
                if not _same_items(a, b):
                    return False
            elif not _same_syntax(a, b):
                return False
        return True
    return False


def code_value(value):
    """Detach symbolic syntax, retaining inserted native objects."""
    if isinstance(value, Code):
        result = type(value)(value)
        result[:] = [[code_value(term) for term in expression]
                     for expression in value]
        return result
    if isinstance(value, _SYNTAX):
        copied = {}
        for description in fields(value):
            item = getattr(value, description.name)
            copied[description.name] = [code_value(v) for v in item] \
                if isinstance(item, (list, ShadowList)) else code_value(item)
        return replace(value, **copied)
    return value


# Bootstrap: give the functions above their SLIP names and pipe aliases.


def language_scope():
    functions = {
        "add": add, "sub": operator.sub, "mul": operator.mul,
        "div": operator.truediv, "eq": operator.eq, "ne": operator.ne,
        "lt": operator.lt, "le": operator.le, "gt": operator.gt,
        "ge": operator.ge, "pow": operator.pow,
    }
    scope = Scope({**functions, **{
        f"core-{name}": function for name, function in functions.items()
    }})
    for name, function in {
        "+": add, "-": operator.sub, "*": operator.mul,
        "/": operator.truediv, "**": operator.pow, "=": operator.eq,
        "!=": operator.ne, "<": operator.lt, "<=": operator.le,
        ">": operator.gt, ">=": operator.ge,
        "and": logical_and, "or": logical_or,
    }.items():
        scope.bind_name(name, Pipe(function))
    scope.bindings.update({
        "fn": fn, "if": conditional, "while": while_loop,
        "core-bind": bind, "core-execute": execute,
        "return": return_value, "fail": fail, "do": do, "emit": emit,
        "run": run, "run-with": run_with, "call": call,
        "current-scope": current_scope, "len": length, "not": operator.not_,
        "logical-and": logical_and, "logical-or": logical_or,
        "scope": make_scope, "ok": PathLiteral(Path(["ok"])),
        "err": PathLiteral(Path(["err"])),
    })
    return scope
