"""Regression examples from the basic interpreter audit."""

import gc
import operator
import weakref
from unittest.mock import patch

import pytest

from slip import slip_core as core, slip_library as library
from slip.slip_syntax import parse


@pytest.mark.parametrize("source, expected", [
    ("tag#(key: note)", 1),
    ("obj.x#(key: note)", 2),
    ("obj.x#(key: note): 3", 3),
])
def test_unused_path_options_never_inspect_host_functions(source, expected):
    class Note:
        @property
        def __signature__(self):
            raise AssertionError("unused metadata was bound")

        def __call__(self):
            raise AssertionError("unused metadata was executed")

    scope = core.Scope({"note": Note(), "tag": lambda: 1, "obj": {"x": 2}})
    code = core.bind(parse(source), scope)
    assert core.execute(code, scope) == expected


def test_dispatch_only_ranks_competitors_and_newest_wins_equal_scores():
    scope = core.language_scope()
    core.execute(parse("""
        pick: fn {x: int} ['first']
        pick: fn {x: string} ['other']
    """), scope)
    with patch.object(core, "method_rank", side_effect=AssertionError):
        assert core.execute(parse("pick 1"), scope) == "first"
    core.execute(parse("pick: fn {x: int} ['latest']"), scope)
    assert core.execute(parse("pick 1"), scope) == "latest"


def test_saved_parent_writes_stay_with_the_original_marker():
    scope = core.language_scope()
    original = {"type": "scope"}
    obj = scope["obj"] = {"__slip__": original}
    scope["Base"] = core.make_scope()
    core.execute(parse("""
        saved: obj.meta
        obj.__slip__: #{type: 'scope'}
        saved.parent: Base
    """), scope)
    assert original == {"type": "scope", "prototype": "Base"}
    assert obj["__slip__"] == {"type": "scope"}


def test_validation_reads_the_located_parent_once_and_honors_host_lookup():
    class Parent(dict):
        reads = 0

        def get(self, key, default=None):
            if key == "meta":
                self.reads += 1
            return super().get(key, default)

    class Adjusted(core.Scope):
        def lookup(self, key):
            return super().lookup(key) + 3

    schema = core.make_scope({"x": core.PathLiteral(core.Path(["int"]))})
    parent = Parent(meta={"parent": None}, x=4)
    data = {"meta": {"parent": parent}}
    scope = core.Scope()
    assert library.validate(data, schema, scope=scope) == {"x": 4}
    assert parent.reads == 1
    adjusted = Adjusted(parent=core.Scope({"x": 4}))
    assert library.validate(adjusted, schema, scope=scope) == {"x": 7}


@pytest.mark.parametrize("argument", ["keep foreach", "foreach |keep"])
def test_passing_a_binder_does_not_make_other_calls_dynamic(argument):
    scope = library.library_scope()
    scope["keep"] = lambda value: value
    with patch.object(core, "captured_value", side_effect=AssertionError):
        result = core.execute(parse("""
            work: fn {} [
                """ + argument + """
                i: 0
                while [i < 10] [i: i + 1]
                i
            ]
            work
        """), scope)
    assert result == 10


def test_assigned_dynamic_binder_shadows_the_same_names_as_a_plain_call():
    scope = library.library_scope()
    scope["target"] = operator.add
    assert core.execute(parse("""
        work: fn {each} [
            ignored: each {target} #[core-function `core-sub`] [none]
            target 10 3
        ]
        work foreach
    """), scope) == 7


@pytest.mark.parametrize("access", [
    "xs(target: 0)", "xs[(target: 0)]", "xs[(target: 0):1]",
    "xs[0:target: 0]", "xs(target: 0): 1",
])
def test_path_calculations_assign_in_the_enclosing_frame(access):
    scope = library.library_scope()
    scope["target"] = lambda: 99
    source = "f: fn {xs} [" + access + "; target]; f #[1]"
    assert core.execute(parse(source), scope) == 0


def test_later_computed_binder_affects_an_earlier_block():
    scope = library.library_scope()
    scope["target"] = lambda: 99
    assert core.execute(parse("""
        work: fn {xs} [
            before: [target]
            xs(foreach {target} #[0] [none]; 0)
            do before
        ]
        (work #[1]).value
    """), scope) == 0


def test_update_pipe_can_bind_names_from_the_old_value():
    scope = library.library_scope()
    scope.update(target=operator.add, items=[operator.sub])
    assert core.execute(parse("""
        work: fn {sig} [
            sig: |foreach items [none]
            target 10 3
        ]
        work {target}
    """), scope) == 7


def test_unary_update_can_bind_but_defining_an_alias_does_not_call_it():
    scope = library.library_scope()
    calls = []

    def install(sig, *, scope):
        calls.append(sig)
        scope[sig.parameters[0].name] = operator.sub

    install.meta = {"binds": 0}
    scope.update(target=operator.add, install=install)
    assert core.execute(parse("""
        work: fn {sig} [
            alias: |install
            sig: |install
            target 10 3
        ]
        work {target}
    """), scope) == 7
    assert len(calls) == 1


def test_inserted_live_pipe_discovers_a_binder_without_reading_it():
    scope = library.library_scope()
    scope.update(target=operator.add, items=[operator.sub])
    reads = []

    def reader(frame):
        reads.append(frame)
        return frame["foreach"]

    source = parse("{target} |foreach items [none]; target 10 3")
    source[0][1] = core.Pipe(reader=reader)
    code = core.bind(source, scope)
    assert not reads
    frame = core.Scope(parent=scope)
    assert core.execute(code, frame) == 7
    assert reads == [frame]


@pytest.mark.parametrize("source, expected, stored", [
    ("players.hp[< 50]", [10], {"hp": 10}),
    ("players.hp[< 50]: + 1", [11], {"hp": 11}),
    ("~players.hp[< 50]", 10, {}),
])
def test_filter_consumes_the_value_that_passed(source, expected, stored):
    class Player(dict):
        reads = 0

        def __getitem__(self, key):
            if key == "hp":
                self.reads += 1
                if self.reads > 1:
                    return 99
            return super().__getitem__(key)

    player = Player(hp=10)
    scope = core.language_scope()
    scope["players"] = [player]
    assert core.execute(core.bind(parse(source), scope), scope) == expected
    assert player.reads == 1 and player == stored


@pytest.mark.parametrize("path", [
    "rows.x", "rows::x", "rows[:].x", "rows.x[> 0]", "rows[.ok].x",
])
def test_selected_cell_is_read_once_per_result(path):
    scope = library.library_scope()
    code = parse("""
        n: 5
        obj: #{ok: true, x: cell {} [emit 'read' n; n]}
        rows: #[obj]
        n: 8
    """ + path)
    assert core.execute(code, scope) == [8]
    assert scope.effects == [{"topics": ["read"], "message": 8}]


def test_selected_references_follow_replacement_and_copy_only_final_values():
    scope = library.library_scope()
    core.execute(parse("""
        state: #{hp: 10}
        obj: #{x: ref `state`}
        rows: #[obj, obj]
        state: #{hp: 30}
    """), scope)
    assert core.execute(parse("rows.x.hp"), scope) == [30, 30]
    first, second = core.execute(parse("rows::x"), scope)
    assert first is second and first is not scope["state"]
    assert first == {"hp": 30}


@pytest.mark.parametrize("path", ["rows.hp", "rows[:].hp", "rows[.hp > 0].hp"])
def test_selection_follows_derived_rows_without_writing_through_them(path):
    reads = []
    row = {"hp": 10}
    scope = core.language_scope()
    scope["rows"] = [core.Get(lambda scope: reads.append(1) or row)]
    assert core.execute(parse(path), scope) == [10]
    assert reads == [1]
    with pytest.raises(PermissionError, match="read-only"):
        core.execute(parse(path + ": 20"), scope)
    assert reads == [1] and row == {"hp": 10}


@pytest.mark.parametrize("path", ["obj.x", "rows.x", "rows.x[> 0]"])
def test_updates_reject_derived_fields_before_invoking_them(path):
    scope = core.language_scope()
    obj = {"x": core.Get(lambda scope: pytest.fail("read during write"))}
    scope.update(obj=obj, rows=[obj])
    with pytest.raises(PermissionError, match="read-only"):
        core.execute(parse(path + ": + 1"), scope)


@pytest.mark.parametrize("path", ["~obj.x", "~rows.x"])
def test_removing_a_reference_returns_its_value_and_only_removes_the_slot(path):
    scope = library.library_scope()
    core.execute(parse("n: 3; obj: #{x: ref `n`}; rows: #[obj]"), scope)
    assert core.execute(parse(path), scope) == 3
    assert scope["obj"] == {} and scope["n"] == 3


def test_bound_code_owns_its_rows_and_reuses_edits_in_one_scope():
    scope = core.language_scope()
    scope["op"] = operator.add
    source = parse("op 10 3")
    bound = core.bind(source, scope)
    source[0][-1] = 8
    row = bound[0]
    assert row[-1] == 3
    row[-1] = 4
    assert core.execute(bound, scope) == 14
    with patch.object(core, "convert", side_effect=AssertionError):
        assert core.execute(bound, scope) == 14
    other = core.Scope({"op": operator.sub})
    assert core.execute(bound, other) == 6
    row[-1] = 5
    assert core.execute(bound, other) == 5
    assert source[0][-1] == 8


def test_edit_does_not_turn_a_live_parameter_into_a_capture():
    scope = core.Scope({"op": operator.add})
    code = core.bind(parse("op 10 3"), scope, {"op"})
    code[0][-1] = 4
    assert core.execute(code, scope) == 14
    scope["op"] = operator.sub
    assert core.execute(code, scope) == 6


@pytest.mark.parametrize("factory", [core.make_scope, core.Scope])
def test_cycles_are_rejected_and_host_mutation_cannot_loop(factory):
    a, b = factory(), factory()
    with pytest.raises(ValueError, match="Cyclic"):
        library.inherit(a, a)
    library.inherit(a, b)
    with pytest.raises(ValueError, match="Cyclic"):
        library.inherit(b, a)
    assert b["meta"]["parent"] is None
    b["meta"]["parent"] = a
    with pytest.raises(ValueError, match="Cyclic"):
        core.member_value(a, "missing")
    with pytest.raises(ValueError, match="Cyclic"):
        core.has_member(a, "missing")
    with pytest.raises(ValueError, match="Cyclic"):
        library.is_a(a, factory())


def test_live_host_callables_are_not_owned_by_the_signature_cache():
    scope = core.language_scope()
    host = scope["host"] = {}
    code = core.bind(parse("host.op 3"), scope, {"host"})
    size = len(scope.signatures)
    refs = []
    for n in range(100):
        host["op"] = lambda x, n=n: x + n
        refs.append(weakref.ref(host["op"]))
        assert core.execute(code, scope) == 3 + n
    host.clear()
    gc.collect()
    assert not any(r() is not None for r in refs)
    assert len(scope.signatures) == size


def test_callback_context_is_lazy_local_and_tracks_alias_changes():
    scope = core.Scope()
    count = [2, 2].count
    with patch.object(core, "bind_context", wraps=core.bind_context) as bind:
        assert library.map_values(count, [], scope=scope) == []
        bind.assert_not_called()
        assert library.map_values(count, [1, 2, 3], scope=scope) == [0, 2, 0]
        assert library.filter_values(count, [1, 2, 3], scope=scope) == [2]
        assert library.reduce_values(operator.add, 0, [1, 2], scope=scope) == 3
        assert bind.call_count == 3

    def first(value):
        alias.target = lambda x, *, scope: x + scope["delta"]
        return value

    scope["delta"] = 10
    alias = core.Pipe(first)
    assert library.map_values(alias, [1, 2, 3], scope=scope) == [1, 12, 13]
