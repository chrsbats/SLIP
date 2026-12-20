"""Syntax supplies arguments. Functions and dispatch accept or reject them."""

import operator

import pytest

from slip import slip_core as core
from slip.slip_library import SOURCE, library_scope
from slip.slip_syntax import parse


@pytest.mark.parametrize('source', ['identity (|target)', '* 2 3', 'i: + 1'])
def test_pipe_requires_a_left_input(source):
    scope = core.language_scope()
    scope.update(identity=lambda x: x, target=operator.add)
    with pytest.raises(TypeError, match='left input'):
        core.execute(parse(source), scope)


def test_call_boundaries_are_independent_of_arity():
    scope = core.language_scope()
    scope['all'] = lambda *args: args
    supplied = core.execute(parse('all 1 2 mul 3'), scope)
    assert supplied == (1, 2, operator.mul, 3)
    with pytest.raises(TypeError, match='4 were given'):
        core.execute(parse('add 1 2 mul 3'), scope)
    core.execute(parse('op: |mul'), scope)
    for source in ('add 1 2 |mul 3', '(add 1 2) * 3', '1 + 2 * 3',
                   'add 1 2 op 3'):
        assert core.execute(parse(source), scope) == 9
    assert core.execute(parse('i: 5; i: + 1'), scope) == 6


def test_count_error_follows_all_operand_effects_and_keeps_location():
    calls = []
    scope = core.language_scope()
    scope['mark'] = lambda n: calls.append(n) or n
    with pytest.raises(TypeError) as error:
        core.execute(parse('add (mark 1) (mark 2) (mark 3)'), scope)
    assert calls == [1, 2, 3]
    assert error.value.error_token['line'] == 1


def test_live_parameter_does_not_regroup_the_call():
    scope = core.language_scope()
    scope['op'] = scope['*']
    core.execute(parse('bad: fn {op} [1 op 2]; f: fn {op} [1 |op 2]'), scope)
    assert core.execute(parse('f mul'), scope) == 2
    with pytest.raises(TypeError, match='Expected a pipe'):
        core.invoke(scope['bad'], [scope['*']], scope)


@pytest.mark.parametrize('source', [
    'true and +', 'false and +', 'false or *', 'true or *', 'if true |add',
])
def test_lazy_forms_do_not_consume_a_pipe_as_an_operand(source):
    with pytest.raises(TypeError):
        core.execute(parse(source), core.language_scope())


def test_function_data_needs_no_signature_inspection():
    class Data:
        @property
        def __signature__(self):
            raise AssertionError('inspected a function passed as data')

        def __call__(self):
            raise AssertionError('invoked a function passed as data')

    scope = core.language_scope()
    scope.update(data=Data(), keep=lambda value: value)
    core.execute(parse('via: |keep'), scope)
    for source in ('keep data', 'data |keep', 'data via'):
        assert core.execute(parse(source), scope) is scope['data']


@pytest.mark.parametrize(('source', 'expected'), [
    ('f: fn {a, b, c, d} [#[a, b, c, d]]; f 1 2 3 4', [1, 2, 3, 4]),
    ('f: fn {a, b, c, d} [#[a, b, c, d]]; 1 |f 2 3 4', [1, 2, 3, 4]),
    ('f: fn {a, b, c, d} [#[a, b, c, d]]; g: fn {x} [x + 1]; '
     'f 1 2 (g 2) 4', [1, 2, 3, 4]),
    ('f: fn {a, b, c, d} [#[a, b, c, d]]; g: fn {x} [x + 1]; '
     '1 |f 2 (g 2) 4', [1, 2, 3, 4]),
    ('collect: fn {values...} [values]; collect 1 2 3', [1, 2, 3]),
    ('collect: fn {values...} [values]; 1 |collect 2 3', [1, 2, 3]),
    ('collect: fn {values...} [values]; collect 1 2 3 |reverse', [3, 2, 1]),
    ('collect: fn {values...} [values]; #[collect 1 2, collect 3 4]',
     [[1, 2], [3, 4]]),
    ('collect: fn {values...} [values]; '
     'first: collect 1 2; second: collect 3 4; #[first, second]',
     [[1, 2], [3, 4]]),
    ('collect: fn {values...} [values]\n'
     'first: collect 1 2\nsecond: collect 3 4\n#[first, second]',
     [[1, 2], [3, 4]]),
    ('collect: fn {values...} [values]; '
     'join #[(collect 1 2), (collect 3 4)] ":"', '[1, 2]:[3, 4]'),
    ('choose: fn {a, b} [a + b]; '
     'choose: fn {a, b, c, d} [a + b + c + d]; '
     '#[choose 1 2, choose 1 2 3 4, 1 |choose 2, 1 |choose 2 3 4]',
     [3, 10, 3, 10]),
    ('f: fn {a, b, c, d} [a + b + c + d]; '
     'example f {a: 1, b: 2, c: 3, d: 4 -> 10} |test', 1),
])
def test_group_and_pipe_boundaries(source, expected):
    scope = core.Scope(parent=library_scope())
    core.execute(parse(SOURCE), scope.root)
    assert core.execute(parse(source), scope) == expected


@pytest.mark.parametrize(('source', 'expected'), [
    ('optional 1', [1, 10, 20]),
    ('optional 1 2', [1, 2, 20]),
    ('optional 1 2 3', [1, 2, 3]),
    ('1 |optional 2 3', [1, 2, 3]),
    ('optional 1 |reverse', [20, 10, 1]),
    ('#[optional 1, optional 2 3]', [[1, 10, 20], [2, 3, 20]]),
])
def test_optional_arguments_use_declared_defaults(source, expected):
    def optional(first, second=10, third=20):
        return [first, second, third]

    scope = library_scope()
    scope['optional'] = optional
    assert core.execute(parse(source), scope) == expected


@pytest.mark.parametrize('variadic', [False, True])
@pytest.mark.parametrize('live', [False, True])
def test_pipe_target_is_read_after_the_call(variadic, live):
    scope = core.language_scope()
    boundary = core.Pipe(operator.add)
    events = []

    def lookup(scope):
        events.append('read')
        return boundary

    def switch(value):
        events.append('call')
        boundary.target = operator.sub
        return value

    def optional(value, extra=0):
        return switch(value + extra)

    def collect(*values):
        return switch(sum(values))

    operation = collect if variadic else optional
    term = core.Pipe(reader=lookup) if live else boundary
    stack = [1, term, 5, operation]
    assert core.evaluate(stack, scope) == 4
    assert events == (['call', 'read'] if live else ['call'])
    assert not stack


def test_dispatch_uses_the_next_term_after_the_native_call():
    scope = core.language_scope()
    working = None

    def start(*, stack):
        nonlocal working
        working = stack
        return stack.pop()

    def optional(value, extra=0):
        working[-1] = core.Pipe(reader=lambda scope: operator.sub)
        return value + extra

    terms = [start, 5, core.Pipe(optional), core.Pipe(operator.add), 1]
    assert core.execute(core.Code([terms]), scope) == 4
    assert working == []


def test_grouped_arguments_read_once_in_order_and_keep_the_saved_value():
    calls = []

    def value(number):
        calls.append(number)
        return number

    def four(a, b, c, d):
        return [a, b, c, d]

    scope = core.language_scope()
    scope['value'], scope['four'] = value, four
    assert core.execute(parse(
        '(value 1) |four (value 2) (value 3) (value 4)',
    ), scope) == [1, 2, 3, 4]
    assert calls == [1, 2, 3, 4]


def test_missing_required_values_fail_before_calling_the_function():
    calls = []

    def four(a, b, c, d):
        calls.append([a, b, c, d])

    scope = core.language_scope()
    scope['four'] = four
    with pytest.raises(TypeError, match='missing .*required positional'):
        core.execute(parse('four 1 2 3'), scope)
    assert calls == []
