"""Preserve executable Python language examples as native conformance inputs."""

import hashlib
import json
from pathlib import Path
import runpy

from slip import ScriptRunner


ROOT = Path(__file__).resolve().parents[2]
MODULES = (
    'test_documented_library.py', 'test_documented_metaprogramming.py',
    'test_remaining_values.py', 'test_schema_refs_examples.py',
    'test_value_operations.py',
)
NATIVE_DIFFERENCES = {
    'u64#[18446744073709551615]':
        'Ordinary integer literals use target-native int; this literal exceeds it.',
}


def main():
    cases, differences, sources = [], [], {}
    for module in MODULES:
        path = ROOT / 'tests' / module
        sources[str(path.relative_to(ROOT))] = hashlib.sha256(path.read_bytes()).hexdigest()
        for name, function in runpy.run_path(str(path)).items():
            if not name.startswith('test_'):
                continue
            for mark in getattr(function, 'pytestmark', ()):
                if mark.name != 'parametrize' or mark.args[0] != ('source', 'expected'):
                    continue
                for index, (source, expected) in enumerate(mark.args[1]):
                    origin = f'{module}::{name}[{index}]'
                    if source in NATIVE_DIFFERENCES:
                        differences.append({'origin': origin, 'source': source,
                                            'reason': NATIVE_DIFFERENCES[source]})
                        continue
                    with ScriptRunner(background_io=False) as runner:
                        result = runner.handle_script(source)
                        assert result.status == 'ok', (origin, result.error_message)
                        assert result.value == expected, (origin, result.value, expected)
                    binary = isinstance(expected, bytes)
                    cases.append({'origin': origin, 'source': source,
                                  'binary': binary,
                                  'expected': list(expected) if binary else expected})
    with ScriptRunner(background_io=False) as runner:
        exports = sorted(runner.root_scope.bindings)
    report = {'contract': 'Current executable nondeferred Python language examples',
              'source_sha256': sources, 'python_exports': exports,
              'native_differences': differences, 'cases': cases}
    path = ROOT / 'nim/tests/fixtures/functional_cases.json'
    path.write_text(json.dumps(report, ensure_ascii=False, indent=2) + '\n')
    assert json.loads(path.read_text()) == report
    print(f'Saved {len(cases)} checked language cases, {len(exports)} Python exports, '
          f'and {len(differences)} explicit native difference to {path}')


if __name__ == '__main__':
    main()
