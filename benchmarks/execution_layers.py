"""Compare matched work with the reducer's drivers and production SLIP."""
from functools import partial

from benchmarks import reducer_resolution as reducer
from benchmarks.python_overhead import SOURCE_PATH, make_cases
from slip import slip_core as core
from slip.slip_library import SOURCE, library_scope
from slip.slip_syntax import parse


def evaluate(terms, namespace):
    return core.evaluate(terms[::-1], namespace)


def comparisons():
    scope = library_scope()
    core.execute(parse(SOURCE), scope)
    source = parse(SOURCE_PATH.read_text())
    core.execute(source, scope)
    operators, programs, _ = reducer.prepare()
    cases = reducer.make_cases(operators, programs)
    # Same itemgetters, arithmetic and dict, same Python loop and stores.
    flat = {}
    for name, expression in programs["resolved"].items():
        terms = [core.Pipe(x) if i % 2 else core.Get(x) if callable(x) else x
                 for i, x in enumerate(expression)]
        flat[name] = core.convert(terms, scope)

    sources = {
        "condition": "i < limit", "sum": "total + i", "increment": "i + 1",
        "visible": "obj.visible", "count": "count + 1",
        "weight": "total + obj.stats.weight",
    }
    names = {"i", "limit", "total", "count", "obj"}
    bound = {k: core.bind(parse(v), scope, names).stacks[0]
             for k, v in sources.items()}
    frame = core.Scope(parent=scope)

    def in_frame(terms, namespace):
        frame.bindings = namespace
        return core.evaluate(terms[::-1], frame)

    rows = core.bind(parse("i < limit; total: total + i; i: i + 1"),
                     scope, names).stacks
    condition, accumulate, advance = rows

    def stores(limit):
        data = dict(operators, total=0, i=0, limit=limit)
        while in_frame(condition, data):
            in_frame(accumulate, data)
            in_frame(advance, data)
        return data["total"]

    for name, drive in [("loop-sum", reducer.run_loop),
                        ("traverse-objects", reducer.run_traversal)]:
        functions, args, expected = cases[name]
        functions["pop/dict"] = partial(drive, evaluate, flat, operators)
        functions["pop/scope"] = partial(drive, in_frame, bound, operators)
        if name == "loop-sum":
            functions["pop/stores"] = stores
        functions["production"] = lambda arg, fn=scope[name]: core.invoke(
            fn, [arg], scope,
        )
        yield name, functions, args, expected
        assert not scope.effects

    # Hold the interpreted loop constant; vary just the increment function.
    template = core.Code([row for row in source
                          if row[0].keys == ["function-calls"]])
    python, args, expected = make_cases()["function-calls"]
    functions = {"python": python}
    for label, target in [("native", lambda n: n + 1),
                          ("lambda", scope["increment"].methods[0]),
                          ("production", scope["increment"])]:
        local = core.Scope({"increment": target}, scope)
        fn = core.execute(template, local)
        functions[label] = lambda n, fn=fn: core.invoke(fn, [n], scope)
    yield "function-calls", functions, args, expected
    assert not scope.effects


if __name__ == "__main__":
    for name, functions, args, expected in comparisons():
        # Use the reducer's rotating batches, result and mutation checks.
        timings = reducer.measure_timings(name, functions, args, expected, 7)
        print(name, expected, "microseconds", {
            key: round(values["median_ns"] / 1000, 2)
            for key, values in timings.items()
        })
