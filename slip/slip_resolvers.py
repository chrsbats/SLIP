"""Local resolver queues and write authority over native dicts and lists."""

import copy
from collections import Counter
from collections.abc import Mapping, MutableMapping, MutableSequence, Sequence
from concurrent.futures import ThreadPoolExecutor
from contextvars import ContextVar
from operator import index
from threading import Condition, RLock
from uuid import uuid4

from .slip_persistence import active_metadata


active_services = ContextVar("resolver_services", default=None)
current_owner = ContextVar("resolver_owner", default=None)
# None outside a path, otherwise the owners held until its final copy.
reading = ContextVar("resolver_reads", default=None)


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


def reflected_fields(value):
    """Only these fields cross ownership. Prepared work and closures stay put."""
    from .slip_core import Code, Generic, Lambda

    if isinstance(value, Code):
        return ("data", "locations")
    if isinstance(value, Generic):
        return ("meta", "implementations", "interface")
    if isinstance(value, Lambda):
        return ("meta", "sig", "body")
    return ()


def copy_reflected(value, memo, transfer):
    """Copy the editable part of a definition, retaining its prepared work."""
    result = type(value).__new__(type(value))
    memo[id(value)] = value, result
    names = reflected_fields(value)
    if names:
        result.__dict__ = vars(value).copy()
        for name in names:
            setattr(result, name, transfer(getattr(value, name), memo))
    else:
        # A symbolic record (path, signature, etc.) is editable in full.
        result.__dict__ = transfer(vars(value), memo)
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
        return memo[key][1]
    if type(value) in _SYMBOL_TYPES:
        return copy_reflected(value, memo, clone_data)
    result = value.copy()
    memo[key] = value, result
    children = result.items() if type(result) is dict else enumerate(result)
    for name, item in children:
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
    if value is not _DELETED:
        if memo is None:
            memo = {}
        if isinstance(key, slice):
            value = [owner.admit(item, memo) for item in value]
        else:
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
    if isinstance(key, slice) and value is not _DELETED:
        return [owner.view(item) for item in value]
    return owner.view(value)


class Services:
    def __init__(self):
        self.metadata = active_metadata.get()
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
    """One queue per service. Only its active turn uses the shadows.

    Committed containers hold original links. Reads substitute views lazily;
    stores turn those views back into links, copying only incoming data.
    """

    def __init__(self, services, root):
        self.services = services
        self.root = root
        self.queue = ThreadPoolExecutor(1, thread_name_prefix="slip-resolver")
        self.requests = {}
        self.waiting_for = Counter()
        self.publication = Condition()
        self.readers = 0
        self.reset_turn()

    def reset_turn(self):
        """Only the current writer owns these links and pending changes."""
        self.working = None
        self.views = {}
        self.originals = {}
        self.edited = {}

    def turn(self, operation):
        """Run one writer. Copy its answer before publishing any changes."""
        metadata = active_metadata.set(self.services.metadata)
        services = active_services.set(self.services)
        token = current_owner.set(self)
        try:
            self.working = self.view(self.root)
            result = clone_data(operation())
            self.commit()
            return result
        finally:
            current_owner.reset(token)
            active_services.reset(services)
            active_metadata.reset(metadata)
            self.reset_turn()

    def original(self, value):
        return self.originals.get(id(value), value)

    def remember_view(self, original, working):
        """Register both directions before following any cyclic fields."""
        self.views[id(original)] = working
        self.originals[id(working)] = original
        return working

    def committed_read(self):
        owners = reading.get()
        if owners is None or self in owners:
            return
        with self.publication:
            self.readers += 1
        reading.set((*owners, self))

    def release_read(self):
        with self.publication:
            self.readers -= 1
            if not self.readers:
                self.publication.notify_all()

    def read(self, container, value):
        if current_owner.get() is not self or id(container) not in self.originals:
            raise PermissionError("Working resolver reference outside its request")
        return self.view(value)

    def view(self, value):
        """Follow this lazily. Aliases of the same object share one view."""
        if type(value) in (int, str, float, bool, type(None)):
            return value
        from .slip_core import _SYNTAX

        key = id(value)
        if key in self.views:
            return self.views[key]
        if value is self.root:
            return self.remember_view(value, WorkingRoot(self, value))
        if type(value) is PrivateDict and value.owner is self:
            return self.remember_view(value, ShadowDict(self, value))
        if type(value) is PrivateList and value.owner is self:
            return self.remember_view(value, ShadowList(self, value))

        names = reflected_fields(value)
        if not names and not isinstance(value, _SYNTAX):
            return value
        result = self.remember_view(value, type(value).__new__(type(value)))
        if names:
            result.__dict__ = vars(value).copy()
            for name in names:
                setattr(result, name, self.view(getattr(value, name)))
        else:
            result.__dict__ = PrivateDict()
            result.__dict__.owner = self
            for name, child in vars(value).items():
                result.__dict__[name] = self.view(child)
        return result

    def admit(self, value, memo):
        """Copy incoming data. Only links already inside this owner stay live."""
        from .slip_core import Code, Generic, Lambda, Scope, _SYMBOL_TYPES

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
        if type(value) in (dict, PrivateDict, list, PrivateList):
            mapping = isinstance(value, dict)
            result = PrivateDict() if mapping else PrivateList()
            memo[key] = value, result
            result.owner = self
            if mapping:
                for name, child in value.copy().items():
                    result[name] = self.admit(child, memo)
            else:
                result.extend(self.admit(child, memo) for child in value.copy())
            return result
        if type(value) in _SYMBOL_TYPES or isinstance(value, (Generic, Lambda)):
            if isinstance(value, Code):
                storage = value.data
            elif isinstance(value, (Generic, Lambda)):
                storage = value.meta
            else:
                storage = vars(value)
            if type(storage) in PRIVATE and storage.owner is self:
                return value
            result = copy_reflected(value, memo, self.admit)
            if isinstance(value, Lambda):
                result.guards = value.guards.copy()
            return result
        if isinstance(value, (MutableMapping, MutableSequence)):
            raise TypeError("Local resolver state requires native dicts and lists")
        return value

    def commit(self):
        """Publish the turn's edits together after committed readers finish."""
        from .slip_core import Code

        with self.publication:
            while self.readers:
                self.publication.wait()
            for view in self.views.values():
                if type(view) in SHADOWS:
                    view.publish()
                elif isinstance(view, Code):
                    self.original(view).publish_preparation(view)
            for record in self.edited.values():
                fields = vars(self.original(record))
                for name, value in vars(record).items():
                    fields[name] = self.original(value)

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

        def release(_):
            with lock:
                del requests[request_id]

        job.add_done_callback(release)  # Immediate for an already completed turn.

    def dispatch(self, generic, args, scope, named, host, submit, rejected=()):
        # Snapshot arguments, not overloads. Match the published methods in turn.
        memo = {}
        generic = self.original(generic) if current_owner.get() is self else generic
        args = [clone_data(v, memo) for v in args]
        if named is not None:
            named = {k: clone_data(v, memo) for k, v in named.items()}
        if host:
            host = {k: clone_data(v, memo) for k, v in host.items()}

        def rematch():
            return generic.select(args, scope, named, host, queued=self, rejected=rejected)

        return self.request(rematch, submit=submit)

    def request(self, operation, *, submit=False):
        """One request identity, one queued turn, optionally wait for its result."""
        request_id = uuid4()
        blocked = () if submit else self.begin_wait()
        try:
            job = self.deliver(request_id, operation)
            return job if submit else job.result()
        finally:
            self.finish_delivery(request_id)
            if blocked:
                self.end_wait(blocked)

    def deliver(self, request_id, operation):
        # Exceptions from the body surface at job.result(), outside retries.
        for attempt in range(3):
            try:
                return self.accept(request_id, operation)
            except (ConnectionError, TimeoutError):
                if attempt == 2:
                    raise

    def begin_wait(self):
        # A synchronous call delays both the caller's next turn and every
        # publication held by the path evaluating this call. Concurrent
        # readers may independently wait for the same owner.
        blocked = reading.get() or ()
        caller = current_owner.get()
        if caller:
            blocked = (*blocked, caller)
        if not blocked:
            return ()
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
        return blocked

    def end_wait(self, blocked):
        with self.services.lock:
            for owner in blocked:
                owner.waiting_for[self] -= 1
                if not owner.waiting_for[self]:
                    del owner.waiting_for[self]
