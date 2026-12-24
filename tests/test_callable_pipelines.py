"""A bare callable is a pipe input; a grouped call supplies its result."""

from unittest.mock import Mock, patch

import pytest

from slip import slip_core as core
from slip.slip_library import library_scope
from slip.slip_syntax import parse


@pytest.mark.parametrize('form', ['direct', 'alias', 'shadowable', 'infix'])
def test_complete_binding_uses_the_pipe_target_once(form):
    class CountedPipe(core.Pipe):
        reads = 0

        def __getattribute__(self, name):
            if name == 'target':
                self.reads += 1
            return super().__getattribute__(name)

    scope = core.language_scope()
    scope['x'] = 5
    alias = scope['op'] = CountedPipe(scope['core-add'])
    head = core.Path(['x']) if form == 'infix' else 5
    term = alias if form == 'direct' else core.Path(['op'])
    source = core.Code([[head, term, 1]])
    with patch.object(scope, 'lookup', wraps=scope.lookup) as lookup, \
            patch.object(core, 'isinstance', create=True,
                         wraps=isinstance) as test:
        code = core.bind(source, scope, {'x'}, dynamic=form == 'shadowable')
    assert alias.reads == 1
    expected = 0 if form == 'direct' else 1
    assert sum(c.args[0] == 'op' for c in lookup.call_args_list) == expected
    # A direct Pipe was already matched by the pattern.
    probes = sum(value is alias and kind is core.Pipe
                 for (value, kind), _ in test.call_args_list)
    assert probes == expected
    if form != 'shadowable':
        assert code.stacks[0][1] is alias
    assert core.execute(code, scope) == 6
    scope['op'] = scope['-']
    expected = 4 if form == 'shadowable' else 6
    assert core.execute(code, scope) == expected


@pytest.mark.parametrize('child', [
    'rows[.hp = (foreach {op} #[1] [none])]',
    '#{value: foreach {op} #[1] [none]}',
])
def test_child_binder_keeps_outer_capture_direct(child):
    scope = core.Scope(parent=library_scope())
    scope.update(op=core.add, rows=[])
    code = core.bind(parse(child + '; op 10 3'), scope)
    saved = code.stacks[-1]
    scope['op'] = lambda a, b: a - b
    with patch.object(scope, 'lookup', wraps=scope.lookup) as lookup, \
            patch.object(core, 'convert', side_effect=AssertionError):
        assert core.execute(code, scope) == core.execute(code, scope) == 13
    assert all(call.args[0] != 'op' for call in lookup.call_args_list)
    assert code.stacks[-1] is saved and saved[0] is core.add


@pytest.mark.parametrize('in_place', [False, True])
def test_predicate_sees_later_binder_in_its_enclosing_call(in_place):
    scope = core.Scope(parent=library_scope())
    scope.update(op=core.add, rows=[{'hp': 7}, {'hp': 13}], ops=[lambda a, b: a - b])
    code = core.bind(parse('''
        before: [rows[.hp = (op 10 3)]]
        foreach {op} ops [none]
        do before
    '''), scope)
    receiver = scope if in_place else core.Scope(parent=scope)
    assert core.execute(code, receiver)['value'] == [{'hp': 7}]


def test_nested_shadow_checks_stop_before_the_outer_definition():
    scope = core.Scope(parent=library_scope())
    scope.update(op=core.add, rows=[{'hp': 7}, {'hp': 13}])
    code = core.bind(parse('''
        foreach {op} #[] [none]
        #{matches: rows[.hp = (op 10 3)]}
    '''), scope)
    scope['op'] = lambda a, b: a - b
    assert core.execute(code, core.Scope(parent=scope)) == {'matches': [{'hp': 13}]}


def test_later_binder_can_shadow_an_alias_in_an_earlier_block():
    scope = core.Scope(parent=library_scope())
    scope.update(x=5, op=core.Pipe(core.add), ops=[scope['-']])
    source = parse('before: [x op 1]; foreach {op} ops [none]; do before')
    with patch.object(scope, 'lookup', wraps=scope.lookup) as lookup:
        code = core.bind(source, scope, {'x'})
    assert sum(c.args[0] == 'op' for c in lookup.call_args_list) == 1
    assert core.execute(code, scope)['value'] == 4


def test_isolated_blocks_discover_locals_once_and_see_later_binders():
    scope = core.Scope(parent=library_scope())
    scope.update(op=core.Pipe(core.add), ops=[scope['-']])
    source = parse('''
        before: [#[5 op 1, "difference: {{8 op 3}}"]]
        foreach {op} ops [none]
        do before
    ''')
    with patch.object(core, 'local_names', wraps=core.local_names) as scans:
        code = core.bind(source, scope)
    blocks = [call.args[0] for call in scans.call_args_list]
    assert len(blocks) == len({id(block) for block in blocks})
    assert core.execute(code, scope)['value'] == [4, 'difference: 5']


@pytest.mark.parametrize('operation', ['op', '|op'])
def test_later_binder_can_replace_a_target_without_a_signature(operation):
    class Unused:
        @property
        def __signature__(self):
            raise AssertionError('unused target inspected')

        def __call__(self, *args):
            raise AssertionError('unused target called')

    scope = core.Scope(parent=library_scope())
    target = Unused()
    scope['op'] = core.Pipe(target) if operation == 'op' else target
    scope['ops'] = [scope['-']]
    code = core.bind(parse(
        f'before: [5 {operation} 1]; foreach {{op}} ops [none]; do before',
    ), scope)
    assert core.execute(code, scope)['value'] == 4


def test_bare_input_does_not_disable_a_shared_host_getter():
    scope = core.language_scope()
    scope['keep'] = lambda value: value
    read = core.Get(lambda frame: abs, selects_function=True)
    source = core.Code([[read, core.Path(['keep'], 'pipe')], [read, -3]])
    left, prefix = core.bind(source, scope).stacks
    assert core.evaluate(left[::-1], scope) is abs
    assert core.evaluate(prefix[::-1], scope) == 3
    assert read.selects_function


def test_shared_alias_prepares_only_when_its_target_changes():
    scope = core.language_scope()
    alias = scope['op'] = core.Pipe(core.add)
    prepare = Mock(wraps=core.call_context)
    with patch.object(core, 'call_context', prepare):
        first = core.bind(parse('5 op 1 op 2'), scope)
        second = core.bind(parse('10 op 3'), scope)
        assert core.execute(first, scope) == 8
        assert core.execute(second, scope) == 13
        prepare.assert_called_once_with(core.add, scope)

        def subtract(a, b, *, scope):
            return a - b

        alias.target = subtract
        assert core.execute(second, scope) == 7
        assert core.execute(first, scope) == 2
        assert [call.args[0] for call in prepare.call_args_list] == [
            core.add, subtract,
        ]


def test_prepared_prefix_and_pipe_pass_the_same_arguments_once():
    scope = core.language_scope()
    calls = []

    def combine(left, right):
        calls.append((left, right))
        return left + right

    scope['combine'] = combine
    scope['op'] = core.Pipe(combine)
    code = core.bind(parse('combine 5 1; 5 op 1; 5 |combine 1'), scope, set())
    scope['combine'] = scope['op'] = None
    assert core.execute(code, scope) == 6
    assert calls == [(5, 1)] * 3


def test_only_a_bound_pipe_can_start_an_infix_call():
    scope = core.language_scope()
    add = scope['core-add']
    current = Mock(side_effect=[add, scope['-']])
    for term in (add, core.Get(current)):
        with pytest.raises(TypeError, match='Expected a pipe'):
            core.evaluate([1, term, 5], scope)
    current.assert_not_called()
    getter = core.Pipe(reader=current)
    for expected in (6, 4):
        stack = [1, getter, 5]
        assert core.evaluate(stack, scope) == expected
        assert not stack
    assert current.call_count == 2


def test_live_optional_operand_never_regroups_a_call():
    scope = core.language_scope()

    def start(value, extra=0):
        return value, extra

    current = Mock(side_effect=[3, scope['-']])
    getter = core.Get(current)
    assert core.evaluate([getter, 5, start], scope) == (5, 3)
    assert core.evaluate([getter, 5, start], scope) == (5, scope['-'])
    assert current.call_count == 2


@pytest.mark.parametrize('source', [
    '5 |host.op 1', '5 |op 1', '5 |mem://op 1', 'mem://op',
])
def test_binding_builds_live_readers_without_probing_them(source):
    scope = core.language_scope()
    reads = []

    def fetch(locator, options):
        reads.append(locator)
        return core.add

    scope.update(host={'op': core.add}, op=core.add, get=fetch)
    code = parse(source)
    with patch.object(core, 'isinstance', create=True,
                      wraps=isinstance) as test, \
            patch.object(core, 'callable', create=True,
                         wraps=callable) as calls:
        bound = core.bind(code, scope, shadowed={'op'})
    assert not any(isinstance(x, core.Get) and kind is core.Get
                   for (x, kind), _ in test.call_args_list)
    assert not any(isinstance(x, core.Get) for (x,), _ in calls.call_args_list)
    assert not reads
    result = core.execute(bound, scope)
    if source == 'mem://op':
        assert result is core.add
    else:
        assert result == 6
    assert reads == (['mem://op'] if 'mem://' in source else [])


@pytest.mark.parametrize('target', ['keep', 'box.keep', 'mem://keep'])
def test_binding_decides_explicit_pipe_mode_once_per_input(target):
    comparisons = []

    class Mode(str):
        def __eq__(self, other):
            comparisons.append(other)
            return super().__eq__(other)

    def keep(value):
        return value

    scope = core.language_scope()
    scope.update(keep=keep, f=core.add, box={'f': core.add, 'keep': keep},
                 get=lambda locator, options: keep)
    inputs = [
        core.add, core.Path(['f']), core.Path(['box', 'f']),
        core.Get(lambda scope: core.add, selects_function=True),
    ]
    pipe = parse(f'5 |{target}')[0][1]
    pipe.mode = Mode('pipe')
    for value in inputs:
        comparisons.clear()
        bound = core.bind(core.Code([[value, pipe]]), scope)
        assert comparisons.count('pipe') == 1
        assert core.execute(bound, scope) is core.add


def test_live_pipe_classifies_only_the_getter_and_the_host_result():
    scope = core.language_scope()
    current = Mock(side_effect=[scope['core-add'], scope['-']])
    scope['host'] = {'op': core.Get(current)}
    code = core.bind(parse('5 |host.op 1'), scope, {'host'})
    getter = code.stacks[0][1]
    for value, expected in [(scope['core-add'], 6), (scope['-'], 4)]:
        with patch.object(core, 'isinstance', create=True,
                          wraps=isinstance) as check:
            assert core.execute(code, scope) == expected
        probes = [x for (x, kind), _ in check.call_args_list
                  if kind is core.Pipe and (x is getter or x is value)]
        assert probes == [getter, value]
    assert current.call_count == 2


@pytest.mark.parametrize('shadowable', [False, True])
def test_alias_needs_input_and_keeps_its_live_target(shadowable):
    scope = core.language_scope()
    alias = scope['op'] = core.Pipe(core.add)
    names = {'op'} if shadowable else ()
    head = core.bind(parse('op 5 1'), scope, shadowed=names)
    code = core.bind(parse('5 op 1'), scope, shadowed=names)
    frame = core.Scope(parent=scope)
    with pytest.raises(TypeError, match='left input'):
        core.execute(head, frame)
    assert core.execute(code, frame) == 6
    alias.target = scope['-'].target
    assert core.execute(code, frame) == 4
    frame['op'] = core.add
    assert core.execute(code, frame) == (6 if shadowable else 4)


def test_shadowed_pipe_can_resolve_to_an_unwrapped_function():
    scope = core.language_scope()
    scope['op'] = scope['-']
    code = core.bind(parse('5 op 1'), scope, shadowed={'op'})
    frame = core.Scope(parent=scope)
    assert core.execute(code, frame) == 4
    frame['op'] = scope['core-add']
    assert core.execute(code, frame) == 6


def test_live_pipe_is_read_once_and_a_saved_alias_keeps_its_target():
    reads = []

    class Host:
        @property
        def operation(self):
            reads.append(self.current)
            return self.current

    scope = core.language_scope()
    host = scope['host'] = Host()
    host.current = scope['core-add']
    core.execute(parse('''
        compute: fn {} [5 |host.operation 1]
        saved: |host.operation
    '''), scope)
    assert reads == [host.current]
    host.current = scope['-']
    assert core.execute(parse('#[compute, 5 saved 1]'), scope) == [4, 6]
    assert reads == [scope['core-add'], host.current]


def test_pass_a_function_to_an_explicit_pipe_parameter():
    scope = core.language_scope()
    result = core.execute(parse("""
        apply: fn {f} [1 |f 2]
        alias: |core-add
        #[apply core-add, apply core-sub]
    """), scope)
    assert result == [3, -1]
    for source in ('apply alias', 'apply +'):
        with pytest.raises(TypeError):
            core.execute(parse(source), scope)


@pytest.mark.parametrize(('source', 'name'), [
    ('zero |keep', 'zero'), ('one |keep', 'one'), ('two |keep', 'two'),
    ('box.zero |keep', 'zero'), ('zero |box.keep', 'zero'),
    ('zero keep-pipe', 'zero'), ('zero |keep |keep', 'zero'),
    ('run [(inject zero) |keep]', 'zero'),
    ('run [(inject one) |keep]', 'one'),
    ('run [(inject two) |keep]', 'two'),
])
def test_bare_callable_pipeline_inputs_retain_identity_at_every_arity(
    source, name,
):
    calls = []

    def zero():
        calls.append(())
        return 7

    def one(value):
        calls.append((value,))
        return value

    def two(left, right):
        calls.append((left, right))
        return left + right

    def keep(value):
        return value

    scope = core.language_scope()
    scope.update({'zero': zero, 'one': one, 'two': two, 'keep': keep,
                  'box': {'zero': zero, 'keep': keep},
                  'keep-pipe': core.Pipe(keep)})
    assert core.execute(parse(source), scope) is scope[name]
    assert calls == []


@pytest.mark.parametrize('source', [
    '(zero) |keep', '(box.zero) |keep', '(zero) keep-pipe',
    'one 7 |keep', '1 + 6 |keep',
])
def test_explicit_calls_and_prefix_arguments_pipe_the_result_once(source):
    calls = []

    def zero():
        calls.append(7)
        return 7

    def one(value):
        calls.append(value)
        return value

    scope = core.language_scope()
    scope.update({'zero': zero, 'one': one, 'box': {'zero': zero},
                  'keep': lambda value: value})
    scope['keep-pipe'] = core.Pipe(scope['keep'])
    assert core.execute(parse(source), scope) == 7
    assert calls == ([] if source == '1 + 6 |keep' else [7])


def test_prepared_pipeline_inputs_capture_functions_and_keep_parameters_live(
    monkeypatch,
):
    calls = []

    def original():
        raise AssertionError('callable pipe input was invoked')

    def replacement(value):
        raise AssertionError('callable pipe input was invoked')

    def keep(value):
        calls.append(value)
        return value

    scope = core.language_scope()
    scope.update({'source': original, 'keep': keep})
    core.execute(parse('''
        captured: fn {} [source |keep]
        relay: fn {function} [function |keep]
    '''), scope)
    scope['source'] = replacement
    saved = scope['relay'].methods[0].stacks

    def forbidden(*args, **kwargs):
        raise AssertionError('warm pipeline rebound source')

    monkeypatch.setattr(core, 'convert', forbidden)
    assert core.invoke(scope['captured'], [], scope) is original
    for function in (original, replacement):
        assert core.invoke(scope['relay'], [function], scope) is function
    assert scope['relay'].methods[0].stacks is saved
    assert calls == [original, original, replacement]


def test_preparing_member_pipeline_inputs_does_not_read_the_host():
    reads = []

    def original():
        raise AssertionError('callable pipe input was invoked')

    def replacement(value):
        raise AssertionError('callable pipe input was invoked')

    class Host:
        def __getitem__(self, name):
            reads.append(name)
            return self.function

    host = Host()
    host.function = original
    scope = core.language_scope()
    scope.update({'box': host, 'keep': lambda value: value})
    core.execute(parse('relay: fn {} [box.function |keep]'), scope)
    assert reads == []
    for function in (original, replacement):
        host.function = function
        assert core.invoke(scope['relay'], [], scope) is function
    assert reads == ['function', 'function']
