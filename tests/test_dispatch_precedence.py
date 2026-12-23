from collections import UserDict
from collections.abc import Mapping
from unittest.mock import patch

import pytest

from slip import slip_core as core


def test_inline_guard_after_final_bare_type(runner):
    result = runner.handle_script("""
        Parcel: scope #{}
        route: fn {item} ['truck']
        route: fn {item: Parcel |where item.kg <= 5} ['bike']
        rate: fn {x} [0]
        rate: fn {x: int |where x > 0 -> int} [x * 2]
        #[rate 3, rate -1, rate 1.5,
          route (create Parcel [kg: 2]), route (create Parcel [kg: 9])]
    """)
    assert result.status == 'ok', result.error_message
    assert result.value == [6, 0, 0, 'bike', 'truck']


@pytest.mark.parametrize(('fields', 'expected'), [
    ({}, 'dict'),
    ({'meta': {'headers': {}}}, 'dict'),
    ({'meta': {'parent': None}}, 'fallback'),
    ({'__slip__': {'type': 'scope'}}, 'fallback'),
])
def test_dict_overload_checks_mapping_once_and_excludes_scopes(
    runner, fields, expected,
):
    value = UserDict(fields)
    runner.root_scope['obj'] = value
    result = runner.handle_script("""
        pick: fn {v: dict} ['dict']
        pick: fn {v} ['fallback']
    """)
    assert result.status == 'ok', result.error_message
    with patch.object(core, 'isinstance', wraps=isinstance,
                      create=True) as checks:
        result = runner.handle_script('pick obj')
    assert result.status == 'ok', result.error_message
    assert result.value == expected
    assert sum(obj is value and kind is Mapping
               for (obj, kind), _ in checks.call_args_list) == 1


def test_exact_arity_beats_variadic_after_partial(runner):
    src = """
inc: partial add 1
inc: fn {y} [ y + 1 ]
inc 10
"""
    res = runner.handle_script(src)
    assert res.status == 'ok', res.error_message
    assert res.value == 11


def test_compose_prefers_exact_over_variadic_after_partial(runner):

    # Prime the name with a variadic method via partial (rest param).
    res = runner.handle_script("inc: partial add 1")
    assert res.status == 'ok', res.error_message

    # Now define an exact-arity method later, and compose.
    script = """
double: fn {x} [ x * 2 ]
inc: fn {y} [ y + 1 ]
f: compose inc double
f 10
"""
    res = runner.handle_script(script)
    # Select the exact {y} method of inc during compose.
    assert res.status == 'ok', res.error_message
    assert res.value == 21


def test_foreach_chain_prefers_exact_over_variadic_after_partial(runner):

    # Seed a variadic method in a prior run.
    res = runner.handle_script("inc: partial add 1")
    assert res.status == 'ok', res.error_message

    # Select the later exact-arity method through a foreach-driven chain.
    script = """
inc: fn {y} [ y + 1 ]

apply-each: fn {fs, x} [
    result: x
    foreach {f} fs [
        result: f result
    ]
    result
]

apply-each #[core-function `inc`] 10
"""
    res = runner.handle_script(script)
    # Expected: exact-arity inc should be selected, yielding 11.
    assert res.status == 'ok', res.error_message
    assert res.value == 11
