"""Count warm evaluator work separately from python_overhead.py timings."""

import sys
from collections import Counter

from benchmarks.python_overhead import SOURCE_PATH, make_cases
from slip import slip_core as core
from slip import slip_library, slip_persistence
from slip.slip_library import SOURCE, library_scope
from slip.slip_syntax import parse


def trace(name, operation, expected, *, detail=False):
    calls, checks, builtins = Counter(), Counter(), Counter()
    additions = []
    metadata = Counter()
    paths = Counter()
    active = []

    def count(frame, event, function):
        in_core = frame.f_globals is vars(core) or \
            frame.f_globals is vars(slip_persistence)
        if in_core or frame.f_globals is vars(slip_library):
            if event == 'call':
                active.append(frame.f_code.co_qualname)
                paths[tuple(active)] += 1
            elif event == 'return':
                active.pop()
        if in_core:
            if event == 'call':
                calls[frame.f_code.co_name] += 1
                if frame.f_code.co_name in (
                    'scope_metadata', 'scope_parts', '_mapping_metadata',
                ):
                    caller = frame.f_back.f_code.co_name
                    if caller not in ('scope_metadata', 'scope_parts'):
                        metadata[(type(frame.f_locals['value']).__name__,
                                  caller)] += 1
                if frame.f_code.co_name == '_validate_marker':
                    metadata[(type(frame.f_locals['metadata']).__name__,
                              'validation')] += 1
                if detail and frame.f_code is core.add.__code__:
                    additions.append(tuple(frame.f_locals.values()))
            elif event == 'c_call':
                builtins[function.__name__] += 1
                if function is isinstance:
                    checks[frame.f_code.co_name] += 1

    sys.setprofile(count)
    try:
        result = operation()
    finally:
        sys.setprofile(None)
    assert result == expected
    print(name, result, 'core calls', sum(calls.values()),
          'isinstance', sum(checks.values()), 'callable', builtins['callable'])
    if metadata:
        print('metadata callers', dict(metadata))
    if detail and expected == 6:
        assert additions == [(5, 1)]
        print('add arguments', additions)
    print('calls', dict(calls))
    print('checks', dict(checks))
    print('builtins', dict(builtins))
    # Preserve first-visit order, folding repeated paths rather than printing
    # thousands of copies of the same loop body.
    children = {}
    for path in paths:
        children.setdefault(path[:-1], []).append(path)

    def show(parent):
        for path in children.get(parent, ()):
            print('  ' * len(parent) + path[-1], paths[path])
            show(path)

    show(())
    print()


if __name__ == '__main__':
    scope = core.Scope(parent=library_scope())
    core.execute(parse(SOURCE), scope.root)
    core.execute(parse('inc: fn {i} [i: i + 1; i]'), scope)
    method = scope['inc'].methods[0]
    frame = method.sig.bind([5], scope, scope)
    for source in ('i: 5', 'add 5 1', '5 + 1', 'i + 1', 'i: i + 1'):
        terms = method.stacks[0] if source == 'i: i + 1' else \
            core.bind(parse(source), scope, {'i'}).stacks[0]
        stack = list(reversed(terms))
        trace(source, lambda: core.evaluate(stack, frame),
              5 if source == 'i: 5' else 6, detail=True)
        assert not stack
    assert frame['i'] == 6
    frame.update(entry={}, target={'name': 'Jo'})
    source = 'entry.name: target.name'
    code = core.bind(parse(source), scope, {'entry', 'target'})
    core.execute(code, frame)
    trace(source, lambda: core.execute(code, frame), 'Jo', detail=True)
    assert frame['entry'] == {'name': 'Jo'}
    second = core.Get(lambda scope: scope['current'])
    frame.update(target={'ref': core.Get(lambda scope: second)},
                 current={'name': 'Pat'})
    source = 'entry.name: target.ref.name'
    code = core.bind(parse(source), scope, {'entry', 'target'})
    trace(source, lambda: core.execute(code, frame), 'Pat', detail=True)
    assert frame['entry'] == {'name': 'Pat'}
    core.execute(parse(SOURCE_PATH.read_text()), scope)
    code = core.bind(parse('increment 5'), scope)
    trace('increment 5', lambda: core.execute(code, scope), 6, detail=True)
    for name, (_, args, expected) in make_cases().items():
        function = scope[name]
        assert core.invoke(function, args, scope) == expected
        trace(name, lambda: core.invoke(function, args, scope), expected)
