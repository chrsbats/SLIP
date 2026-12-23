"""Local resolver queues and write authority over native dicts and lists."""

import copy
from collections import Counter
from collections.abc import Mapping, MutableMapping, MutableSequence, Sequence
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from contextvars import ContextVar
from operator import index
from threading import Condition, RLock
from uuid import uuid4


active_services = ContextVar("resolver_services", default=None)
current_owner = ContextVar("resolver_owner", default=None)
reading = ContextVar("resolver_reads", default=())


class PrivateDict(dict):
    owner = None

    def __copy__(self):
        return self.copy()

    def __deepcopy__(self, memo):
        result = memo[id(self)] = {}
        for key, value in self.items():
            result[copy.deepcopy(key, memo)] = copy.deepcopy(value, memo)
        return result


class PrivateList(list):
    owner = None

    def __copy__(self):
        return self.copy()

    def __deepcopy__(self, memo):
        result = memo[id(self)] = []
        result.extend(copy.deepcopy(value, memo) for value in self)
        return result


class Resolver(PrivateDict):
    """A service reference keeps its identity when data is copied."""

    def __copy__(self):
        return self

    def __deepcopy__(self, memo):
        return self


_DELETED = object()


class ShadowDict(Mapping):
    """One request's changes to one mapping. Only rooted stores may edit it."""

    def __init__(self, owner, base):
        self.owner = owner
        self.base = base
        self.writes = {}

    def __getitem__(self, key):
        value = self.writes[key] if key in self.writes else self.base[key]
        if value is _DELETED:
            raise KeyError(key)
        return self.owner.read(self, value)

    def __contains__(self, key):
        if key in self.writes:
            return self.writes[key] is not _DELETED
        return key in self.base

    def __iter__(self):
        for key in self.base:
            if self.writes.get(key) is not _DELETED:
                yield key
        for key, value in self.writes.items():
            if key not in self.base and value is not _DELETED:
                yield key

    def __len__(self):
        return len(self.base) + sum(
            (value is not _DELETED) - (key in self.base)
            for key, value in self.writes.items()
        )

    def copy(self):
        return dict(self)

    __copy__ = PrivateDict.__copy__
    __deepcopy__ = PrivateDict.__deepcopy__

    def publish(self):
        for key, value in self.writes.items():
            if value is _DELETED:
                self.base.pop(key, None)
            else:
                self.base[key] = value


class WorkingRoot(ShadowDict):
    __copy__ = Resolver.__copy__
    __deepcopy__ = Resolver.__deepcopy__


class ShadowList(Sequence):
    """Keep sparse replacements until an edit shifts positions."""

    def __init__(self, owner, base):
        self.owner = owner
        self.base = base
        self.writes = {}
        self.resized = None

    def __len__(self):
        return len(self.base if self.resized is None else self.resized)

    def slot(self, key):
        key = index(key)
        if not -len(self) <= key < len(self):
            raise IndexError("list index out of range")
        return key if key >= 0 else key + len(self)

    def __getitem__(self, key):
        if isinstance(key, slice):
            return [self[i] for i in range(len(self))[key]]
        key = self.slot(key)
        if self.resized is not None:
            value = self.resized[key]
        else:
            value = self.writes[key] if key in self.writes else self.base[key]
        return self.owner.read(self, value)

    def __eq__(self, other):
        return list(self) == other

    def copy(self):
        return list(self)

    __copy__ = PrivateList.__copy__
    __deepcopy__ = PrivateList.__deepcopy__

    def edit(self, key, value):
        if isinstance(key, slice) and value is not _DELETED:
            slots = range(len(self))[key]
            if len(slots) == len(value):
                for i, item in zip(slots, value):
                    self.edit(i, item)
                return
            if key.step not in (1, None):
                raise ValueError("attempt to assign sequence of wrong size to extended slice")
        elif key is not None and value is not _DELETED:
            key = self.slot(key)
            if self.resized is None:
                self.writes[key] = value
            else:
                self.resized[key] = value
            return
        if self.resized is None:
            self.resized = self.base.copy()
            for i, item in self.writes.items():
                self.resized[i] = item
            self.writes.clear()
        if key is None:
            self.resized.append(value)
        elif value is _DELETED:
            del self.resized[key]
        else:
            self.resized[key] = value

    def publish(self):
        if self.resized is not None:
            self.base[:] = self.resized
        else:
            for key, value in self.writes.items():
                self.base[key] = value


SHADOWS = (WorkingRoot, ShadowDict, ShadowList)
PRIVATE = (PrivateDict, PrivateList, *SHADOWS)
OWNED = (*PRIVATE, Resolver)
_DATA = (dict, list, *PRIVATE)


def copy_symbol(value, memo, owner=None):
    """Copy editable rows and record fields through the same graph boundary."""
    from .slip_core import Code

    code = isinstance(value, Code)
    storage = value.data if code else vars(value)
    if owner and type(storage) in PRIVATE and storage.owner is owner:
        return value
    result = type(value).__new__(type(value))
    if owner:
        memo[id(value)] = value, result
        transfer = owner.admit
    else:
        memo[id(value)] = result
        transfer = clone_data
    if code:
        # Keep captured instructions until an edit, never share editable rows.
        result.__dict__ = vars(value).copy()
        result.data = transfer(storage, memo)
        result.locations = transfer(value.locations, memo)
    else:
        result.__dict__ = transfer(storage, memo)
    return result


def clone_data(value, memo=None):
    """Copy data and syntax, preserving cycles, sharing and service handles."""
    from .slip_core import _SYMBOL_TYPES

    if type(value) is WorkingRoot:
        return value.base
    if type(value) not in _DATA and type(value) not in _SYMBOL_TYPES:
        if callable(value) and (owner := current_owner.get()) is not None:
            return owner.original(value)
        return value
    if memo is None:
        memo = {}
    key = id(value)
    if key in memo:
        return memo[key]
    if type(value) in _SYMBOL_TYPES:
        return copy_symbol(value, memo)
    result = memo[key] = value.copy()
    for name, item in (result.items() if type(result) is dict else enumerate(result)):
        result[name] = clone_data(item, memo)
    return result


def check_read(value):
    if value.owner is not None and value.owner is not current_owner.get():
        raise PermissionError("Private resolver data: use :: to read by value")


def check_write(container):
    if container.owner is not None:
        raise PermissionError("Write to resolver state must start at this")


def shadow_write(container, key, value=_DELETED, memo=None):
    from .slip_core import _SYMBOL_TYPES

    owner = current_owner.get()
    if owner is None or id(container) not in owner.originals or (
        type(container) not in SHADOWS and type(container) not in _SYMBOL_TYPES
    ):
        raise PermissionError("Committed writes require a resolver transaction on this owner")
    if memo is None:
        memo = {}
    if isinstance(key, slice):
        removed = container[key]
        if value is not _DELETED:
            value = [owner.admit(item, memo) for item in value]
    else:
        if type(container) is ShadowList:
            old = container[key] if key is not None else None
        elif isinstance(container, ShadowDict):
            old = container.get(key)
        else:
            old = getattr(container, "annotation" if key == "type" else key, None)
        removed = (old,)
        value = owner.admit(value, memo)
    if type(container) is ShadowList:
        container.edit(key, value)
    elif isinstance(container, ShadowDict):
        container.writes[key] = value
    else:
        if value is _DELETED:
            del container[key]
        else:
            container[key] = owner.view(value)
        owner.edited[id(container)] = container
    for item in removed:
        if type(item) in PRIVATE or type(item) in _SYMBOL_TYPES or callable(item):
            owner.removed.append(owner.original(item))
    if isinstance(key, slice) and value is not _DELETED:
        return [owner.view(item) for item in value]
    return owner.view(value)


class Services:
    def __init__(self):
        self.lock = RLock()
        self.roots = {}
        self.closed = False

    def create(self, mapping):
        from .slip_core import make_scope

        if type(mapping) is not dict:
            raise TypeError("Local resolver requires a native dictionary")
        with self.lock:
            if self.closed:
                raise RuntimeError("Resolver services are closed")
            root = Resolver()
            owner = Owner(self, root)
            memo = {id(mapping): (mapping, root)}
            root.update((key, owner.admit(item, memo)) for key, item in mapping.copy().items())
            make_scope(root)
            root["meta"] = owner.admit(root["meta"], memo)
            root["meta"]["resolver"] = True
            root.owner = owner
            owner.added.clear()
            self.roots[id(root)] = owner
        return root

    def close(self):
        if current_owner.get() is not None:
            raise RuntimeError("Cannot close a runner during a transaction")
        with self.lock:
            self.closed = True
        for owner in self.roots.values():
            owner.queue.shutdown(wait=True)


class Owner:
    def __init__(self, services, root):
        self.services = services
        self.root = root
        self.queue = ThreadPoolExecutor(1, thread_name_prefix="slip-resolver")
        self.requests = {}
        self.publication = Condition()
        self.readers = 0
        self.views = {}
        self.originals = {}
        self.edited = {}
        self.added = []
        self.removed = []
        self.waiting_for = Counter()

    def original(self, value):
        return self.originals.get(id(value), value)

    @contextmanager
    def committed_read(self):
        # Multiple workers can read the same committed state. Only the
        # publishing writer must wait for all paths to finish.
        with self.publication:
            self.readers += 1
        token = reading.set((*reading.get(), self))
        try:
            yield
        finally:
            reading.reset(token)
            with self.publication:
                self.readers -= 1
                if not self.readers:
                    self.publication.notify_all()

    def hold_read(self, stack):
        if self not in reading.get():
            stack.enter_context(self.committed_read())

    def read(self, container, value):
        if current_owner.get() is not self or id(container) not in self.originals:
            raise PermissionError("Working resolver reference outside its request")
        return self.view(value)

    def view(self, value):
        """Follow this lazily. Aliases of the same object share one view."""
        if type(value) in (int, str, float, bool, type(None)):
            return value
        from .slip_core import Code, Generic, Lambda, _SYMBOL_TYPES

        key = id(value)
        if key in self.views:
            return self.views[key]
        if value is self.root:
            result = WorkingRoot(self, value)
        elif type(value) in (PrivateDict, PrivateList):
            if value.owner is not self:
                return value
            result = ShadowList(self, value) if type(value) is PrivateList else ShadowDict(self, value)
        elif type(value) in _SYMBOL_TYPES or isinstance(value, (Generic, Lambda)):
            result = type(value).__new__(type(value))
            self.views[key] = result
            if isinstance(value, Code):
                result.__dict__ = vars(value).copy()
                result.data = self.view(value.data)
                result.locations = self.view(value.locations)
            elif isinstance(value, (Generic, Lambda)):
                result.__dict__ = vars(value).copy()
                result.meta = self.view(value.meta)
                if isinstance(value, Generic):
                    result.implementations = self.view(value.implementations)
                    result.interface = self.view(value.interface)
                else:
                    result.body = self.view(value.body)
                    result.sig = self.view(value.sig)
            else:
                fields = PrivateDict()
                fields.owner = self
                result.__dict__ = fields
                for name, child in vars(value).items():
                    fields[name] = self.view(child)
        else:
            return value
        self.views[key] = result
        self.originals[id(result)] = value
        return result

    def admit(self, value, memo):
        """Copy incoming data. Only links already inside this owner stay live."""
        from .slip_core import Generic, Lambda, Scope, _SYMBOL_TYPES

        value = self.original(value)
        if isinstance(value, (Resolver, Scope)):
            return value
        if type(value) in PRIVATE and value.owner is self:
            return value
        # Keep sources alive across vector stores, including temporary
        # method definitions whose identities could otherwise be reused.
        key = id(value)
        if key in memo:
            return memo[key][1]
        if type(value) in _SYMBOL_TYPES:
            return copy_symbol(value, memo, self)
        if type(value) in (dict, PrivateDict):
            result = PrivateDict()
            memo[key] = value, result
            result.owner = self
            self.added.append(result)
            for name, child in value.copy().items():
                result[name] = self.admit(child, memo)
            return result
        if type(value) in (list, PrivateList):
            result = PrivateList()
            memo[key] = value, result
            result.owner = self
            self.added.append(result)
            result.extend(self.admit(child, memo) for child in value.copy())
            return result
        if isinstance(value, (Generic, Lambda)):
            # Keep the prepared code and definition environment. The mutable
            # reflection data and overload lists belong to the installed method.
            if type(value.meta) is PrivateDict and value.meta.owner is self:
                return value
            result = copy.copy(value)
            memo[key] = value, result
            result.meta = self.admit(value.meta, memo)
            if isinstance(value, Generic):
                result.implementations = self.admit(value.implementations, memo)
                result.interface = self.admit(value.interface, memo)
            else:
                result.sig = self.admit(value.sig, memo)
                result.body = self.admit(value.body, memo)
                result.guards = value.guards.copy()
            return result
        if isinstance(value, (MutableMapping, MutableSequence)):
            raise TypeError("Local resolver state requires native dicts and lists")
        return value

    def discover(self, *values, exclude=()):
        """Find private containers still reachable after a link was removed."""
        from .slip_core import Code, Generic, Lambda, _SYNTAX

        pending = list(values)
        found = {}
        seen = set()

        while pending:
            item = self.original(pending.pop())
            key = id(item)
            if key in seen or key in exclude:
                continue
            seen.add(key)
            if isinstance(item, Generic):
                # Reflection exposes both containers by reference.
                pending.extend((item.implementations, item.interface, item.meta))
                continue
            if isinstance(item, Lambda):
                pending.extend((item.meta, item.body, item.sig))
                continue
            if isinstance(item, Code):
                pending.extend((item.data, item.locations))
                continue
            if isinstance(item, _SYNTAX):
                if id(vars(item)) in exclude:
                    continue
                record = self.views.get(key, item)
                found[id(vars(item))] = vars(item)
                pending.extend(vars(record).values())
                continue
            if type(item) not in OWNED or item.owner is not self:
                continue
            found[key] = item
            view = self.views.get(key)
            if view is None:
                pending.extend(item if type(item) is PrivateList else item.values())
            elif type(view) is ShadowList:
                if view.resized is not None:
                    pending.extend(view.resized)
                else:
                    pending.extend(view.writes.get(i, v) for i, v in enumerate(item))
            else:
                pending.extend(view.writes[k] if k in view.writes else item[k] for k in view)
        return found

    def commit(self):
        from .slip_core import Code

        detached = {}
        if self.removed:
            # A removed subtree may still be reachable through another link.
            live = self.discover(self.root)
            detached = self.discover(*self.removed, exclude=live)
        with self.publication:
            while self.readers:
                self.publication.wait()
            for view in self.views.values():
                if type(view) in SHADOWS:
                    view.publish()
                elif isinstance(view, Code):
                    code = self.original(view)
                    code._snapshot = view._snapshot
                    code._edited_in = view._edited_in
            for record in self.edited.values():
                fields = vars(self.original(record))
                for name, value in vars(record).items():
                    fields[name] = self.original(value)
            for item in detached.values():
                item.owner = None

    def turn(self, operation):
        services = active_services.set(self.services)
        token = current_owner.set(self)
        try:
            self.working = self.view(self.root)
            result = clone_data(operation())
            self.commit()
            return result
        except BaseException:
            for item in self.added:
                item.owner = None
            raise
        finally:
            current_owner.reset(token)
            active_services.reset(services)
            self.working = None
            self.views.clear()
            self.originals.clear()
            self.edited.clear()
            self.added.clear()
            self.removed.clear()

    def accept(self, request_id, operation):
        with self.services.lock:
            if request_id not in self.requests:
                if self.services.closed:
                    raise RuntimeError("Resolver services are closed")
                self.requests[request_id] = self.queue.submit(self.turn, operation)
            return self.requests[request_id]

    def finish_delivery(self, request_id):
        # Only the local delivery loop can retry. Keep in-flight jobs shared
        # until completion, even if every reply was lost.
        requests, lock = self.requests, self.services.lock
        with lock:
            job = requests.get(request_id)
            if job is None:
                return
            if job.done():
                del requests[request_id]
                return

        def release(_):
            with lock:
                del requests[request_id]

        job.add_done_callback(release)

    def dispatch(self, generic, args, scope, named, host, submit, rejected=()):
        # Snapshot arguments, not overloads. Match the published methods in turn.
        memo = {}
        generic = self.original(generic) if current_owner.get() is self else generic
        args = [clone_data(v, memo) for v in args]
        if named is not None:
            named = {k: clone_data(v, memo) for k, v in named.items()}
        if host:
            host = {k: clone_data(v, memo) for k, v in host.items()}
        return self.request(lambda: generic(
            *args, scope=scope, named=named, host=host, queued=self, rejected=rejected,
        ), submit=submit)

    def request(self, operation, *, submit=False):
        request_id = uuid4()
        caller = current_owner.get()
        # A synchronous call delays both the caller's next turn and every
        # publication held by the path evaluating this call. Concurrent
        # readers may independently wait for the same owner.
        blocked = () if submit else reading.get()
        if caller and not submit:
            blocked = (*blocked, caller)
        if blocked:
            with self.services.lock:
                pending, seen = [self], set()
                while pending:
                    target = pending.pop()
                    if target in blocked:
                        raise RuntimeError("Circular resolver call")
                    if target not in seen:
                        seen.add(target)
                        pending.extend(target.waiting_for)
                for owner in blocked:
                    owner.waiting_for[self] += 1
        try:
            # Only delivery can be retried. An exception from the body is final.
            for attempt in range(3):
                try:
                    job = self.accept(request_id, operation)
                    break
                except (ConnectionError, TimeoutError):
                    if attempt == 2:
                        raise
            return job if submit else job.result()
        finally:
            self.finish_delivery(request_id)
            if blocked:
                with self.services.lock:
                    for owner in blocked:
                        owner.waiting_for[self] -= 1
                        if not owner.waiting_for[self]:
                            del owner.waiting_for[self]
