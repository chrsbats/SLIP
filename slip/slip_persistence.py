"""Read Scope markers in place. Only persistent mappings cache metadata."""

from collections.abc import Mapping
from contextvars import ContextVar
from functools import lru_cache, partial

try:
    from etcher import RD
except ModuleNotFoundError as error:
    if error.name != "etcher":
        raise
    RD = ()


def object_identity(value):
    """A prototype walk can encounter a fresh handle for the same object."""
    return (id(value.db), value.uid) if isinstance(value, RD) else id(value)


def stored_id(value, default=None):
    return getattr(value, "uid", default)


def same_record(left, right):
    uid = stored_id(left)
    return uid is not None and uid == stored_id(right) \
        and getattr(left, "db", None) is getattr(right, "db", None)


_MISSING = object()
_RESOLVED = object()
_RUNTIME = object()
_SERIALIZED = object()

active_metadata = ContextVar("active_metadata", default=None)


def metadata_cache(limit=4096):
    @lru_cache(maxsize=limit)
    def fields_for(db, uid):
        return {}
    return fields_for


def _cached_fields(value):
    if isinstance(value, RD):
        cache = active_metadata.get()
        if cache is not None:
            return cache(value.db.rdb, value.uid)


def metadata_field(value, key, default=None, *, fields=_MISSING):
    if fields is _MISSING:
        fields = _cached_fields(value)
    if fields is not None:
        # A missing field is itself a cached result.
        if key in fields:
            result = fields[key]
            return default if result is _MISSING else result
    elif key in ("meta", "__slip__") and key not in value:
        return default
    result = value.get(key, _MISSING)
    if key == "parent" and result is _MISSING:
        result = value.get("prototype")
    if fields is not None:
        fields[key] = result
    return default if result is _MISSING else result


def metadata(value, *, mapping=False):
    """Return the original marker and whether it uses the stored format."""
    if type(value) is dict:
        return _select_marker(value.get)
    fields = _cached_fields(value)
    if fields is None:
        if not mapping and not isinstance(value, Mapping):
            return None, False
        # Host mappings can distinguish an absent key from get(key).
        return _select_marker(partial(metadata_field, value, fields=None))
    if _RESOLVED not in fields:
        get = partial(metadata_field, value, fields=fields)
        fields[_RESOLVED] = _select_marker(get)
    return fields[_RESOLVED]


def _select_marker(get):
    """Runtime Scope metadata takes precedence over a stored marker."""
    marker = get("meta")
    if marker is not None and _valid_marker(marker, _RUNTIME):
        return marker, False
    marker = get("__slip__")
    if marker is None:
        return None, False
    _valid_marker(marker, _SERIALIZED)
    return marker, True


def _valid_marker(marker, kind):
    # Validation belongs to the marker, not to each object referring to it.
    fields = _cached_fields(marker)
    if fields is None:
        return _validate_marker(marker, kind)
    if kind not in fields:
        fields[kind] = _validate_marker(marker, kind)
    return fields[kind]


def _validate_marker(metadata, kind):
    if kind is _RUNTIME:
        return isinstance(metadata, Mapping) and (
            "parent" in metadata or "type-id" in metadata
        )
    if not isinstance(metadata, Mapping):
        raise ValueError("__slip__ metadata must be a mapping")
    if metadata.get("version", 1) != 1:
        raise ValueError("Unsupported __slip__ version")
    if metadata.get("type") != "scope":
        raise ValueError("Unsupported __slip__ type")
    return True


def metadata_changed(value, key=None):
    if type(value) is dict:
        return
    fields = _cached_fields(value)
    if fields is None:
        return
    if key is None:
        fields.clear()
        links = ("meta", "__slip__")
    else:
        fields.pop("parent" if key == "prototype" else key, None)
        if key in ("meta", "__slip__"):
            fields.pop(_RESOLVED, None)
            return
        if key in ("parent", "type-id"):
            fields.pop(_RUNTIME, None)
            links = ("meta",)
        elif key in ("version", "type"):
            fields.pop(_SERIALIZED, None)
            links = ("__slip__",)
        else:
            return
    # Etcher knows the owners even if the marker's entry was evicted.
    cache = active_metadata.get()
    for uid in value.backrefs:
        owner = cache(value.db.rdb, uid)
        if any(stored_id(owner.get(k)) == value.uid for k in links):
            owner.pop(_RESOLVED, None)
