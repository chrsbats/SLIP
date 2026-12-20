"""Run with uv run python3 -m benchmarks.block_sharing."""

import sys
from statistics import median
from timeit import repeat

from slip import slip_core as core
from slip.slip_library import SOURCE, library_scope
from slip.slip_syntax import parse


PROGRAM = """
choose: fn {n} [if [n > 0] [n + 1] [0]]
count-up: fn {n} [i: 0; while [i < n] [i: + 1]; i]
sum-items: fn {items} [total: 0; foreach {x} items [total: + x]; total]
relay: fn {block} [block]
apply-block: fn {block} [core-execute block (current-scope)]
helper: fn {n} [apply-block (relay [1 + 2 + 3 + 4])]
make-block: fn {n} [relay [n + 2 + 3 + 4]]
"""


def measure(label, operation, expected):
    assert operation() == expected
    calls = 0
    copy = core.code_value.__code__

    def count(frame, event, arg):
        nonlocal calls
        if event == 'call' and frame.f_code is copy:
            calls += 1

    sys.setprofile(count)
    try:
        for _ in range(100):
            operation()
    finally:
        sys.setprofile(None)
    times = repeat(operation, number=1000, repeat=7)
    print(f'{label:10} {calls:5} copy visits/100, '
          f'{median(times)*1000:7.3f} ms/1000 (median of 7)')


if __name__ == '__main__':
    scope = core.Scope(parent=library_scope())
    core.execute(parse(SOURCE), scope.root)
    core.execute(parse(PROGRAM), scope)
    for label, arg, expected in [
        ('choose', 4, 5), ('count-up', 4, 4),
        ('sum-items', [1, 2, 3, 4], 10), ('helper', 4, 10),
    ]:
        function = scope[label]
        measure(label, lambda: function(arg, scope=scope), expected)
    make = scope['make-block']
    measure('inspection', lambda: make(4, scope=scope)[0][-1], 4)
