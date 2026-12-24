import pytest


@pytest.mark.parametrize("arguments, detail", [
    ("#{x: 'bad'}", "x: string"),
    ("#{y: 3}", "unexpected argument: y"),
    ("#[1] #{x: 2}", "duplicate argument: x"),
    ("#{}", "missing argument: x"),
])
def test_named_rejection_identifies_the_input(runner, arguments, detail):
    result = runner.handle_script("use: fn {x: int} [x]; call use " + arguments)
    assert result.status == "err"
    assert detail in result.error_message
    assert "{x: int}" in result.error_message


def test_wrap_receives_original_arguments_before_binding(runner):
    result = runner.handle_script("""
        trace: fn {target} [
            wrap target (fn {args, names} [
                emit 'audit' #[args, names]
                call target args names
            ])
        ]
        collect: fn {handler, frame: int, tail...} [#[handler, frame, tail]]
        traced: trace collect
        #[
            traced #[1, 2] 3 4 5,
            call traced #{tail: #[6], frame: 7, handler: #[8]},
            call traced #[9] #{frame: 10},
            to-str (get-sig traced)
        ]
    """)
    assert result.status == "ok", result.error_message
    assert result.value == [
        [[1, 2], 3, [4, 5]], [[8], 7, [6]], [9, 10, []],
        "{handler, frame: `int`, tail...}",
    ]
    assert [effect["message"] for effect in result.side_effects] == [
        [[[1, 2], 3, 4, 5], {}],
        [[], {"tail": [6], "frame": 7, "handler": [8]}],
        [[9], {"frame": 10}],
    ]


def test_wrapper_runs_target_guard_once_after_handler(runner):
    result = runner.handle_script("""
        positive: fn {x} [emit 'guard' x; x > 0]
        pick: fn {fallback} ['fallback']
        pick: fn {x: `int` |where positive x} ['positive']
        traced: wrap pick (fn {args, names} [
            emit 'handler' args
            call pick args names
        ])
        #[traced -1, traced 2]
    """)
    assert result.status == "ok", result.error_message
    assert result.value == ["fallback", "positive"]
    assert [effect["message"] for effect in result.side_effects] == [
        [-1], -1, [2], 2,
    ]


def test_partial_only_projects_compatible_prefixes(runner):
    result = runner.handle_script("""
        choose: fn {x: int, n} [x + n]
        choose: fn {x: string, word} [x + word]
        one: partial choose 1
        #[to-str (get-sig one), one 3, call one #{n: 4}]
    """)
    assert result.status == "ok", result.error_message
    assert result.value == ["{n}", 4, 5]
    rejected = runner.handle_script("call one #{word: 4}")
    assert rejected.status == "err"
    assert "No matching method" in rejected.error_message


def test_partial_can_bind_into_rest_and_wrap_nullary_functions(runner):
    result = runner.handle_script("""
        collect: fn {x, tail...} [#[x, tail]]
        first: partial collect 1 2
        total: fn {x, y} [x + y]
        three: partial total 1 2
        traced: wrap three (fn {args, names} [call three args names])
        #[first 3, first 4, traced]
    """)
    assert result.status == "ok", result.error_message
    assert result.value == [[1, [2, 3]], [1, [2, 4]], 3]


def test_wrappers_reuse_the_interface_but_dispatch_on_the_live_target(runner):
    result = runner.handle_script("""
        choose: fn {x, y} ['original']
        first: partial choose 1
        forwarded: wrap choose (fn {args, names} [call choose args names])
        exported: command choose
        choose: fn {x: int, y: int} ['typed']
        choose: fn {x, y, z} [z]
        #[first 2, forwarded 1 2, exported 1 2, first 2 3,
          call first #{z: 4, y: 2}, call forwarded #[1] #{y: 2, z: 5}]
    """)
    assert result.status == "ok", result.error_message
    assert result.value == ["typed", "typed", "typed", 3, 4, 5]


def test_named_guard_fallback_reorders_each_candidate_through_wrappers(runner):
    result = runner.handle_script("""
        f: fn {x, a, b} [#[a, b]]
        f: fn {x, b, a |where a < b} ['guard']
        p: partial f 1
        w: wrap f (fn {args, names} [call f args names])
        c: command f
        #[call f #{x: 1, a: 5, b: 2}, call p #{a: 5, b: 2},
          call w #[1] #{b: 2, a: 5}, call c #{x: 1, a: 5, b: 2},
          call p #{a: 2, b: 5}]
    """)
    assert result.status == "ok", result.error_message
    assert result.value == [[5, 2]] * 4 + ["guard"]


def test_wrapper_can_intercept_without_matching_the_target(runner):
    result = runner.handle_script("""
        f: fn {x: int} [fail 'unexpected']
        capture: wrap f (fn {args, names} [#[args, names]])
        call capture #[#{x: 1}] #{scope: 2, named: 3, host: 4}
    """)
    assert result.status == "ok", result.error_message
    assert result.value == [[{"x": 1}], {"scope": 2, "named": 3, "host": 4}]


def test_partial_remains_a_fallback_when_extended(runner):
    result = runner.handle_script("""
        inc: partial add 1
        inc: fn {x: `int` |where x > 0} [99]
        #[inc 2, inc -2]
    """)
    assert result.status == "ok", result.error_message
    assert result.value == [99, -1]


def test_wrappers_own_argument_collections_but_share_values(runner):
    result = runner.handle_script("""
        f: fn {x, y} [#[x, y]]
        edit: wrap f (fn {args, names} [
            args[0].n: 2
            args[0]: 3
            names.y: 4
            call f args names
        ])
        supplied: #[#{n: 1}]
        named: #{y: 5}
        #[call edit supplied named, supplied, named]
    """)
    assert result.status == "ok", result.error_message
    assert result.value == [[3, 4], [{"n": 2}], {"y": 5}]


def test_partial_can_precede_the_first_compatible_method(runner):
    result = runner.handle_script("""
        f: fn {x: string} [x]
        first: partial f 1
        second: partial first 2
        f: fn {x: int, y, z} [#[x, y, z]]
        call second #{z: 3}
    """)
    assert result.status == "ok", result.error_message
    assert result.value == [1, 2, 3]


def test_partial_resolves_dynamic_targets_on_each_call(runner):
    result = runner.handle_script("""
        /target: fn {x, y} [x + y]
        by-name: partial 'target' 10
        by-path: partial `target` 10
        before: by-name 2
        /target: fn {x, y} [x - y]
        #[before, by-name 2, by-path 2]
    """)
    assert result.status == "ok", result.error_message
    assert result.value == [12, 8, 8]


def test_named_forwarding_and_projected_partials(runner):
    result = runner.handle_script("""
        show: fn {x, y: `int`, tail... |where x < y} [#[x, y, tail]]
        first: partial show 1
        forward: fn {target, args, names} [call target args names]
        wrapped: partial forward first
        s: get-sig first
        copy: sig #{parameters: s.parameters, rest: s.rest}
        #[
            to-str copy,
            call first #{y: 5},
            call wrapped #{names: #{tail: #[7], y: 4}, args: #[]},
            call show #[1] #{y: 2},
            call `show` #{y: 3, x: 1},
            first 6 8 9,
            to-str (get-sig show)
        ]
    """)
    assert result.status == "ok", result.error_message
    assert result.value[:6] == [
        "{y: `int`, tail...}", [1, 5, []], [1, 4, [7]],
        [1, 2, []], [1, 3, []], [1, 6, [8, 9]],
    ]
    assert result.value[6].startswith("{x, y: `int`, tail...")


def test_named_values_are_data_and_overloads_use_their_own_order(runner):
    result = runner.handle_script("""
        pick: fn {a: `int`, b: `string`} ['first']
        pick: fn {b: `boolean`, a: `int`} [#[b, a]]
        store: fn {target, args} [target.saved: args]
        state: #{}
        save: partial store state
        call save #{args: #[5, 6]}
        keep: fn {value} [value]
        #[call pick #{a: 3, b: true}, state.saved, keep #{x: 1}]
    """)
    assert result.status == "ok", result.error_message
    assert result.value == [[True, 3], [5, 6], {"x": 1}]


@pytest.mark.parametrize("arguments", [
    "#[1] #{x: 2, y: 3}", "#{x: 1}", "#{x: 1, y: 2, extra: 3}",
    "#[1, 2, 3] #{tail: #[4]}", "#{x: 1, y: 2, tail: 'bad'}",
    "#{x: 2, y: 1}",
])
def test_named_rejection_before_body(runner, arguments):
    result = runner.handle_script(
        "f: fn {x, y, tail... |where x < y} [emit 'bad' 1]; "
        "call f " + arguments
    )
    assert result.status == "err"
    assert "No matching method" in result.error_message
    assert all("bad" not in effect["topics"] for effect in result.side_effects)
