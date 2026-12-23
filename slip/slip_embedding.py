"""The Python boundary over native containers and the independent evaluator."""

import inspect
from collections.abc import Mapping
from concurrent.futures import Future
from dataclasses import dataclass, field
from importlib.resources import files
from pathlib import Path

from .slip_core import (
    Failure, Generic, Lambda, Locator, PathLiteral, Return, Scope, Transaction,
    convert_path, error_details, execute, get_path, invoke, is_list,
    scope_parent,
)
from .slip_jobs import job_result
from .slip_cache import load_code, load_resolved
from .slip_library import library_scope
from .slip_persistence import active_metadata, metadata_cache
from .slip_resources import Resources
from .slip_resolvers import Services, active_services
from .slip_syntax import parse, to_path


@dataclass
class ExecutionResult:
    status: str
    value: object = None
    error: dict | None = None
    side_effects: list = field(default_factory=list)
    error_token: dict | None = None

    @property
    def error_message(self):
        return self.error["message"] if self.error is not None else None

    @property
    def slip_result(self):
        return self.value


class SLIPHost:
    """Base for application-owned hosts; runners borrow injected instances."""


def slip_api_method(function):
    function._slip_api_method = True
    return function


def as_slip(value, *, scope):
    scope_parent(value, scope)
    return value


def missing_host_data(object_id):
    raise RuntimeError("host-data is not configured")


class ScriptRunner:
    def __init__(self, host_object=None, host_data=None, *, http_client=None,
                 background_io=True):
        self.root_scope = library_scope()
        self.services = None
        self._metadata = metadata_cache()
        self.scope = Scope(parent=self.root_scope)
        self.host_data = (
            host_data if host_data is not None else missing_host_data
        )
        host_methods = {}
        if host_object is not None:
            for name, member in inspect.getmembers(type(host_object)):
                if getattr(member, "_slip_api_method", False):
                    host_methods[name.replace("_", "-")] = getattr(
                        host_object, name,
                    )
        self.library = load_code(
            files(__package__).joinpath("root.slip"), source_path="<stdlib>",
        )
        self.root_scope.meta["source_path"] = "<stdlib>"
        self.resources = Resources(self.root_scope, http_client,
                                   background_io=background_io)
        self.root_scope.bindings.update({
            "host-data": self.host_data, "host-object": self.host_object,
            "as-slip": as_slip,
            "resource": self.resources.resource, "get": self.resources.get,
            "put": self.resources.put, "del": self.resources.delete,
            "post": self.resources.post,
            "import": self.resources.import_module,
            "resolver": self._resolver,
            "submit": self.submit, "job-done": Future.done,
            "job-result": job_result,
        })
        self.root_scope.bindings.update(host_methods)
        self.loaded = False
        self.closed = False

    def _resolver(self, mapping):
        if self.closed:
            raise RuntimeError("ScriptRunner is closed")
        if self.services is None:
            self.services = Services()
            active_services.set(self.services)
        return self.services.create(mapping)

    @property
    def source_dir(self):
        return self.resources.source_dir

    @source_dir.setter
    def source_dir(self, directory):
        self.resources.source_dir = directory

    def host_object(self, object_id, *, scope):
        self.resources.check_host_thread()
        if isinstance(object_id, Mapping) or is_list(object_id):
            return as_slip(object_id, scope=scope)
        value = invoke(self.host_data, [object_id], scope)
        return as_slip(value, scope=scope)

    def handle_file(self, path):
        """Execute a file using the persistent symbolic Code cache."""
        return self._run(None, source_path=Path(path).resolve())

    def handle_script(self, source, *, source_path=None):
        def run(frame):
            path = str(source_path) if source_path is not None else None
            code = parse(source, source_path=path)
            return execute(code, frame)

        return self._run(run, source_path=source_path)

    def _frame(self):
        root = self.root_scope
        frame = Scope(parent=root, _inherit_keys=("imports",))
        ordinary = type(root) is Scope and type(root.meta) is dict
        frame.bindings = self.scope
        frame.effects = []
        return frame, ordinary

    def _initialize(self):
        if not self.loaded:
            execute(self.library, self.root_scope)
            self.loaded = True

    def _run(self, operation, *, source_path=None):
        self.resources.check_host_thread()
        if self.closed:
            raise RuntimeError("ScriptRunner is closed")
        frame, ordinary = self._frame()
        file = operation is None
        if source_path is None:
            frame.meta["source_dir"] = str(self.source_dir or Path.cwd())
            frame.meta["source_path"] = "<script>"
        else:
            # A host getter may have redirected the file during inheritance.
            path = (source_path if file and ordinary
                    else Path(source_path).resolve())
            frame.meta["source_dir"] = str(path.parent)
            frame.meta["source_path"] = str(source_path)
        token = active_metadata.set(self._metadata)
        services = active_services.set(self.services)
        try:
            initializing = not self.loaded
            self._initialize()
            if file:
                # Library execution can also replace the file before reading.
                code = (load_code(source_path) if initializing
                        else load_resolved(path))
                value = execute(code, frame)
            else:
                value = operation(frame)
        except Return as returned:
            value = returned.value
        except Exception as error:
            details = error_details(error)
            if not isinstance(error, Failure):
                details["message"] = format_error(error)
                frame.effects.append({"topics": ["stderr"],
                                      "message": details["message"]})
            details.setdefault("trace", list(getattr(error, "slip_trace", [])))
            return ExecutionResult("err", error=details,
                                   side_effects=list(frame.effects),
                                   error_token=getattr(
                                       error, "error_token", None,
                                   ))
        finally:
            active_services.reset(services)
            active_metadata.reset(token)
        return ExecutionResult("ok", value, side_effects=list(frame.effects))

    def import_public_module(self, target):
        from .slip_public import PublicModule

        self.resources.check_host_thread()
        if self.closed:
            raise RuntimeError("ScriptRunner is closed")
        token = active_metadata.set(self._metadata)
        services = active_services.set(self.services)
        try:
            self._initialize()
            frame, _ = self._frame()
            frame.meta["source_dir"] = str(self.source_dir or Path.cwd())
            exports = self.resources.import_module(target, scope=frame)
            return PublicModule(self, exports)
        finally:
            active_services.reset(services)
            active_metadata.reset(token)

    def submit(self, operation, args=(), *, scope=None):
        self.resources.check_host_thread()
        if self.closed:
            raise RuntimeError("ScriptRunner is closed")
        scope = self.scope if scope is None else scope
        worker = self.resources.worker
        if worker is None and not isinstance(operation, (Generic, Lambda)):
            raise RuntimeError(
                "Background I/O is disabled (background_io=False)",
            )
        if isinstance(operation, str):
            operation = to_path(operation)
        if isinstance(operation, PathLiteral):
            path = operation.path
            if path.keys and isinstance(path.keys[0], Locator):
                return self.resources.submit(path, args, scope=scope)
            if path.mode != "get":
                raise TypeError("Expected an async function get-path")
            operation = get_path(convert_path(path, scope, None), scope)
        if isinstance(operation, Lambda):
            operation = Generic([operation])
        if isinstance(operation, Generic):
            if not any(isinstance(fn, Transaction) for fn in operation.implementations):
                raise TypeError("Expected a resolver transaction; SLIP tasks are deferred")
            token = active_services.set(self.services)
            try:
                return operation(*args, scope=scope, submit=True)
            finally:
                active_services.reset(token)
        return worker.submit(operation, *args)

    def close(self):
        self.resources.check_host_thread()
        if self.services is not None:
            self.services.close()
        self.resources.close()
        self._metadata.cache_clear()
        self.closed = True

    def __enter__(self):
        return self

    def __exit__(self, *exception):
        self.close()


def format_error(error):
    prefix = "" if isinstance(error, SyntaxError) \
        else type(error).__name__ + ": "
    message = prefix + str(error)
    trace = getattr(error, "slip_trace", [])
    if trace:
        first = trace[0]
        message += f"\nin line {first.get('line', '?')} of {first['file']}"
        if first["source"]:
            message += "\n" + first["source"]
            message += "\n" + " " * max(0, first.get("col", 1) - 1) + "^"
        message += "\nSLIP stacktrace:"
        for entry in reversed(trace):
            message += f"\n  {entry['file']}:{entry.get('line', '?')} "
            message += entry.get("text", "")
    return message
