"""Binding and execution remain separate across the documented Code forms."""

import copy
import operator
from unittest.mock import patch

import pytest

from slip import slip_core as core
from slip.slip_library import SOURCE, library_scope
from slip.slip_syntax import parse


def test_local_discovery_visits_each_source_block_once():
    scope = core.language_scope()
    body = parse("if [true] [if [true] [i: x]; i]")
    scope["i"] = 0
    condition, increment = parse("i < 2"), parse("i: + 1")
    with patch.object(core, "local_names", wraps=core.local_names) as scan:
        work = core.Lambda(core.Sig(["x"]), body, scope)
        assert work(7, scope=scope) == 7
        assert scope["i"] == 0
        assert core.while_loop(condition, increment, scope=scope) == 2
    # Code copies share their source rows. Count visits across the copies.
    rows = [id(call.args[0][0]) for call in scan.call_args_list]
    assert len(rows) == len(set(rows)) == 7


def test_nested_assignments_respect_callable_capture_boundaries():
    scope = core.language_scope()
    scope["op"] = lambda: 2
    scope["rows"] = [{"hp": 0}]
    cases = [
        ("if [true] [op: 1]; op", 1),
        ("(op: 1); op", 1),
        ("#{op: 1}; op", 2),
        ("#[op: 0]; op", 0),
        ('"{{op: 1}}"; op', 1),
        ('"{{op: 0}}"; op', 0),
        ("rows[.hp = (op: 0)]; op", 2),
        ("op: 1; #{value: op}", {"value": 1}),
    ]
    methods = [core.Lambda(core.Sig(), parse(source), scope)
               for source, _ in cases]
    scope["op"] = lambda: 3
    for method, (_, expected) in zip(methods, cases):
        assert method(scope=scope) == expected


def test_lexical_lookup_keeps_string_keys_through_prototypes_and_misses():
    prototype = core.Scope({"op": core.add})
    scope = core.Scope(parent={"meta": {"parent": prototype}})
    with patch.object(core, "scope_key", wraps=core.scope_key) as normalize:
        captured = core.bind(parse("op 5 1"), scope)
        late = core.bind(parse("late"), scope)
        normalize.assert_not_called()

    prototype["op"] = lambda a, b: a - b
    prototype["late"] = 7
    assert core.execute(captured, scope) == 6
    assert core.execute(late, scope) == 7
    assert scope[core.PathLiteral(core.Path(["late"]))] == 7


def test_lexical_miss_reads_the_frame_parent_once_and_keeps_it_live():
    class Metadata(dict):
        reads = 0

        def __getitem__(self, key):
            if key == "parent":
                self.reads += 1
            return super().__getitem__(key)

        def get(self, key, default=None):
            if key == "parent":
                self.reads += 1
            return super().get(key, default)

    scope = core.Scope({"Base": core.make_scope({"value": 7})})
    scope.meta = Metadata(scope.meta)
    scope.parent = core.make_scope({"value": 5})
    code = core.bind(parse("value"), scope)
    assert scope.meta.reads == 1
    assert core.execute(code, scope) == 5
    assert scope.meta.reads == 2

    scope.parent = "Base"
    assert core.execute(code, scope) == 7
    assert scope.meta.reads == 3
    scope.parent = "New"
    late = core.bind(parse("value"), scope)
    assert scope.meta.reads == 4
    scope["New"]["value"] = 9
    assert core.execute(late, scope) == 9
    assert scope.meta.reads == 5


def test_single_name_reads_keep_capture_separate_from_relative_lookup():
    scope = core.language_scope()
    scope.update({"op": core.add, ".op": core.add})
    with patch.object(core, "convert_path", wraps=core.convert_path) as path:
        captured, relative, piped, division = [
            core.bind(parse(source), scope)
            for source in ("op 5 1", ".op 5 1", "5 |.op 1", "10 / 2")
        ]
        path.assert_not_called()
    assert captured.stacks[0][0] is core.add
    scope.update({"op": operator.sub, "/": None})
    assert core.execute(captured, scope) == 6
    assert core.execute(division, scope) == 5
    for op, expected in [(core.add, 6), (operator.sub, 4)]:
        scope["."] = {"op": op}
        assert core.execute(relative, scope) == expected
        assert core.execute(piped, scope) == expected


def test_uncaptured_slash_and_root_fields_follow_the_invocation_root():
    scope = core.Scope()
    slash = core.bind(parse("/"), scope)
    field = core.bind(parse("/hp"), scope)
    for hp in (1, 2):
        root = core.Scope({"hp": hp})
        frame = core.Scope({"hp": 99}, parent=root)
        assert core.execute(slash, frame) is root
        assert core.execute(field, frame) == hp


def test_live_names_bind_directly_and_read_the_invocation_frame():
    scope = core.language_scope()
    scope.update(param=core.add, data=1)
    with patch.object(core, "convert_path", wraps=core.convert_path) as path, \
            patch.object(core, "path_access", wraps=core.path_access) as walk:
        relay = core.Lambda(core.Sig(["param"]), parse("param"), scope)
        data = core.bind(parse("data"), scope)
        missing = core.bind(parse("missing"), scope)
        pipe = core.bind(parse("5 |op 1"), scope)
    path.assert_not_called()
    walk.assert_not_called()

    frame = core.Scope(parent=scope)
    assert relay(3, scope=frame) == 3
    assert core.execute(data, frame) == 1
    frame.update(data=4, missing=core.Get(lambda scope: scope["data"]),
                 op=core.add)
    assert core.execute(data, frame) == core.execute(missing, frame) == 4
    assert core.execute(pipe, frame) == 6
    frame.update(data=7, op=scope["-"])
    assert core.execute(missing, frame) == 7
    assert core.execute(pipe, frame) == 4


def test_nested_control_lists_are_reused_with_live_call_frames():
    scope = core.Scope(parent=library_scope())
    core.execute(parse("""
        work: fn {n, amount} [
            i: 0; total: 0
            while [i < n] [
                if [true] [total: + amount]
                i: + 1
            ]
            total
        ]
    """), scope)
    with patch.object(core, "convert", side_effect=AssertionError("rebind")):
        assert core.invoke(scope["work"], [3, 2], scope) == 6
        assert core.invoke(scope["work"], [4, 5], scope) == 20


def test_slip_control_helper_reuses_the_callers_bound_block():
    scope = core.Scope(parent=library_scope())
    core.execute(parse(SOURCE), scope.root)
    core.execute(parse("""
        sum: fn {n} [total: 0; for {i} 0 n [total: + i]; total]
    """), scope)
    with patch.object(core, "convert", side_effect=AssertionError("rebind")):
        assert core.invoke(scope["sum"], [3], scope) == 3
        assert core.invoke(scope["sum"], [5], scope) == 10


def test_slip_control_helper_binds_raw_code_once_at_entry():
    scope = core.Scope(parent=library_scope())
    core.execute(parse(SOURCE), scope.root)
    program = parse("total: 0; for {i} 0 limit [total: + i]; total")
    counts = []
    for limit in (3, 30):
        scope["limit"] = limit
        with patch.object(core, "convert", wraps=core.convert) as convert:
            result = core.execute(program, scope)
            assert result == sum(range(limit))
            counts.append(convert.call_count)
    assert counts[0] == counts[1]
    assert program[1][-1].stacks is None


@pytest.mark.parametrize("definition", [
    "inner: fn {} [op: 0]",
    "inner: fn {} [op: 0]; inner",
    "inner: make {} [op: 0]",
    "inner: {} |fn [op: 0]",
    "inner: {} define [op: 0]",
    "inner: fn (signature) [op: 0]",
    "inner: fn {} [foreach {op} #[1] [none]]",
    "inner: fn {} [fn {} [op: 0]]",
])
def test_inner_function_locals_cannot_redirect_an_outer_capture(definition):
    scope = core.Scope(parent=library_scope())
    scope.update(op=operator.add, make=core.fn, define=core.Pipe(core.fn),
                 signature=core.Sig())
    core.execute(parse("f: fn {} [" + definition + "; op 10 3]"), scope)
    method = scope["f"].methods[0]
    saved = method.stacks[-1]
    scope["op"] = operator.sub
    with patch.object(scope, "lookup", wraps=scope.lookup) as lookup:
        assert core.invoke(scope["f"], [], scope) == 13
        assert core.invoke(scope["f"], [], scope) == 13
    assert saved[0] is operator.add and method.stacks[-1] is saved
    assert all(call.args[0] != "op" for call in lookup.call_args_list)


def test_same_frame_code_still_shadows_an_outer_callable():
    scope = library_scope()
    scope["op"] = operator.add
    assert core.execute(parse("""
        f: fn {} [do [op: core-function `sub`]; op 10 3]
        f
    """), scope) == 7


def test_function_constructor_name_is_not_special_when_shadowed():
    scope = core.language_scope()
    scope["op"] = lambda: 99

    def execute_here(sig, body, *, scope):
        return core.execute(body, scope)

    method = core.Lambda(core.Sig(["fn"]), parse("fn {} [op: 0]; op"), scope)
    assert method(execute_here, scope=scope) == 0


def test_nested_blocks_and_inner_functions_have_definition_boundaries():
    scope = core.language_scope()
    result = core.execute(parse("""
        f: fn {x} [if [true] [x + 1]]
        make: fn {n} [fn {x} [x + n]]
        /+: |core-sub
        g: fn {x} [if [true] [x + 1]]
        inner: make 3
        #[f 10, g 10, inner 10]
    """), scope)
    assert result == [11, 9, 7]


def test_constructors_queries_and_interpolation_reuse_bound_lists():
    scope = core.Scope(parent=library_scope())
    core.execute(parse("""
        report: fn {players, limit} [
            #[players[.hp < limit].hp, "{{limit + 1}}", #{count: len players}]
        ]
    """), scope)
    players = [{"hp": 5}, {"hp": 15}]
    with patch.object(core, "convert", side_effect=AssertionError("rebind")):
        result = core.invoke(scope["report"], [players, 10], scope)
        assert result == [[5], "11", {"count": 2}]
        players[0] = {"hp": 25}
        result = core.invoke(scope["report"], [players, 20], scope)
        assert result == [[15], "21", {"count": 2}]


def test_source_stays_symbolic_and_new_function_observes_source_edits():
    scope = core.language_scope()
    source = parse("if [true] [x + 1]")
    original = copy.deepcopy(source)
    first = core.Lambda(core.Sig(["x"]), source, scope)
    assert source == original
    assert isinstance(source[0][2][0][1], core.Path)
    source[0][2][0][-1] = 2
    second = core.Lambda(core.Sig(["x"]), source, scope)
    assert first(10, scope=scope) == 11
    assert second(10, scope=scope) == 12


def test_nested_literal_keeps_definition_syntax_until_first_exposure():
    scope = core.language_scope()
    source = parse("[10 + 3]")
    make = core.Lambda(core.Sig(), source, scope)
    first = make(scope=scope)
    source[0][0][0][-1] = 4
    for value in (first, make(scope=scope)):
        assert value[0][-1] == 3
        assert core.execute(value, scope) == 13
    revised = core.Lambda(core.Sig(), source, scope)(scope=scope)
    assert revised[0][-1] == 4
    assert core.execute(revised, scope) == 14


def test_group_result_owns_its_source_and_observes_repeated_row_edits():
    scope = core.language_scope()
    source = parse("([10 + 3])")
    result = core.execute(source, scope)
    source[0][0][0][0][0][-1] = 4
    row = result[0]
    assert row[-1] == 3
    assert core.execute(result, scope) == 13
    for n in (5, 6):
        row[-1] = n
        assert core.execute(result, scope) == 10 + n
    assert core.execute(core.execute(source, scope), scope) == 14


def test_path_expression_keeps_private_nested_literal_source():
    scope = core.language_scope()
    saved = []
    scope["save"] = lambda block: saved.append(block) or True
    scope["items"] = [42]
    source = parse("items[save [10 + 3]]")
    assert core.execute(source, scope) == [42]
    source[0][0].keys[1].code[0][1][0][-1] = 4
    assert saved[0][0][-1] == 3
    assert core.execute(saved[0], scope) == 13


def test_run_with_result_keeps_its_own_symbolic_paths():
    scope = core.language_scope()
    source = parse("[op 10 3]")
    keys = source[0][0][0][0].keys
    target = {"op": operator.add, "other": operator.sub}
    result = core.run_with(source, target, scope=scope)
    keys[0] = "other"
    assert result[0][0].keys == ["op"]
    assert core.execute(result, scope) == 13
    revised = core.run_with(source, target, scope=scope)
    assert core.execute(revised, scope) == 7


def test_code_arguments_keep_their_identity_and_remain_unbound_data():
    scope = core.language_scope()
    source = parse("x + 1")
    identity = core.Lambda(
        core.Sig(["value"]), core.Code([[core.Path(["value"])]]), scope,
    )
    assert identity(source, scope=scope) is source
    assert source.stacks is None


def test_shared_symbolic_source_has_runtime_local_bindings():
    source = parse("if [true] [x + 1]")
    first_scope, second_scope = core.language_scope(), core.language_scope()
    second_scope["+"] = core.Pipe(operator.sub)
    first = core.Lambda(core.Sig(["x"]), source, first_scope)
    second = core.Lambda(core.Sig(["x"]), source, second_scope)
    assert first(10, scope=first_scope) == 11
    assert second(10, scope=second_scope) == 9
    assert source.stacks is None
    assert source[0][2].stacks is None


def test_raw_native_loop_binds_once_per_execution_boundary():
    scope = core.language_scope()
    scope["i"], scope["limit"] = 0, 3
    condition, body = parse("i < limit"), parse("i: + 1")
    with patch.object(core, "convert", wraps=core.convert) as convert:
        assert core.while_loop(condition, body, scope=scope) == 3
        assert convert.call_count == 2
    scope["i"], scope["limit"] = 0, 30
    body[0][-1] = 2
    with patch.object(core, "convert", wraps=core.convert) as convert:
        assert core.while_loop(condition, body, scope=scope) == 30
        assert convert.call_count == 2
    assert condition.stacks is None and body.stacks is None


def test_explicit_code_execution_binds_in_the_receiving_scope():
    scope = core.Scope(parent=library_scope())
    result = core.execute(parse("""
        operation: core-function `core-add`
        target: scope #{operation: core-function `core-sub`}
        run-with [operation 10 3] target
    """), scope)
    assert result == 7


def test_one_native_call_boundary_per_operation():
    scope = core.language_scope()
    saved = core.convert([
        core.Path(["core-add"]), 1, 2, core.Path(["core-mul"], "pipe"), 3,
    ], scope)
    assert saved[0] is core.add
    with patch.object(
        core, "bind_context", side_effect=AssertionError("sig"),
    ):
        assert core.evaluate(list(reversed(saved)), scope) == 9


def test_prepared_calls_need_no_context_discovery_or_signature_table():
    scope = core.language_scope()
    scope["owner"] = lambda value, *, scope: (value, scope)
    scope["take"] = lambda *, stack: stack.pop()
    sources = [
        "add 5 1", "5 + 1", "5 |add 1", "i: i + 1", "owner (add 5 1)",
        "6 |owner", "take 6", "if true [add 5 1] [missing]",
    ]
    programs = [core.bind(parse(text), scope, {"i"}) for text in sources]
    assert programs[0].stacks[0] == [core.add, 5, 1]
    assert programs[1].stacks[0][1].target is core.add
    assert programs[4].stacks[0][:2] == [core.scope_arguments, scope["owner"]]
    assert programs[4].stacks[0][1] is scope["owner"]
    with patch.object(scope, "signatures", None), \
            patch.object(core, "call_context", side_effect=AssertionError), \
            patch.object(core, "bind_context", side_effect=AssertionError):
        for _ in range(2):
            frame = core.Scope({"i": 5}, parent=scope)
            results = [core.execute(code, frame) for code in programs]
            assert results == [6, 6, 6, 6, (6, frame), (6, frame), 6, 6]
            assert results[4][1] is results[5][1] is frame
            assert frame["i"] == 6


def test_ordinary_calls_only_look_ahead_for_operand_boundaries():
    class Working(list):
        def __getitem__(self, key):
            value = super().__getitem__(key)
            peeks.append(value)
            return value

    class Alias(core.Pipe):
        def __getattribute__(self, name):
            if running and name not in ("prepared", "__class__"):
                raise AssertionError(f"ordinary pipe probed {name}")
            return super().__getattribute__(name)

    scope = core.language_scope()
    running = False
    scope["+"] = Alias(core.add)
    prefix, infix = core.bind(parse("add 5 1; 5 + 1"), scope).stacks
    running = True
    with patch.object(core, "Context", None), \
            patch.object(core, "type", create=True,
                         side_effect=AssertionError):
        for terms, expected in ((prefix, [5, 1]), (infix, [1])):
            peeks = []
            stack = Working(reversed(terms))
            assert core.evaluate(stack, scope) == 6
            assert not stack
            assert peeks == expected


def test_replacing_a_pipe_target_changes_its_argument_reader():
    scope = core.language_scope()
    alias = scope["op"] = core.Pipe(core.add)
    code = core.bind(parse("5 op 1"), scope)
    assert core.execute(code, scope) == 6
    alias.target = lambda left, *, stack: left - stack.pop()
    assert core.execute(code, scope) == 4
    alias.target = lambda left, right, *, scope: scope
    assert core.execute(code, scope) is scope
    alias.target = operator.mul
    assert core.execute(code, scope) == 5
    with patch.object(core, "call_context", side_effect=AssertionError):
        assert core.execute(code, scope) == 5


def test_generic_arity_updates_when_the_same_object_gains_a_method():
    scope = core.language_scope()
    one = core.Lambda(core.Sig(["x"]), core.Code([[1]]), scope)
    two = core.Lambda(core.Sig(["x", "y"]), core.Code([[2]]), scope)
    generic = core.Generic([one])
    scope["choose"] = generic
    assert core.execute(parse("choose 10"), scope) == 1
    generic.methods.append(two)
    assert core.execute(parse("choose 10 20"), scope) == 2


def test_fresh_code_literals_reuse_preparation_and_retain_inserted_data():
    scope = core.language_scope()
    original = core.Scope({'value': 7})
    data = [original, operator.add]
    literal = core.Code([[original, operator.add, data]])
    make = core.Lambda(core.Sig(), core.Code([[literal]]), scope)
    with patch.object(core, 'convert', side_effect=AssertionError('rebind')):
        first = make(scope=scope)
        second = make(scope=scope)
    assert first.stacks is not None and first.stacks is second.stacks
    assert first is not second and first[0] is not second[0]
    assert first[0][0] is second[0][0] is original
    assert first[0][1] is second[0][1] is operator.add
    assert first[0][2] is second[0][2] is data


def test_unexposed_blocks_share_preparation_across_native_and_authored_calls():
    scope = core.Scope(parent=library_scope())
    core.execute(parse(SOURCE), scope.root)
    core.execute(parse("""
        relay: fn {code} [return code]
        make: fn {} [relay [4 + 5]]
        sandbox: fn {} [run [4 + 5]]
        targeted: fn {obj} [run-with [x + 5] obj]
        closure: fn {n} [fn {x} [n + x]]
        work: fn {items} [
            n: 0
            foreach {x} items [n: + x]
            while [n < 5] [n: + 1]
            when [n = 5] [n: + 1]
            for {i} 0 3 [n: + i]
            outcome: do [n]
            outcome.value
        ]
    """), scope)
    with patch.object(core, 'code_value', side_effect=AssertionError('copy')):
        first = core.invoke(scope['make'], [], scope)
        second = core.invoke(scope['make'], [], scope)
        assert first is not second and first.stacks is second.stacks
        assert core.execute(first, scope) == core.execute(second, scope) == 9
        assert core.invoke(scope['sandbox'], [], scope) == 9
        assert core.invoke(scope['targeted'], [{'x': 4}], scope) == 9
        add = core.invoke(scope['closure'], [4], scope)
        assert core.invoke(add, [5], scope) == 9
        assert core.invoke(scope['work'], [[1, 2]], scope) == 9


@pytest.mark.parametrize("action", ["restore", "inspect", "failed bind"])
def test_temporary_edits_preserve_the_last_successful_preparation(action):
    scope = core.language_scope()
    scope["op"] = operator.add
    code = core.bind(parse("op 10 3"), scope)
    saved = code.stacks[0]
    row = code[0]
    scope["op"] = operator.sub
    row[-1] = 4
    if action == "inspect":
        assert code.stacks is None
    elif action == "failed bind":
        original = row[0]
        row[0] = parse("|+")[0][0]
        with pytest.raises(TypeError, match="already piped"):
            core.execute(code, scope)
        row[0] = original
    row[-1] = 3
    with patch.object(core, "convert", side_effect=AssertionError):
        assert core.execute(code, scope) == 13
        assert code.stacks[0] is saved
        assert saved[0] is operator.add


def test_saved_python_row_preserves_captures_until_edit_and_stays_live():
    scope = core.language_scope()
    scope['op'] = operator.add
    core.execute(parse('make: fn {} [[op 10 3]]'), scope)
    first = core.invoke(scope['make'], [], scope)
    second = core.invoke(scope['make'], [], scope)
    scope['op'] = operator.sub
    row = first[0]
    assert core.execute(first, scope) == 13
    row[-1] = 4
    assert core.execute(first, scope) == 6
    row[-1] = 5
    assert core.execute(first, scope) == 5
    assert core.execute(second, scope) == 13
    assert core.execute(core.invoke(scope['make'], [], scope), scope) == 13


def test_executing_a_literal_does_not_expose_shared_paths_or_signatures():
    scope = core.language_scope()
    core.execute(parse("make: fn {} [[#[`a.b`, {x}]]]"), scope)
    first = core.invoke(scope["make"], [], scope)
    other = core.invoke(scope["make"], [], scope)
    path, sig = core.execute(first, scope)
    path.path.keys[1] = "changed"
    sig.parameters[0].name = "y"
    for block in (first, other, core.invoke(scope["make"], [], scope)):
        path, sig = core.execute(block, scope)
        assert path.path.keys == ["a", "b"]
        assert sig.parameters[0].name == "x"
        assert block[0][0].code[0][0].path.keys == ["a", "b"]
        assert block[0][0].code[1][0].parameters[0].name == "x"


def test_edited_nested_literal_keeps_live_parameter_across_executions():
    scope = core.language_scope()
    scope["op"] = operator.add
    core.execute(parse("make: fn {op} [[op 10 3]]"), scope)
    block = core.invoke(scope["make"], [operator.add], scope)
    row = block[0]
    row[-1] = 4
    assert core.execute(block, scope) == 14
    scope["op"] = operator.sub
    with patch.object(core, "convert", side_effect=AssertionError("rebind")):
        assert core.execute(block, scope) == 6
    row[-1] = 5
    assert core.execute(block, scope) == 5
    scope["op"] = operator.add
    assert core.execute(block, scope) == 15


def test_saved_slip_row_changes_only_its_owner_after_execution():
    scope = core.language_scope()
    assert core.execute(parse("""
        make: fn {} [[10 + 3]]
        first: make
        other: make
        alias: first
        row: alias[0]
        before: core-execute first (current-scope)
        row[2]: 4
        after: core-execute first (current-scope)
        row[2]: 5
        #[before, after, core-execute alias (current-scope),
          core-execute other (current-scope),
          core-execute (make) (current-scope)]
    """), scope) == [13, 14, 15, 13, 13]


def test_nested_expression_edits_and_outer_list_mutation_are_isolated():
    scope = core.language_scope()
    core.execute(parse('make: fn {} [[if [true] [10 + 3]]]'), scope)
    first = core.invoke(scope['make'], [], scope)
    other = core.invoke(scope['make'], [], scope)
    row = first[0][-1][0]
    assert core.execute(first, scope) == 13
    row[-1] = 8
    assert core.execute(first, scope) == 18
    other.append([99])
    assert core.execute(other, scope) == 99
    del other[-1]
    assert core.execute(other, scope) == 13
    assert core.execute(first, scope) == 18


def test_literal_if_executes_without_materializing_editable_code():
    scope = core.Scope(parent=library_scope())
    core.execute(parse("""
        choose: fn {flag} [
            if [emit 'test' flag; flag] [emit 'yes' 1; 1] [emit 'no' 2; 2]
        ]
        dynamic: fn {condition, branch} [if condition branch missing]
    """), scope)
    with patch.object(core, 'code_value', wraps=core.code_value) as copies:
        assert core.invoke(scope['choose'], [True], scope) == 1
        assert core.invoke(scope['choose'], [False], scope) == 2
        copies.assert_not_called()
    assert [effect['topics'] for effect in scope.effects] == [
        ['test'], ['yes'], ['test'], ['no'],
    ]
    assert core.execute(parse('dynamic [true] [7]'), scope) == 7


def test_slip_conditionals_reuse_captured_blocks_with_caller_effects():
    scope = core.Scope(parent=library_scope())
    core.execute(parse(SOURCE), scope.root)
    core.execute(parse('''
        operation: core-function `core-add`
        probe: fn {x} [
            result: 0
            when [true] [result: operation x 3; emit 'when' result]
            cond #[#[[true], [result: operation result 1; emit 'cond' result]]]
            result
        ]
        operation: core-function `core-sub`
    '''), scope)
    with patch.object(core, 'convert', side_effect=AssertionError('rebind')):
        assert core.invoke(scope['probe'], [10], scope) == 14
        assert core.invoke(scope['probe'], [20], scope) == 24
    assert scope.effects == [
        {'topics': ['when'], 'message': 13},
        {'topics': ['cond'], 'message': 14},
        {'topics': ['when'], 'message': 23},
        {'topics': ['cond'], 'message': 24},
    ]


def test_run_inherits_missing_context_from_root_but_run_with_does_not():
    root = core.Scope()
    root.meta.update(source_dir="root", imports=("module",))
    scope = core.Scope(parent=root)
    scope.meta["source_dir"] = None
    del scope.meta["imports"]
    code = core.Code([[lambda *, scope: scope]])
    sandbox = core.run(code, scope=scope)
    overlay = core.run_with(code, {}, scope=scope)
    assert sandbox.parent is root and overlay.parent is scope
    assert sandbox.meta["source_dir"] is overlay.meta["source_dir"] is None
    assert sandbox.meta["imports"] is root.meta["imports"]
    assert "imports" not in overlay.meta
    scope.meta.update(source_dir="child", imports=())
    for frame in (core.run(code, scope=scope),
                  core.run_with(code, {}, scope=scope)):
        assert frame.meta["source_dir"] == "child"
        assert frame.meta["imports"] == ()


def test_run_with_reads_host_context_after_lexical_lookup():
    class Metadata(dict):
        def __contains__(self, key):
            return key != "imports" and super().__contains__(key)

        def __getitem__(self, key):
            assert key != "imports"
            return super().__getitem__(key)

        def get(self, key, default=None):
            if key == "lexical":
                self["source_dir"] = "changed"
                scope.effects = replacement
            return super().get(key, default)

    scope = core.Scope()
    scope.meta = Metadata(scope.meta, source_dir="initial", imports=("x",))
    initial, replacement = scope.effects, []
    child = core.Scope(parent=scope)
    code = core.Code([[lambda *, scope: scope]])
    sandbox = core.run(code, scope=scope)
    overlay = core.run_with(code, {}, scope=scope)
    assert overlay.effects is initial and scope.effects is replacement
    assert child.meta["source_dir"] == sandbox.meta["source_dir"] == "initial"
    assert overlay.meta["source_dir"] == "changed"
    assert all("imports" not in f.meta for f in (child, sandbox, overlay))


def test_call_frame_takes_imports_from_caller_not_definition():
    definition, caller = core.Scope(), core.Scope()
    definition.meta.update(source_dir="module", imports=("original",))
    caller.meta.update(source_dir="script", imports=("current",))
    sig = core.Sig()
    frame = sig.bind([], definition, caller)
    assert frame.meta["source_dir"] == "module"
    assert frame.meta["imports"] is caller.meta["imports"]
    del caller.meta["imports"]
    assert sig.bind([], definition, caller).meta["imports"] == ()
    assert sig.bind([], definition, None).meta["imports"] == ("original",)


def test_nested_run_with_retains_the_original_lexical_scope():
    scope = core.Scope(parent=library_scope())
    result = core.execute(parse('''
        here: current-scope
        first: scope #{}
        second: scope #{}
        observed: run-with [
            a: 1
            run-with [b: 2; emit 'nested' b; current-scope] second
        ] first
        observed.c: 3
        #[observed = here, first.a, second.b, c]
    '''), scope)
    assert result == [True, 1, 2, 3]
    assert 'b' not in scope['first'] and 'a' not in scope['second']
    assert scope.effects == [{'topics': ['nested'], 'message': 2}]


def test_derived_binder_preserves_captures_and_observes_local_names():
    scope = core.Scope(parent=library_scope())
    core.execute(parse('''
        target: core-function `core-add`
        each: cell {} [emit 'read' 'each'; core-function `foreach`]
        probe: fn {} [
            before: target 10 3
            each {target} #[core-function `core-sub`] [none]
            #[before, target 10 3]
        ]
        target: core-function `core-mul`
    '''), scope)
    assert scope.effects == []
    with patch.object(core, 'convert', side_effect=AssertionError('rebind')):
        assert core.invoke(scope['probe'], [], scope) == [13, 7]
        assert core.invoke(scope['probe'], [], scope) == [13, 7]
    assert scope.effects == [
        {'topics': ['read'], 'message': 'each'},
        {'topics': ['read'], 'message': 'each'},
    ]
