"""Run with uv run python3 -m benchmarks.optional_fields (requires Etcher)."""

from pathlib import Path
from statistics import median
from tempfile import TemporaryDirectory
from timeit import repeat
from unittest.mock import patch

from etcher import DB

from slip import ScriptRunner
from slip import slip_core as core


SOURCE = """
observe: fn {target} [
    entry: #{}
    if [("name" in target)] [entry.name: target.name]
    if [("description" in target)] [entry.description: target.description]
    if [("position" in target)] [entry.position: target.position]
    if [("kind" in target)] [entry.kind: target.kind]
    entry
]
"""


def measure(db, runner):
    from benchmarks.execution_trace import trace

    db['item'] = {'__slip__': {'type': 'scope', 'prototype': 'Item'},
                  'name': 'coin', 'position': 7, 'kind': 'money'}
    target = db['item']
    marker = target['__slip__'].uid
    result = runner.handle_script(SOURCE)
    assert result.status == 'ok', result.error_message
    observe = runner.scope['observe']

    def batch():
        for _ in range(100):
            entry = observe(target, scope=runner.scope)
        return entry

    # Use the public command execution boundary without parsing per call.
    def run():
        result = runner._run(lambda frame: batch())
        assert result.status == 'ok', result.error_message
        assert result.value == {'name': 'coin', 'position': 7, 'kind': 'money'}

    run()
    trace('100 observations', run, None)
    pipe = target.db.pipe
    with patch.object(pipe, 'hget', wraps=pipe.hget) as reads, \
            patch.object(pipe, 'hexists', wraps=pipe.hexists) as checks, \
            patch.object(pipe, 'hgetall', wraps=pipe.hgetall) as scans, \
            patch.object(core, 'code_value', wraps=core.code_value) as copies:
        run()
        for name, calls in [('hget', reads), ('hexists', checks)]:
            count = sum(uid == marker or key in ('meta', '__slip__')
                        for (uid, key), _ in calls.call_args_list)
            print(name, 'total', calls.call_count, 'metadata', count)
        scans.assert_not_called()
        print('hgetall (including backrefs)', scans.call_count)
        print('recursive code_value calls', copies.call_count)
    times = repeat(run, number=5, repeat=7)
    print(f'100 observations, median of 7 x 5: {median(times)*200:.3f} ms')


if __name__ == '__main__':
    with TemporaryDirectory() as directory, \
            ScriptRunner(background_io=False) as runner:
        db = DB(str(Path(directory) / 'bench.db'))
        try:
            measure(db, runner)
        finally:
            db.shutdown()
