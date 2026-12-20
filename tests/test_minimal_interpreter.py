"""Whole programs exercising the same bound body in different environments."""

import gc
import operator
import weakref

import pytest

from slip import slip_core as core
from slip.slip_library import library_scope
from slip.slip_syntax import parse


def test_binding_without_captures_releases_its_scope_before_collection():
    enabled = gc.isenabled()
    gc.disable()
    try:
        scope = core.Scope()
        original = weakref.ref(scope)
        code = core.bind(parse("i: 42; i"), scope)
        del scope
        assert original() is None
        assert core.execute(code, core.Scope()) == 42
    finally:
        if enabled:
            gc.enable()


def test_prefix_pipe_and_host_read_context_without_invoking_the_target():
    scope = core.language_scope()
    calls = []

    def record(value, *, scope):
        calls.append((value, scope))
        return value

    scope["record"] = record
    prefix, pipe = core.bind(parse("record 5; 6 |record"), scope).stacks
    reader, function, value = prefix
    assert function is pipe[1].target is record
    target, context = pipe[1].prepared
    assert target is function
    assert context is reader
    assert not hasattr(reader, "at_head")
    args = []
    assert reader.read(args, [value], scope) == {"scope": scope}
    assert args == [5] and not calls
    assert core.evaluate(prefix[::-1], scope) == 5
    assert core.evaluate(pipe[::-1], scope) == 6
    assert core.invoke(record, [7], scope) == 7
    assert calls == [(5, scope), (6, scope), (7, scope)]


def test_live_name_has_one_lookup_in_prefix_and_value_positions():
    scope = core.language_scope()
    scope["keep"] = lambda value: value
    prefix, argument, left = core.bind(
        parse("op 5; keep op; op |keep"), scope, {"op"},
    ).stacks
    reads = []
    for target in (operator.neg, abs):
        scope["op"] = core.Get(lambda frame: reads.append(frame) or target)
        reads.clear()
        assert prefix[0].read(scope) is target
        assert core.evaluate(prefix[::-1], scope) == target(5)
        assert core.evaluate(argument[::-1], scope) is target
        assert core.evaluate(left[::-1], scope) is target
        assert reads == [scope] * 4


def test_captured_calls_live_fields_and_each_invocations_own_frame():
    scope = library_scope()
    visits = []

    def record(value, *, scope):
        visits.append((scope, value))
        return value

    scope.update(record=record, combine=operator.add)
    core.execute(parse("""
        sum: fn {rows, transform} [
            n: 0
            foreach {row} rows [
                if [row.visible] [
                    n: combine n (transform row.stats.value)
                ]
            ]
            record n
        ]
    """), scope)
    scope["combine"] = operator.sub
    rows = [{"visible": False}, {"visible": True, "stats": {"value": -3}}]
    scope["rows"] = rows
    scope["absolute"] = abs
    scope["negate"] = operator.neg
    assert core.execute(parse("sum rows absolute"), scope) == 3
    rows[1]["stats"] = {"value": 7}
    assert core.execute(parse("sum rows negate"), scope) == -7
    (a, first), (b, second) = visits
    assert a is not b and a.parent is b.parent is scope
    assert a.meta["caller"] is b.meta["caller"] is scope
    assert (first, second) == (a["n"], b["n"]) == (3, -7)
    assert "n" not in scope


def test_one_binding_observes_later_overloads_and_keeps_rest_precedence():
    scope = core.language_scope()
    core.execute(parse("""
        pick: fn {x, xs...} [1]
        pick: fn {x, y, xs...} [2]
        relay: fn {x} [pick x 3]
    """), scope)
    assert core.execute(parse("relay 4"), scope) == 2
    core.execute(parse("pick: fn {x: int, y} [x + y]"), scope)
    assert core.execute(parse("relay 4"), scope) == 7
    assert core.execute(parse("relay 'a'"), scope) == 2
    with pytest.raises(TypeError, match="No matching method"):
        core.execute(parse("pick"), scope)


def test_nested_writes_and_live_refs_share_the_current_frame():
    scope = core.language_scope()
    scope["ref"] = core.Get(lambda frame: frame["i"])
    code = core.bind(parse("""
        i: total: 0
        while [i < limit] [total: total + ref; i: + 1]
        total
    """), scope)
    for n in (0, 4, 1000):
        frame = core.Scope({"limit": n}, parent=scope)
        assert core.execute(code, frame) == sum(range(n))
        assert frame["i"] == n


def test_bound_writes_consume_the_rhs_without_native_context(monkeypatch):
    scope = core.language_scope()
    code = core.bind(parse("""
        i: 5
        total: i: i + 1
        obj.n: total
        obj.n: + i
    """), scope)

    def unexpected(*args, **kwargs):
        pytest.fail("assignment entered native context injection")

    monkeypatch.setattr(core.lazy_arguments, "read", unexpected)
    monkeypatch.setattr(core, "call_context", unexpected)
    for _ in range(2):
        frame = core.Scope({"obj": {}}, scope)
        assert core.execute(code, frame) == 12
        assert frame.bindings == {"i": 6, "total": 6, "obj": {"n": 12}}


def test_replacement_during_rhs_takes_effect_at_the_next_pipe():
    scope = core.language_scope()
    op = scope["op"] = core.Pipe(operator.add)
    calls = []

    def take(left, *, stack, scope):
        calls.append((left, scope))
        return left * stack.pop()

    def replace():
        op.target = take
        return 1

    scope["replace"] = replace
    code = core.bind(parse("answer: 5 op (replace) op 3"), scope)
    assert core.execute(code, scope) == 18
    assert calls == [(6, scope)]
    assert scope["answer"] == 18


def test_prepared_pipe_does_not_retain_a_replaced_method_receiver():
    class Offset:
        def add(self, left, right, *, scope):
            return left + right + scope["offset"]

    scope = core.language_scope()
    receiver = Offset()
    old = weakref.ref(receiver)
    scope["offset"] = 2
    pipe = scope["op"] = core.Pipe(receiver.add)
    code = core.bind(parse("answer: 5 op 1"), scope)
    assert core.execute(code, scope) == 8
    pipe.target = operator.sub
    del receiver
    assert old() is None
    assert core.execute(code, scope) == 4


def test_saved_alias_can_switch_between_a_live_read_and_a_captured_call():
    scope = core.language_scope()
    alias = scope["op"] = core.Pipe(operator.add)
    code = core.bind(parse("5 op 1"), scope)
    assert core.execute(code, scope) == 6
    alias.reader = lambda frame: frame["operation"]
    scope["operation"] = operator.sub
    assert core.execute(code, scope) == 4
    alias.target = operator.mul
    scope["operation"] = lambda left, right, *, scope: scope
    assert core.execute(code, scope) is scope
    alias.reader = None
    assert core.execute(code, scope) == 5
