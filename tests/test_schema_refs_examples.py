from collections import UserDict
from collections.abc import Mapping
from unittest.mock import Mock, patch

import pytest

from slip import ScriptRunner
from slip import slip_core as core
from slip import slip_library as library
from slip.slip_core import Path as SlipPath, PathLiteral


@pytest.mark.parametrize(("source", "expected"), [
    ("User: schema #{name: `string`}; #[is-schema User, is-a User Schema, "
     "is-scope User]", [True, True, True]),
    ("User: schema #{name: `string`}; validate #{name: 'Ada', extra: 1} User",
     {"name": "Ada"}),
    ("Base: schema #{port: default 80, host: default 'localhost'}; "
     "Child: create Base [port: default 8080]; validate #{} Child",
     {"port": 8080, "host": "localhost"}),
    ("Address: schema #{zip: `int`, country: default 'GB'}; "
     "Profile: schema #{name: `string`, address: optional Address, "
     "nickname: optional `string`, active: default true}; "
     "validate #{name: 'Ada', address: #{zip: 123}} Profile",
     {"name": "Ada", "address": {"zip": 123, "country": "GB"},
      "active": True}),
    ("Profile: schema #{name: `string`, active: default true}; "
     "validate #{name: 'Ada', active: false} Profile",
     {"name": "Ada", "active": False}),
    ("T: schema #{amount: `number`}; validate #{amount: 1.5} T",
     {"amount": 1.5}),
    ("x: 1; r: ref `x`; first: r; x: 2; #[first, r]", [1, 2]),
    ("d: #{hp: 10}; r: ref `d.hp`; d: #{hp: 20}; r", 20),
    ("x: 1; rx: ref `x`; c: cell {x: rx} [x + 1]; "
     "first: c; x: 2; #[first, c]", [2, 3]),
    ("d: #{hp: 50}; c: cell {hp: `d.hp`} [hp < 60]; c", True),
    ("make: fn {x} [cell {x: `x`} [x + 1]]; c: make 7; c", 8),
    ("add: fn {x, y} [x + y] |example {x: 2, y: 3 -> 5}; test add", 1),
    ("x: 2; y: 3; add: fn {x, y} [x + y]; "
     "example add {x, y -> 5}; test add", 1),
    ("h: fn {x} [x + 1] |example {x: 1 -> 2} |example {x: 2 -> 3}; test h", 2),
    ("g: fn {x} [x] |example {x: 1 -> 1}; g: fn {x, y} [x + y]; "
     "example g {x: 2, y: 3 -> 5}; test g", 2),
    ("f: fn {x} ['guarded'] |where [x > 0] |where [x < 10]; "
     "f: fn {x} ['other']; #[f -1, f 5, f 11]", ["other", "guarded", "other"]),
])
def test_schemas_derived_reads_and_examples(source, expected):
    with ScriptRunner() as runner:
        result = runner.handle_script(source)
        assert result.status == "ok", result.error_message
        assert result.value == expected


@pytest.mark.parametrize("binding", ["local", "inherited", "missing"])
def test_schema_lookup_uses_the_root_and_preserves_inheritance(binding):
    base = core.make_scope()
    parent = core.make_scope()
    root = core.Scope(parent=parent)
    if binding == "local":
        root["Schema"] = base
    elif binding == "inherited":
        parent["Schema"] = base
    frame = core.Scope({"Schema": core.make_scope()}, parent=root)
    address = core.make_scope({"zip": PathLiteral(SlipPath(["int"]))})
    address["meta"]["parent"] = base
    profile = core.make_scope({"address": address})
    data = {"address": {"zip": 123, "extra": 0}}
    with patch.object(core, "scope_key", wraps=core.scope_key) as normalize, \
            patch.object(root, "lookup", wraps=root.lookup) as lookup:
        result = library.validate(data, profile, scope=frame)
    lookup.assert_called_once_with("Schema")
    normalize.assert_not_called()
    if binding == "missing":
        assert result["address"] is data["address"]
    else:
        assert result == {"address": {"zip": 123}}


def test_native_markers_use_live_inherited_names_without_key_conversion():
    parent = core.Scope({
        "__marker__": PathLiteral(SlipPath(["default"])), "value": 42,
    })
    field = core.Scope(parent=parent)
    schema = core.make_scope({"x": field})
    root = core.Scope()
    with patch.object(core, "scope_key", wraps=core.scope_key) as normalize:
        assert library.validate({}, schema, scope=root) == {"x": 42}
        parent.bind_name("__marker__", PathLiteral(SlipPath(["optional"])))
        parent.bind_name("type", PathLiteral(SlipPath(["int"])))
        assert library.validate({}, schema, scope=root) == {}
        assert library.validate({"x": 7}, schema, scope=root) == {"x": 7}
        normalize.assert_not_called()


@pytest.mark.parametrize("factory", [core.Scope, core.make_scope])
def test_nested_validation_reuses_the_schema_receiver_kind(factory):
    from slip.slip_library import validate

    base = factory({"country": {
        "__marker__": PathLiteral(SlipPath(["default"])), "value": "GB",
    }})
    address = factory({"zip": PathLiteral(SlipPath(["int"]))})
    profile = factory({"address": {
        "__marker__": PathLiteral(SlipPath(["optional"])), "type": address,
    }})
    profile["meta"]["parent"] = base
    address["meta"]["parent"] = "Schema"
    scope = core.Scope({"Schema": base})
    data = {"address": {"zip": 123, "extra": 0}}
    check = Mock(wraps=isinstance)
    with patch.object(core, "isinstance", check, create=True), \
            patch.object(library, "isinstance", check, create=True):
        result = validate(data, profile, scope=scope)
    assert result == {
        "country": "GB", "address": {"country": "GB", "zip": 123},
    }
    for receiver in (profile, address, base):
        assert sum(value is receiver and kind is core.Scope
                   for (value, kind), _ in check.call_args_list) == 1


@pytest.mark.parametrize("resolved", [False, True])
@pytest.mark.parametrize("factory", [core.Scope, core.make_scope])
def test_validation_starts_at_the_classified_prototype(factory, resolved):
    base = factory({"zip": PathLiteral(SlipPath(["int"]))})
    root = core.Scope({"Schema": base})
    field = PathLiteral(SlipPath(["Schema"])) if resolved else base
    schema = core.make_scope({"address": field})
    data = {"address": {"zip": 123, "extra": 0}}
    with patch.object(library, "scope_chain", wraps=core.scope_chain) as walk:
        result = library.validate(data, schema, scope=root)
    assert result == {"address": {"zip": 123}}
    start, _, known = walk.call_args_list[1].args
    assert start[0] is base
    assert start is known


def test_schema_alias_matches_by_type_id_but_keeps_its_own_fields():
    base = core.make_scope()
    alias = core.make_scope({"zip": PathLiteral(SlipPath(["int"]))})
    alias["meta"]["type-id"] = base["meta"]["type-id"]
    root = core.Scope({"Schema": base})
    schema = core.make_scope({"address": alias})
    data = {"address": {"zip": 123, "extra": 0}}
    assert library.validate(data, schema, scope=root) == {
        "address": {"zip": 123},
    }


def test_nested_validation_reads_each_schema_marker_once():
    from slip.slip_core import Scope, make_scope
    from slip.slip_library import validate

    class Schema(dict):
        reads = 0

        def get(self, key, default=None):
            if key == "meta":
                self.reads += 1
            return super().get(key, default)

    base = make_scope(Schema())
    address = make_scope(Schema(zip=PathLiteral(SlipPath(["int"]))))
    profile = make_scope(Schema(address=address))
    address["meta"]["parent"] = "Schema"
    profile["meta"]["parent"] = base
    scope = Scope({"Schema": base})
    for schema in (base, profile, address):
        schema.reads = 0
    data = {"address": {"zip": 123, "extra": 0}}
    assert validate(data, profile, scope=scope) == {"address": {"zip": 123}}
    assert (base.reads, profile.reads, address.reads) == (1, 1, 1)


@pytest.mark.parametrize("factory", [dict, UserDict, core.Scope])
def test_validation_checks_each_mapping_once(factory):
    base = core.make_scope()
    scope = core.Scope({"Schema": base})
    address = core.make_scope(UserDict(zip=PathLiteral(SlipPath(["int"]))))
    address["meta"]["parent"] = base
    profile = core.make_scope({"address": address})
    inner = factory({"zip": 123, "extra": 0})
    data = factory({"address": inner})
    check = Mock(wraps=isinstance)
    with patch.object(core, "isinstance", check, create=True), \
            patch.object(library, "isinstance", check, create=True):
        result = library.validate(data, profile, scope=scope)
    assert result == {"address": {"zip": 123}}
    for receiver in (data, address, inner):
        assert sum(value is receiver and kind is Mapping
                   for (value, kind), _ in check.call_args_list) == 1


def test_invalid_mapping_at_root_raises_but_nested_errors_accumulate():
    base = core.make_scope()
    scope = core.Scope({"Schema": base})
    profile = core.make_scope({"first": base, "second": base, "last": base})
    with pytest.raises(TypeError, match="^validate expects a mapping$"):
        library.validate(None, profile, scope=scope)
    with pytest.raises(core.Failure) as error:
        library.validate({"first": None, "second": 5}, profile, scope=scope)
    assert error.value.error["data"] == [
        {"field": "first", "error": "expected mapping"},
        {"field": "second", "error": "expected mapping"},
        {"field": "last", "error": "field is required"},
    ]


@pytest.mark.parametrize("optional", [False, True])
def test_schema_type_reference_tracks_live_constraint_and_nested_schema(
    optional,
):
    base = core.make_scope()
    integer = PathLiteral(SlipPath(["int"]))
    root = core.Scope({"Schema": base, "Choice": integer})
    field = SlipPath(["Choice"])
    if optional:
        field = {"__marker__": PathLiteral(SlipPath(["optional"])),
                 "type": field}
    schema = core.make_scope({"x": field})
    assert library.validate({"x": 7}, schema, scope=root) == {"x": 7}
    with pytest.raises(core.Failure) as error:
        library.validate({"x": "Ada"}, schema, scope=root)
    assert error.value.error["data"] == [
        {"field": "x", "error": "expected type `int`, got `string`"},
    ]

    root["Choice"] = core.Sig(logic="or", types=[
        integer, PathLiteral(SlipPath(["string"])),
    ])
    assert library.validate({"x": "Ada"}, schema, scope=root) == {"x": "Ada"}
    nested = core.make_scope({"n": integer})
    nested["meta"]["parent"] = base
    root["Choice"] = nested
    data = {"x": {"n": 7, "extra": 0}}
    assert library.validate(data, schema, scope=root) == {"x": {"n": 7}}

    root["Choice"] = "int"
    assert library.validate(data, schema, scope=root)["x"] is data["x"]
    del root["Choice"]
    with pytest.raises(KeyError):
        library.validate(data, schema, scope=root)


def test_schema_collects_leaf_errors_in_field_order():
    with ScriptRunner() as runner:
        result = runner.handle_script("""
            Address: schema #{zip: `int`}
            Profile: schema #{name: `string`, address: Address, age: `int`}
            do [validate #{name: 7, address: #{zip: 'wrong'}} Profile]
        """)
        assert result.status == "ok", result.error_message
        error = result.value["error"]
        assert error["code"] == PathLiteral(SlipPath(["invalid"]))
        names = [item["field"] for item in error["data"]]
        assert names == ["name", "zip", "age"]
        assert "expected type" in error["data"][0]["error"]
        assert error["data"][2]["error"] == "field is required"


def test_example_failures_and_test_all_summaries():
    with ScriptRunner() as runner:
        result = runner.handle_script("""
            module: scope #{}
            run-with [
                f: fn {x} [x + 1] |example {x: 1 -> 2} |example {x: 1 -> 3}
                g: fn {x} [x] |example {x: 1 -> 1}
            ] module
            do [test-all module]
        """)
        assert result.status == "ok", result.error_message
        summary = result.value["error"]["data"]
        assert summary["with-examples"] == 2
        assert summary["passed"] == summary["failed"] == 1
        assert summary["details"][0]["name"] == "f"
        failed = runner.handle_script("test module.f")
        assert failed.status == "err"
        assert failed.error["data"] == [
            {"index": 1, "expected": 3, "actual": 2},
        ]


def test_ref_does_not_perform_io_until_read(tmp_path):
    path = tmp_path / "data.slip"
    with ScriptRunner() as runner:
        defined = runner.handle_script(f"r: ref `file://{path}`; 7")
        assert defined.status == "ok", defined.error_message
        path.write_text("40 + 2")
        read = runner.handle_script("#[is-code r, run r]")
        assert read.status == "ok" and read.value == [True, 42]
