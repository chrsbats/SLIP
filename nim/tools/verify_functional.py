"""Verify the native functional checkpoint and retain matching evidence."""

from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[2]


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def fingerprints():
    paths = [*ROOT.glob('nim/src/**/*.nim'), *ROOT.glob('nim/tests/*.nim'),
             *ROOT.glob('nim/tests/*.py'), *ROOT.glob('nim/tools/*.py'),
             *ROOT.glob('nim/tools/*.nim'),
             *ROOT.glob('nim/tests/fixtures/*.json'),
             *ROOT.glob('grammar/*.yaml')]
    paths += [ROOT / name for name in (
        'nim/config.nims', 'nim/tests/config.nims', 'nim/slip_nim.nimble',
        'slip/root.slip',
    )]
    return {str(path.relative_to(ROOT)): digest(path)
            for path in sorted(paths)}


def verify():
    executable = os.environ.get('NIM') or shutil.which('nim')
    if not executable:
        raise SystemExit('Set NIM to the native Nim compiler executable')
    compiler = str(Path(executable).resolve())
    work = Path(tempfile.mkdtemp(prefix='slip-nim-functional-'))
    before = fingerprints()
    jobs = [(mode, path) for mode in ('debug', 'release')
            for path in sorted(ROOT.glob('nim/tests/test_*.nim'))]
    fixture = json.loads((ROOT / 'nim/tests/fixtures/functional_cases.json')
                         .read_text())

    def run_suite(job):
        mode, source = job
        binary = work / f'{mode}-{source.stem}'
        command = [compiler, 'c', '--hints:off', '--overflowChecks:on',
                   '--boundChecks:on', '--out:' + str(binary),
                   '--nimcache:' + str(binary) + '-cache']
        if mode == 'release':
            command.append('-d:release')
        command.append(str(source))
        build = subprocess.run(command, cwd=ROOT, text=True,
                               capture_output=True, timeout=180)
        if build.returncode:
            return {'mode': mode, 'suite': source.name, 'command': command,
                    'build_status': build.returncode,
                    'build_output': build.stdout + build.stderr, 'passed': 0,
                    'ok': False}
        execution = subprocess.run([str(binary)], cwd=ROOT, text=True,
                                   capture_output=True, timeout=90)
        expected = len(fixture['cases']) if source.stem == 'test_functional' \
            else len(re.findall(r'^\s*test "', source.read_text(), re.M))
        passed = len(re.findall(r'^\s*\[OK\]', execution.stdout, re.M))
        return {
            'mode': mode, 'suite': source.name, 'command': command,
            'binary': str(binary), 'binary_sha256': digest(binary),
            'build_status': build.returncode,
            'build_output': build.stdout + build.stderr,
            'status': execution.returncode,
            'output': execution.stdout + execution.stderr,
            'expected': expected, 'passed': passed,
            'ok': execution.returncode == 0 and passed == expected,
        }

    with ThreadPoolExecutor(max_workers=2) as pool:
        suites = list(pool.map(run_suite, jobs))
    environment = {**os.environ, 'NIM': compiler}
    boundary_command = ['uv', 'run', 'pytest', '-q',
                        'nim/tests/cli_checks.py',
                        'nim/tests/http_checks.py',
                        'nim/tests/cache_checks.py',
                        'nim/tests/jobs_checks.py',
                        'nim/tests/public_checks.py',
                        '--basetemp=' + str(work / 'boundaries'),
                        '--junitxml=' + str(work / 'boundaries.xml')]
    boundary = subprocess.run(boundary_command, cwd=ROOT, env=environment,
                              text=True, capture_output=True, timeout=600)
    checks = []
    if (work / 'boundaries.xml').exists():
        checks = list(ET.parse(work / 'boundaries.xml').iter('testcase'))
    passed_checks = sum(not any(case.find(name) is not None
                                for name in ('failure', 'error', 'skipped'))
                        for case in checks)
    artifact_names = {'check', 'loader', 'slip', 'libkoine.so', 'koine.dll',
                      'libkoine.dylib'}
    artifacts = {str(path): digest(path)
                 for path in (work / 'boundaries').rglob('*')
                 if path.is_file() and (path.name in artifact_names
                                        or path.parent.name == 'grammar')}
    inventory_binary = work / 'inventory'
    inventory_command = [compiler, 'c', '--hints:off', '-d:release',
                         '--out:' + str(inventory_binary),
                         '--nimcache:' + str(work / 'inventory-cache'),
                         str(ROOT / 'nim/tools/inventory.nim')]
    inventory_build = subprocess.run(inventory_command, cwd=ROOT, text=True,
                                     capture_output=True, timeout=180)
    inventory = None
    inventory_output = inventory_build.stdout + inventory_build.stderr
    if inventory_build.returncode == 0:
        inventory_run = subprocess.run([
            str(inventory_binary), str(work / 'inventory.json'),
        ], cwd=ROOT, text=True, capture_output=True, timeout=30)
        inventory_output += inventory_run.stdout + inventory_run.stderr
        if inventory_run.returncode == 0:
            inventory = json.loads((work / 'inventory.json').read_text())
            artifacts[str(inventory_binary)] = digest(inventory_binary)
    after = fingerprints()
    report = {
        'scope': 'Nondeferred native functional completion',
        'compiler': compiler,
        'compiler_version': subprocess.check_output(
            [compiler, '--version'], text=True),
        'work': str(work), 'sources': after,
        'contract_document_snapshot': {
            name: digest(ROOT / name)
            for name in ('nim/SPEC.md', 'nim/PLAN.md', 'nim/README.md')
        },
        'artifacts': artifacts,
        'inventory': inventory,
        'inventory_output': inventory_output,
        'known_dependency_limits': [
            'toml_serialization 0.2.20 emits invalid apostrophe escapes',
            'NimYAML 2.2.1 can lose tagged cyclic aliases',
        ],
        'sources_unchanged': before == after, 'suites': suites,
        'totals': {mode: sum(item['passed'] for item in suites
                             if item['mode'] == mode)
                   for mode in ('debug', 'release')},
        'boundaries': {
            'command': boundary_command, 'status': boundary.returncode,
            'count': len(checks),
            'passed': passed_checks,
            'passed_cases': [case.get('name') for case in checks
                             if not any(case.find(tag) is not None
                                        for tag in ('failure', 'error', 'skipped'))],
            'output': boundary.stdout + boundary.stderr,
        },
        'ok': (all(item['ok'] for item in suites) and before == after
                and boundary.returncode == 0 and passed_checks == len(checks) == 68
               and inventory is not None
               and not inventory['missing_exports']),
    }
    path = Path(os.environ.get('SLIP_NIM_REPORT', ROOT / 'outputs/nim_native.json'))
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(report, indent=2) + '\n')
    saved = json.loads(path.read_text())
    assert saved['sources'] == fingerprints()
    for item in saved['suites']:
        if 'binary' in item:
            assert digest(Path(item['binary'])) == item['binary_sha256']
    for mode, total in saved['totals'].items():
        assert total == sum(item['passed'] for item in saved['suites']
                            if item['mode'] == mode)
    for artifact, expected in saved['artifacts'].items():
        assert digest(Path(artifact)) == expected
    assert saved['boundaries']['passed'] == passed_checks
    print(json.dumps({key: saved[key] for key in
                      ('ok', 'totals', 'sources_unchanged')}, indent=2))
    for item in suites:
        if not item['ok']:
            print(item['mode'], item['suite'],
                  item.get('output', item['build_output']))
    if boundary.returncode:
        print(boundary.stdout + boundary.stderr)
    print(path)
    return 0 if saved['ok'] else 1


if __name__ == '__main__':
    raise SystemExit(verify())
