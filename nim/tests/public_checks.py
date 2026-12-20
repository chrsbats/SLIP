"""Public native embedding, checked with an independent schema validator."""

import json
from pathlib import Path
import shutil
import subprocess
import sys

from jsonschema import Draft202012Validator
from jsonschema.exceptions import ValidationError
import pytest

ROOT = Path(__file__).resolve().parents[2]


@pytest.fixture(scope='module', params=['debug', 'release'])
def public_binary(tmp_path_factory, compiler, slip, request):
    work = tmp_path_factory.mktemp('native-public')
    binary = work / 'check'
    command = [str(compiler), 'c', '--hints:off', '--out:' + str(binary),
               '--nimcache:' + str(work / 'cache')]
    if request.param == 'release':
        command.append('-d:release')
    command.append(str(ROOT / 'nim/tests/public_embedding.nim'))
    subprocess.run(command, cwd=ROOT, check=True)
    shutil.copytree(slip.parent / 'grammar', work / 'grammar')
    for library in slip.parent.glob('*koine*'):
        shutil.copy2(library, work)
    return binary


def test_relocated_public_embedding(public_binary, tmp_path):
    module = tmp_path / 'api.slip'
    module.write_text('''
        take: fn {actor, object} [#[actor, object]] |public
        put: fn {actor, object, relation} [relation] |public
    ''')
    process = subprocess.run([str(public_binary), str(module)], cwd=tmp_path,
                             text=True, capture_output=True, timeout=15)
    assert process.returncode == 0, process.stderr
    output = json.loads(process.stdout)
    schema = output['schema']
    Draft202012Validator.check_schema(schema)
    validator = Draft202012Validator(schema)
    validator.validate(output['command'])
    assert output['value'] == ['person', 'key']
    assert 'actor' not in json.dumps(schema)
    Draft202012Validator(output['commands-schema']).validate([
        output['command'],
    ])
    with pytest.raises(ValidationError):
        validator.validate({'function': 'take', 'arguments': {
            'object': 'key', 'extra': 1,
        }})
    if sys.platform.startswith('linux'):
        libraries = subprocess.check_output(['ldd', str(public_binary)],
                                            text=True)
        assert str(public_binary.parent / 'libkoine.so') in libraries
