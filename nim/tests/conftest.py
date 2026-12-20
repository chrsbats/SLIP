"""Shared build of the actual relocated native CLI."""

import os
from pathlib import Path
import shutil
import subprocess

import pytest


ROOT = Path(__file__).resolve().parents[2]


@pytest.fixture(scope='session')
def compiler():
    executable = os.environ.get('NIM') or shutil.which('nim')
    assert executable, 'Set NIM to the native Nim compiler executable'
    return Path(executable).resolve()


@pytest.fixture(scope='session')
def slip(tmp_path_factory, compiler):
    work = tmp_path_factory.mktemp('native-cli')
    environment = {
        **os.environ,
        'PATH': str(compiler.parent) + os.pathsep + os.environ['PATH'],
    }
    subprocess.run([
        str(compiler.with_name('nimble')), 'build', '-d:release',
        '--nimcache:' + str(work / 'cache'),
    ], cwd=ROOT / 'nim', env=environment, check=True)
    bundle = work / 'installation'
    shutil.copytree(ROOT / 'nim/bin', bundle)
    binary = bundle / ('slip.exe' if os.name == 'nt' else 'slip')
    assert binary.is_file()
    assert len(list((bundle / 'grammar').glob('*.yaml'))) == 3
    return binary
