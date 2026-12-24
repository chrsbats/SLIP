"""Read Scope markers in place. Only persistent mappings cache metadata."""

from collections.abc import Mapping
from contextvars import ContextVar
from functools import lru_cache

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


def _field(value, key, fields, default=None):
    """Remember presence and value on this record, never the caller's default."""
    if fields is None:
        return value.get(key, default)
    if key not in fields:
        fields[key] = value.get(key, _MISSING)
    result = fields[key]
    return default if result is _MISSING else result


def metadata(value, *, mapping=False):
    """Prefer live Scope metadata. Only look for a stored marker on a miss."""
    if type(value) is not dict and not mapping and not isinstance(value, Mapping):
        return None, False
    fields = None if type(value) is dict else _cached_fields(value)
    marker = _marker_link(value, "meta", fields)
    if marker is not None and _valid_marker(marker, _RUNTIME):
        return marker, False
    marker = _marker_link(value, "__slip__", fields)
    if marker is None:
        return None, False
    _valid_marker(marker, _SERIALIZED)
    return marker, True


def _marker_link(value, key, fields):
    """The link belongs to the object. The marker may have many users."""
    if type(value) is dict:
        return value.get(key)
    if fields is not None:
        return _field(value, key, fields)
    # A host mapping can hide a key that get() would still return.
    if key in value:
        return value.get(key)


def _valid_marker(marker, kind):
    # Validation belongs to the marker, not to each object referring to it.
    fields = None if type(marker) is dict else _cached_fields(marker)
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


def metadata_field(value, key, default=None):
    """A stored prototype name supplies the parent only when parent is absent."""
    fields = _cached_fields(value)
    result = _field(value, key, fields, _MISSING)
    if result is _MISSING and key == "parent":
        return _field(value, "prototype", fields)
    return default if result is _MISSING else result


def metadata_changed(value, key=None):
    """All cached facts depend only on fields of this record."""
    if type(value) is dict:
        return
    fields = _cached_fields(value)
    if fields is None:
        return
    if key is None:
        fields.clear()
        return
    fields.pop(key, None)
    if key in ("parent", "type-id"):
        fields.pop(_RUNTIME, None)
    elif key in ("version", "type"):
        fields.pop(_SERIALIZED, None)
