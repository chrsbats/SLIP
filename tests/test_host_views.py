"""Native host references, metadata Scopes, and zero-copy gateways."""

from etcher import DB, RD, RL

from slip import ScriptRunner
from slip.slip_core import scope_parent


def test_gateway_loads_retain_data_and_prototype_identity():
    raw = {"__slip__": {"type": "scope", "prototype": "Person"}, "hp": 10}
    with ScriptRunner(host_data=lambda object_id: raw) as runner:
        result = runner.handle_script("""
            a: host-object 'id:person'
            b: host-object 'id:person'
            #[a, b]
        """)
        assert result.status == "ok", result.error_message
        first, second = result.value
        assert first is second is raw
        assert scope_parent(first, runner.scope) is \
            scope_parent(second, runner.scope)
        first["hp"] = 20
        assert second["hp"] == raw["hp"] == 20


def test_saved_mapping_element_and_slice_references_retain_originals():
    original_child = {"hp": 10}
    original_items = [{"hp": 1}, {"hp": 2}]
    raw = {"child": original_child, "items": original_items}
    with ScriptRunner(host_data=lambda object_id: raw) as runner:
        result = runner.handle_script("""
            data: host-object 'id:parent'
            child: data.child
            entries: data.items
            entry: entries[0]
            selected: entries[0:1]
        """)
        assert result.status == "ok", result.error_message
        raw["child"] = {"hp": 20}
        raw["items"] = [{"hp": 30}, {"hp": 40}]
        result = runner.handle_script("""
            #[child.hp, entry.hp, entries.hp, selected[0].hp]
        """)
        assert result.status == "ok", result.error_message
        assert result.value == [10, 1, [1, 2], 1]
        result = runner.handle_script("""
            child.hp: + 1
            entry.hp: + 2
            ~entries[1].hp
            #[child.hp, entry.hp]
        """)
        assert result.status == "ok", result.error_message
        assert result.value == [11, 3]
        assert raw == {"child": {"hp": 20}, "items": [{"hp": 30}, {"hp": 40}]}
        assert original_child == {"hp": 11}
        assert original_items == [{"hp": 3}, {}]


def test_saved_sequence_mutates_its_original_native_object():
    original = [1, 2, 3]
    raw = {"items": original}
    with ScriptRunner(host_data=lambda object_id: raw) as runner:
        result = runner.handle_script(
            "data: host-object 'id:p'; data.items",
        )
        assert result.status == "ok", result.error_message
        sequence = result.value
        raw["items"] = [4, 5]
        sequence.insert(1, 9)
        sequence[1:2] = [7, 8]
        del sequence[0]
        assert sequence[:2] == [7, 8]
        assert sequence is original
        assert raw["items"] == [4, 5]
        assert original == [7, 8, 2, 3]


def test_saved_scope_keeps_original_metadata_and_dispatch():
    child = {
        "__slip__": {"type": "scope", "prototype": "Person"}, "hp": 10,
    }
    raw = {"child": child}
    with ScriptRunner(host_data=lambda object_id: raw) as runner:
        loaded = runner.handle_script("""
            Person: scope #{kind: 'person'}
            Monster: scope #{kind: 'monster'}
            describe: fn {value: Person} ['person']
            describe: fn {value: Monster} ['monster']
            any-scope: fn {value: `scope`} [true]
            data: host-object 'id:parent'
            saved: data.child
        """)
        assert loaded.status == "ok", loaded.error_message
        raw["child"] = {
            "__slip__": {"type": "scope", "prototype": "Monster"}, "hp": 20,
        }
        result = runner.handle_script("""
            saved.hp: + 1
            #[describe saved, saved.kind, saved.meta.parent = Person,
              type-of saved = `scope`, any-scope saved, saved.hp,
              describe data.child]
        """)
        assert result.status == "ok", result.error_message
        assert result.value == ["person", "person", True, True, True, 11,
                                "monster"]
        assert runner.scope['saved'] is child and child['hp'] == 11
        assert raw["child"]["hp"] == 20


def test_as_slip_preserves_plain_graph_sharing_and_cycles():
    child = {"n": 1}
    sequence = [child, child]
    sequence.append(sequence)
    raw = {"child": child, "items": sequence}
    raw["self"] = raw
    with ScriptRunner() as runner:
        runner.root_scope["raw"] = raw
        result = runner.handle_script("as-slip raw")
        assert result.status == "ok", result.error_message
        graph = result.value
        assert type(graph) is dict and type(graph["items"]) is list
        assert graph["self"] is graph
        assert graph["child"] is graph["items"][0] is graph["items"][1]
        assert graph["items"][2] is graph["items"]
        graph["child"]["n"] = 2
        assert graph is raw and child["n"] == 2
        again = runner.handle_script("as-slip raw")
        assert again.status == "ok", again.error_message
        assert again.value is graph and again.value["child"]["n"] == 2


def test_as_slip_preserves_shared_cyclic_scopes():
    node = {"__slip__": {"type": "scope", "prototype": "Person"}, "hp": 10}
    node["self"] = node
    node["child"] = {"parent": node}
    raw = [node, node]
    with ScriptRunner() as runner:
        runner.root_scope["raw"] = raw
        result = runner.handle_script("as-slip raw")
        assert result.status == "ok", result.error_message
        first, second = result.value
        assert first is second is node
        assert first["self"] is first and first["child"]["parent"] is first
        assert first['__slip__'] is node['__slip__']
        again = runner.handle_script("as-slip raw")
        assert again.status == "ok", again.error_message
        assert again.value is raw and again.value[0] is first
        assert scope_parent(again.value[0], runner.scope) is \
            scope_parent(first, runner.scope)
        assert node["__slip__"] == {"type": "scope", "prototype": "Person"}


def test_persistent_graph_and_saved_views(tmp_path, monkeypatch):
    def snapshot(container):
        raise AssertionError("Unexpected persistent snapshot")

    monkeypatch.setattr(RD, "__call__", snapshot)
    monkeypatch.setattr(RL, "__call__", snapshot)
    db = DB(str(tmp_path / "host.db"))
    try:
        db["node"] = {
            "__slip__": {"type": "scope", "prototype": "Person"}, "hp": 10,
        }
        node = db["node"]
        node["self"] = node
        db["graph"] = {"first": node, "second": node, "items": [node, node]}
        sequence = db["graph"]["items"]
        sequence.append(sequence)
        db["current"] = {"child": node}
        with ScriptRunner(host_data=lambda key: db[key]) as runner:
            result = runner.handle_script("as-slip (host-data 'graph')")
            assert result.status == "ok", result.error_message
            first = result.value["first"]
            assert first.uid == result.value["second"].uid == node.uid
            assert first["self"].uid == first.uid
            items = result.value["items"]
            assert items[0].uid == items[1].uid == first.uid
            assert items[2].uid == items.uid
            loaded = runner.handle_script("""
                data: host-object 'current'
                data.child
            """)
            assert loaded.status == "ok", loaded.error_message
            saved = loaded.value
            db["current"]["child"] = {
                "__slip__": {"type": "scope", "prototype": "Person"}, "hp": 20,
            }
            assert saved.uid == node.uid and saved["hp"] == 10
            saved["hp"] = 25
            assert db["current"]["child"]["hp"] == 20
            assert node["hp"] == 25
    finally:
        db.shutdown()
