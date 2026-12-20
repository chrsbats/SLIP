"""Cross-process native cache checks with the real parser and OS locks."""

import os
from pathlib import Path
import subprocess
import shutil

import pytest

ROOT = Path(__file__).resolve().parents[2]


@pytest.fixture(scope='module', params=['debug', 'release'])
def loader(tmp_path_factory, compiler, slip, request):
    work = tmp_path_factory.mktemp('native-cache')
    binary = work / 'loader'
    command = [
        str(compiler), 'c', '--hints:off', '--boundChecks:on', '--overflowChecks:on',
        '--out:' + str(binary),
        '--nimcache:' + str(work / 'cache'),
    ]
    if request.param == 'release':
        command.append('-d:release')
    command.append(str(ROOT / 'nim/tests/cache_embedding.nim'))
    subprocess.run(command, cwd=ROOT, check=True)
    shutil.copytree(slip.parent / 'grammar', binary.parent / 'grammar')
    for library in slip.parent.glob('*koine*'):
        shutil.copy2(library, binary.parent)
    return binary


@pytest.fixture
def cache_env(tmp_path):
    return {**os.environ, 'SLIP_CACHE_DIR': str(tmp_path / 'cache'),
            'WAIT_FOR_START': '', 'NO_PARSER': ''}


def load(loader, path, environment, *, no_parser=False):
    result = subprocess.run([
        str(loader), str(path),
    ], env={**environment, 'NO_PARSER': '1' if no_parser else ''},
        text=True, capture_output=True, timeout=30)
    assert result.returncode == 0, result.stderr
    return int(result.stdout)


def test_new_process_hits_shared_content_without_constructing_parser(
    loader, cache_env, tmp_path,
):
    first, second = tmp_path / 'first.slip', tmp_path / 'second.slip'
    first.write_text('f: fn {x} [x + 1]')
    second.write_text(first.read_text())
    assert load(loader, first, cache_env) == 1
    assert load(loader, second, cache_env, no_parser=True) == 0
    directory = tmp_path / 'cache/transformed-nim'
    assert len(list((directory / 'artifacts').glob('*.json'))) == 1
    assert len(list((directory / 'paths').glob('*.index'))) == 2
    assert len({path.read_text() for path in (directory / 'paths').glob('*.index')}) == 1


def test_concurrent_processes_parse_shared_cold_content_once(
    loader, cache_env, tmp_path,
):
    paths = [tmp_path / name for name in ('first.slip', 'second.slip')]
    for path in paths:
        path.write_text('\n'.join(f'value-{i}: {i}' for i in range(100)))
    workers = []
    try:
        for path in paths:
            workers.append(subprocess.Popen([
                str(loader), str(path),
            ], env={**cache_env, 'WAIT_FOR_START': '1'}, text=True,
                stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                stderr=subprocess.PIPE))
        for worker in workers:
            assert worker.stdout.readline() == 'ready\n'
        for worker in workers:
            worker.stdin.write('start\n')
            worker.stdin.flush()
        counts = []
        for worker in workers:
            output, error = worker.communicate(timeout=30)
            assert worker.returncode == 0, error
            counts.append(int(output))
        assert sorted(counts) == [0, 1]
    finally:
        for worker in workers:
            if worker.poll() is None:
                worker.kill()
            worker.wait(timeout=5)


def test_content_changes_invalidate_unchanged_file_stats(
    loader, cache_env, tmp_path,
):
    path = tmp_path / 'changing.slip'
    path.write_text('value: 7')
    previous = path.stat()
    assert load(loader, path, cache_env) == 1
    path.write_text('value: 9')
    os.utime(path, ns=(previous.st_atime_ns, previous.st_mtime_ns))
    assert load(loader, path, cache_env) == 1
    assert load(loader, path, cache_env, no_parser=True) == 0


def test_corrupt_cache_repairs_without_following_artifact_symlinks(
    loader, cache_env, tmp_path,
):
    path = tmp_path / 'program.slip'
    path.write_text('value: 7')
    assert load(loader, path, cache_env) == 1
    artifacts = tmp_path / 'cache/transformed-nim/artifacts'
    artifact = next(artifacts.glob('*.json'))
    artifact.write_text('corrupt')
    assert load(loader, path, cache_env) == 1
    if os.name == 'posix':
        external = tmp_path / 'outside'
        external.write_text('unchanged')
        artifact.unlink()
        artifact.symlink_to(external)
        assert load(loader, path, cache_env) == 1
        assert external.read_text() == 'unchanged'
        assert not artifact.is_symlink()
    assert load(loader, path, cache_env, no_parser=True) == 0
