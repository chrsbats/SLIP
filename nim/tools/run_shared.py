"""Build and run one checked native pytest probe in a fresh evidence directory."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

from verify_functional import ROOT, digest, fingerprints


def sources():
    result = fingerprints()
    for directory in ('tests', 'slip', 'docs'):
        for path in (ROOT / directory).rglob('*'):
            if path.suffix in {'.py', '.md'}:
                result[str(path.relative_to(ROOT))] = digest(path)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=['debug', 'release'])
    parser.add_argument('directory', type=Path)
    args = parser.parse_args()
    mode = args.mode
    work = args.directory.resolve()
    work.mkdir(parents=True, exist_ok=True)
    nodes = work / f'{mode}.nodes'
    if nodes.exists():
        raise SystemExit(f'Refusing to append to {nodes}')
    bundle = work / mode
    bundle.mkdir(exist_ok=True)
    binary = bundle / 'probe'
    grammar = bundle / 'grammar'
    grammar.mkdir(exist_ok=True)
    for path in (ROOT / 'grammar').glob('*.yaml'):
        shutil.copy2(path, grammar)
    for path in (ROOT / 'nim/bin').glob('*koine*'):
        shutil.copy2(path, bundle)
    compiler = os.environ.get('NIM') or shutil.which('nim')
    flags = [compiler, 'c', '--overflowChecks:on', '--boundChecks:on',
             '--hints:off', '--parallelBuild:4', '--nimcache:' + str(work / f'cache-{mode}')]
    if mode == 'release':
        flags.append('-d:release')
    builds = [flags + ['--out:' + str(binary), 'nim/tests/conformance.nim'],
              flags + ['-d:slipTestCli', '--out:' + str(bundle / 'slip'), 'nim/src/slip.nim']]
    before = sources()
    with (work / f'{mode}.build').open('w') as stream:
        for build in builds:
            subprocess.run(build, cwd=ROOT, stdout=stream, stderr=subprocess.STDOUT, check=True)
    env = dict(os.environ, SLIP_NIM_PROBE=str(binary), SLIP_NIM_LOG=str(nodes),
               SLIP_NIM_SHARED='1')
    env.pop('LD_LIBRARY_PATH', None)
    subprocess.run([binary], input='{"background":false}\n', text=True, env=env, check=True)
    command = [sys.executable, '-m', 'pytest', '-p', 'nim.tests.conformance',
               '-q', '--tb=short', 'tests', '--junitxml=' + str(work / f'{mode}.xml')]
    log = work / f'{mode}.log'
    with log.open('w') as stream:
        status = subprocess.run(command, cwd=ROOT, env=env, stdout=stream,
                                stderr=subprocess.STDOUT).returncode
    report = dict(builds=builds, command=command, status=status, binary=digest(binary),
                  bundle={str(p.relative_to(bundle)): digest(p)
                          for p in bundle.rglob('*') if p.is_file()},
                  nodes=digest(nodes), sources=before, unchanged=before == sources())
    path = work / f'{mode}.json'
    path.write_text(json.dumps(report, indent=2) + '\n')
    assert json.loads(path.read_text()) == report
    print(log.read_text().splitlines()[-1])
    return status or int(not report['unchanged'])


if __name__ == '__main__':
    raise SystemExit(main())
