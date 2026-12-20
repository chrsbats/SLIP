"""Trace binding separately from evaluation, including a later shadow."""

import inspect

from benchmarks.execution_trace import trace
from benchmarks.python_overhead import SOURCE_PATH
from slip import slip_core as core
from slip.slip_library import SOURCE, library_scope
from slip.slip_syntax import parse


class Unused:
    inspections = 0

    @property
    def __signature__(self):
        self.inspections += 1
        return inspect.signature(core.add)

    def __call__(self, *args):
        raise AssertionError("shadowed target called")


def statement(text, scope, expected, *, outcome=False):
    source = parse(text)
    saved = []

    def prepare():
        saved.append(core.bind(source, scope, {"i"}))

    def run():
        result = core.execute(saved[0], scope)
        return result["value"] if outcome else result

    trace("bind " + text, prepare, None)
    trace("run " + text, run, expected)


if __name__ == "__main__":
    scope = core.Scope(parent=library_scope())
    core.execute(parse(SOURCE), scope.root)
    scope["i"] = 5
    for text in ("add 5 1", "5 + 1", "i: i + 1"):
        statement(text, scope, 6)

    for row in parse(SOURCE_PATH.read_text()):
        definition = core.Code([row])
        name = row[0].keys[0]
        trace("define " + name, lambda: type(
            core.execute(definition, scope),
        ).__name__, "Generic")
    statement("increment 5", scope, 6)

    for spelling in ("op", "|op"):
        frame = core.Scope(parent=scope)
        target = Unused()
        frame["op"] = core.Pipe(target) if spelling == "op" else target
        frame["ops"] = [scope["-"]]
        statement(f"before: [5 {spelling} 1]; foreach {{op}} ops [none]; "
                  "do before", frame, 4, outcome=True)
        print(spelling, "unused signature inspections:", target.inspections)
