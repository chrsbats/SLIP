"""Execute the current guides through the shipped synchronous package."""

import ast
from dataclasses import dataclass
import json
from pathlib import Path
import subprocess

import httpx
import pytest

from slip import PublicModule, ScriptRunner
from slip.slip_core import Path as SlipPath, PathLiteral, Scope
from slip.slip_syntax import parse


ROOT = Path(__file__).resolve().parents[1]
DOCS = [ROOT / 'README.md', ROOT / '.agents/skills/slip/SKILL.md',
        *sorted((ROOT / 'docs').glob('*.md'))]


@dataclass(frozen=True)
class Example:
    path: Path
    line: int
    source: str
    expectation: str = 'parse'
    setup: str | None = None

    @property
    def test_id(self):
        return f'{self.path.relative_to(ROOT)}:{self.line}'


def extract_examples(language):
    examples = []
    for path in DOCS:
        start, body, expectation, setup = None, [], 'parse', None
        for number, line in enumerate(path.read_text().splitlines(), 1):
            text = line.strip()
            if start is None:
                if (text.startswith('<!-- slip-test: ')
                        and text.endswith(' -->')):
                    instruction = text[len('<!-- slip-test: '):-4]
                    if instruction.startswith('setup='):
                        setup = instruction[6:]
                    else:
                        assert instruction in {
                            'parse-error', 'runtime-error', 'fragment',
                        }, (path, number, instruction)
                        expectation = instruction
                elif text == '```' + language:
                    start, body = number + 1, []
                elif text.startswith('```'):
                    expectation, setup = 'parse', None
            elif text == '```':
                examples.append(Example(path, start, '\n'.join(body),
                                        expectation, setup))
                start, expectation, setup = None, 'parse', None
            else:
                body.append(line)
        assert start is None, f'unclosed fence: {path}:{start}'
    return examples


SLIP = extract_examples('slip')
PYTHON = extract_examples('python')
JSON = extract_examples('json')
BASH = extract_examples('bash')
ALL = SLIP + PYTHON + JSON + BASH + extract_examples('text')


def documented(path, needle, occurrence=0):
    matches = [example for example in ALL
               if example.path == ROOT / path and needle in example.source]
    assert len(matches) > occurrence, f'missing example: {path}: {needle}'
    return matches[occurrence].source


def valid(source):
    try:
        parse(source)
    except SyntaxError:
        return False
    return True


def assertions():
    cases = []
    for example in SLIP:
        lines = example.source.splitlines()
        for index, line in enumerate(lines):
            if not line.lstrip().startswith('-- =>'):
                continue
            expected = line.lstrip()[5:].strip()
            assert expected, example.test_id
            continuation = index + 1
            while not valid(expected):
                assert continuation < len(lines), example.test_id
                following = lines[continuation].lstrip()
                assert following.startswith('--'), example.test_id
                expected += '\n' + following[2:].lstrip()
                continuation += 1
            cases.append((example, '\n'.join(lines[:index]), expected))
    count = sum(line.lstrip().startswith('-- =>') for path in DOCS
                for line in path.read_text().splitlines())
    assert len(cases) == count, 'every active result marker must execute'
    return cases


ASSERTIONS = assertions()


@pytest.fixture(scope='module')
def shared_runner():
    with ScriptRunner(background_io=False) as value:
        yield value


def prepare_assertion(example, tmp_path):
    assert example.setup in {
        None, 'math-module', 'three-file-module', 'item-host', 'tick',
    }, example.test_id
    if example.setup == 'math-module':
        (tmp_path / 'math.slip').write_text(documented(
            'docs/02 SLIP Programs.md', 'mul: fn {a, b} [a * b]',
        ))
    elif example.setup == 'three-file-module':
        (tmp_path / 'combat.slip').write_text(documented(
            'docs/02 SLIP Programs.md',
            'apply-damage: fn {state, target-id, amount}',
        ))
        (tmp_path / 'world.slip').write_text(documented(
            'docs/02 SLIP Programs.md', 'apply-damage: core-function',
        ))


def assert_equal(actual, expected):
    if isinstance(expected, float):
        assert actual == pytest.approx(expected)
    elif isinstance(expected, list):
        assert isinstance(actual, list) and len(actual) == len(expected)
        for left, right in zip(actual, expected):
            assert_equal(left, right)
    elif isinstance(expected, dict):
        assert isinstance(actual, dict) and actual.keys() == expected.keys()
        for key in expected:
            assert_equal(actual[key], expected[key])
    else:
        assert actual == expected


class TestDocumentationAssertions:
    @pytest.fixture(scope='class')
    def shared_runner(self):
        registry = {'id:item-1': {
            '__slip__': {'type': 'scope', 'prototype': 'Item'}, 'id': 'id:item-1',
        }}
        with ScriptRunner(host_data=registry.__getitem__, background_io=False) as value:
            yield value

    @pytest.mark.parametrize('case', ASSERTIONS,
                             ids=lambda case: case[0].test_id)
    def test_documentation_assertion(self, case, tmp_path, runner):
        example, source, expectation = case
        prepare_assertion(example, tmp_path)
        runner.source_dir = str(tmp_path)
        if example.setup == 'tick':
            source = documented('docs/02 SLIP Programs.md',
                                'amount: amount, hp: next') + '\n' + source
        result = runner.handle_script(source)
        assert result.status == 'ok', f'{example.test_id}: {result.error_message}'
        runner.scope = Scope(parent=runner.root_scope)
        expected = runner.handle_script(expectation)
        assert expected.status == 'ok', expected.error_message
        assert expected.side_effects == []
        assert_equal(result.value, expected.value)


@pytest.mark.parametrize('example', SLIP, ids=lambda value: value.test_id)
def test_documentation_example_parses_and_transforms(example):
    if example.expectation == 'parse-error':
        with pytest.raises(SyntaxError):
            parse(example.source)
    else:
        parse(example.source)


@pytest.mark.parametrize('example', PYTHON, ids=lambda value: value.test_id)
def test_documentation_python_example_parses(example):
    ast.parse(example.source, filename=example.test_id)


def write_command_module(tmp_path):
    (tmp_path / 'command-api.slip').write_text(documented(
        'docs/03 SLIP Advanced.md', 'take-method: fn {actor: Persona',
    ))


@pytest.mark.parametrize(
    'example', [e for e in PYTHON if e.expectation != 'fragment'],
    ids=lambda value: value.test_id,
)
def test_documentation_python_example_executes(example, tmp_path, monkeypatch):
    assert example.setup in {None, 'command-module'}
    namespace = {'__name__': '__main__'}
    if example.setup:
        write_command_module(tmp_path)
        monkeypatch.chdir(tmp_path)
    try:
        exec(compile(example.source, example.test_id, 'exec'), namespace)
        result = namespace.get('result')
        if hasattr(result, 'status'):
            assert result.status == 'ok', result.error_message
    finally:
        for value in namespace.values():
            if isinstance(value, ScriptRunner):
                value.close()
            elif isinstance(value, PublicModule):
                value.runner.close()


@pytest.mark.parametrize('example', JSON, ids=lambda value: value.test_id)
def test_documentation_json_example_parses(example):
    json.loads(example.source)


@pytest.mark.parametrize('example', BASH, ids=lambda value: value.test_id)
def test_documentation_bash_example_parses(example):
    result = subprocess.run(['bash', '-n'], input=example.source, text=True,
                            capture_output=True)
    assert result.returncode == 0, result.stderr


@pytest.mark.parametrize(
    'example', [e for e in SLIP if e.expectation == 'runtime-error'],
    ids=lambda value: value.test_id,
)
def test_documentation_runtime_error_example_fails(example, runner):
    result = runner.handle_script(example.source)
    assert result.status == 'err'
    if 'choose `ice`' in example.source:
        diagnostic = documented('docs/02 SLIP Programs.md', 'args: (path)')
        assert diagnostic in result.error_message


@pytest.mark.parametrize('path, needle, expected, setup, occurrence', [
    ('docs/01 SLIP Scripting.md', 'name: "Karl"\nhp: 120', 120, '', 0),
    ('docs/01 SLIP Scripting.md', 'result: 10 + (5 * 2)', 20, '', 0),
    ('docs/01 SLIP Scripting.md', 'a: 1; b: 2', 2, '', 0),
    ('docs/01 SLIP Scripting.md', "path: '/tmp/data.json'",
     '/tmp/data.json', '', 0),
    ('docs/01 SLIP Scripting.md', 'display-name: fn',
     'You take brass key.', '', 0),
    ('docs/01 SLIP Scripting.md', 'nums: #[ 10, 20, 30 ]',
     [10, 'Karl'], '', 0),
    ('docs/01 SLIP Scripting.md', 'add 10 20', 30, '', 0),
    ('docs/01 SLIP Scripting.md', 'add-ten 5', 15,
     'add-ten: fn {n} [n + 10]', 0),
    ('docs/01 SLIP Scripting.md', 'status: if [hp > 50]', 'Wounded', '', 0),
    ('docs/01 SLIP Scripting.md', 'while [i > 0]', 0, '', 0),
    ('docs/01 SLIP Scripting.md', 'wounded: players[.hp < 50]',
     ['Jaina'], '', 0),
    ('docs/01 SLIP Scripting.md', 'report: #{',
     {'count': 1, 'names': ['Jaina']}, '', 0),
    ('docs/05 SLIP Concurrency.md', 'Bank: resolver #{accounts:',
     [100, 30, True], '', 0),
    ('docs/05 SLIP Concurrency.md', 'Bank: resolver #{balances:',
     [[100, 90, 100, 50], 90, 60], '', 0),
    ('docs/05 SLIP Concurrency.md', 'attach: fn {this: Bank}', [2, 1], '', 0),
    ('docs/05 SLIP Concurrency.md', 'job: submit deposit', [110, 110], '', 0),
    ('docs/Appendix C - Design Philosophy.md', 'Combat: resolver #{ hp:',
     ['room.square', 90, True], '', 0),
    ('docs/03 SLIP Advanced.md', 'res: run [\n  x: 1', 3, '', 0),
    ('docs/03 SLIP Advanced.md', 'call add #[1, 2]', 3, '', 0),
    ('docs/03 SLIP Advanced.md', "p: to-path 'a.b'", True, '', 0),
    ('docs/03 SLIP Advanced.md', 'op: `add`', 5, '', 0),
    ('docs/Appendix A - StdLib Reference.md', 'type-of #[1, 2, 3]',
     [PathLiteral(SlipPath(['list'])), True, True], '', 0),
    ('docs/Appendix A - StdLib Reference.md', 'to-str u8#[65, 66, 67]',
     'ABC', '', 0),
    ('docs/Appendix A - StdLib Reference.md', 'from `json`',
     {'name': 'Karl', 'hp': 120}, '', 0),
    ('docs/Appendix A - StdLib Reference.md', 'call add #[1, 2]', 3, '', 0),
    ('docs/Appendix A - StdLib Reference.md', '#[ is-list #[]',
     [True, True, True], '', 0),
    ('docs/Appendix A - StdLib Reference.md', "join #['a', 'b', 'c']",
     'a, b, c', '', 0),
    ('docs/Appendix A - StdLib Reference.md', "split 'a,b,c'",
     ['a', 'b', 'c'], '', 0),
    ('docs/Appendix A - StdLib Reference.md', "replace 'foo bar foo'",
     'baz bar baz', '', 0),
    ('docs/Appendix A - StdLib Reference.md', '#[ range 3',
     [[0, 1, 2], [1, 2, 3], [1, 3]], '', 0),
    ('docs/Appendix A - StdLib Reference.md', 'map (fn {x} [ x + 1 ])',
     [2, 3, 4], '', 0),
    ('docs/Appendix A - StdLib Reference.md', 'u8#[65, 66, 67]',
     b'ABC', '', 1),
    ('docs/Appendix B - SLIP Style Guide.md', 'MAX-HP: 1000', 5, '', 0),
    ('docs/Appendix B - SLIP Style Guide.md', 'cond: true', 'yes', '', 0),
    ('docs/Appendix B - SLIP Style Guide.md', '-- This is a good comment.',
     10, '', 0),
    ('docs/Appendix B - SLIP Style Guide.md', 'result: 10 + 5 * 2', 20, '', 0),
])
def test_documentation_example_executes(
    path, needle, expected, setup, occurrence, runner,
):
    result = runner.handle_script(setup + '\n' + documented(
        path, needle, occurrence,
    ))
    assert result.status == 'ok', result.error_message
    assert result.value == expected


def test_readme_taste_and_for_effects(runner):
    result = runner.handle_script(documented(
        'README.md', 'Character: scope #{}',
    ))
    assert result.status == 'ok', result.error_message
    assert result.value == [25, 100]
    assert [effect['message'] for effect in result.side_effects] == [
        'Goblin takes 5 poison damage.',
        'The stone Golem is immune to poison!',
    ]
    result = runner.handle_script(documented('README.md', 'for {i} 0 5'))
    assert result.status == 'ok', result.error_message
    assert [e['message'] for e in result.side_effects] == [
        f'The number is {i}' for i in range(5)
    ]


def test_part_one_stdout_and_file_workflow(runner, tmp_path):
    result = runner.handle_script(documented(
        'docs/01 SLIP Scripting.md', 'name: "Karl"\nhp: 120',
    ))
    assert result.status == 'ok', result.error_message
    assert result.value == 120
    assert result.side_effects == [{'topics': ['stdout'],
                                   'message': 'Karl has 120 HP'}]
    (tmp_path / 'input.json').write_text(documented(
        'docs/01 SLIP Scripting.md', '{"players":',
    ))
    runner.source_dir = str(tmp_path)
    result = runner.handle_script(documented(
        'docs/01 SLIP Scripting.md', '-- Read JSON.',
    ))
    assert result.status == 'ok', result.error_message
    assert result.value == {'wounded-count': 1, 'names': ['Jaina']}
    assert json.loads((tmp_path / 'out.json').read_text()) == result.value
    result = runner.handle_script(documented(
        'docs/01 SLIP Scripting.md', 'first-name: file://input.json',
    ))
    assert result.status == 'ok', result.error_message
    assert result.value == 'Karl'


@pytest.mark.parametrize('status', [200, 503])
def test_roster_http_reads_match_file_shape(status, tmp_path):
    guide = 'docs/01 SLIP Scripting.md'
    url = 'http://api.example.com/players.json'
    roster = json.loads(documented(guide, '{"players":'))
    body = roster if status == 200 else {'message': 'Unavailable'}
    requests = []

    def serve(request):
        requests.append((request.method, str(request.url)))
        return httpx.Response(status, json=body, headers={'ETag': '"v2"'})

    output = tmp_path / 'out.json'
    output.write_text('{"names": ["previous"]}')
    with httpx.Client(transport=httpx.MockTransport(serve)) as client:
        with ScriptRunner(http_client=client, background_io=False) as runner:
            runner.source_dir = str(tmp_path)
            if status == 200:
                for needle, names in [('resp: ' + url + '\n', ['Karl', 'Jaina']),
                                      ('names: ' + url, ['Karl'])]:
                    read = runner.handle_script(documented(guide, needle))
                    assert read.status == 'ok', read.error_message
                    assert read.value == names

            saved = runner.handle_script(documented(guide, 'request: do [ ' + url))
            assert saved.status == 'ok', saved.error_message
            if status == 200:
                assert json.loads(output.read_text()) == {'names': ['Karl', 'Jaina']}
                assert saved.side_effects == []
            else:
                assert json.loads(output.read_text()) == {'names': ['previous']}
                assert '503' in saved.side_effects[0]['message']
                assert runner.handle_script('request.error.protocol-status').value == 503

            full = runner.handle_script(documented(guide, url + '#(response-mode:'))
            assert full.status == 'ok', full.error_message
            expected = ['Karl', 'Jaina'] if status == 200 else 'Request failed with HTTP status 503'
            assert [event['message'] for event in full.side_effects] == ['"v2"', expected]
    assert requests == [('GET', url)] * (4 if status == 200 else 2)


def test_advanced_xml_stock_read():
    def receive(request):
        assert request.method == 'GET'
        assert str(request.url) == 'https://example.test/stock'
        return httpx.Response(200, headers={'Content-Type': 'application/xml'},
                              text='<stock><sku>A7</sku></stock>')

    with httpx.Client(transport=httpx.MockTransport(receive)) as client:
        with ScriptRunner(http_client=client, background_io=False) as runner:
            result = runner.handle_script(documented(
                'docs/03 SLIP Advanced.md', 'reply.stock.sku',
            ))
    assert result.status == 'ok', result.error_message
    assert result.value == 'A7'


def test_advanced_order_post():
    requests = []

    def receive(request):
        requests.append(request)
        return httpx.Response(201, json={'order': 42})

    with httpx.Client(transport=httpx.MockTransport(receive)) as client:
        with ScriptRunner(http_client=client, background_io=False) as runner:
            result = runner.handle_script(documented(
                'docs/03 SLIP Advanced.md', 'post api #{sku:',
            ))
    assert result.status == 'ok', result.error_message
    assert result.value == {'order': 42}
    request, = requests
    assert request.method == 'POST'
    assert request.headers['content-type'] == 'application/json'
    assert json.loads(request.content) == {'sku': 'A7', 'quantity': 3}


def test_best_practices_plain_function_and_local_rebinding(runner, tmp_path):
    source = documented('docs/04 SLIP Best Practices.md',
                        'apply-damage: fn {state, target-id, amount}')
    call = ('\nstate: #{hp: #{p1: 100}}; '
            "out: apply-damage state 'p1' 10; #[state.hp.p1, out]")
    result = runner.handle_script(source + call)
    assert result.status == 'ok', result.error_message
    assert result.value == [90, 90]
    (tmp_path / 'combat.slip').write_text(source)
    runner.source_dir = str(tmp_path)
    source = documented('docs/04 SLIP Best Practices.md',
                        'better-combat: scope #{}')
    result = runner.handle_script(source + call.replace(
        'out: apply-damage', 'out: better-combat.apply-damage',
    ))
    assert result.status == 'ok', result.error_message
    assert result.value == [89, 89]


def test_documented_guarded_dispatch_uses_path_literal_kinds(runner):
    result = runner.handle_script('\n'.join([
        'state: #{hp: #{p1: 120}}',
        documented(
            'docs/02 SLIP Programs.md',
            'apply-damage: fn {state, target-id, amount, kind} [',
        ),
        documented('docs/02 SLIP Programs.md', 'kind = `physical`'),
        documented('docs/02 SLIP Programs.md',
                   'state |apply-damage "p1" 10 `physical`'),
        'state.hp.p1',
    ]))
    assert result.status == 'ok', result.error_message
    assert result.value == 90


def test_best_practices_dispatch_example(runner):
    result = runner.handle_script('\n'.join([
        'state: #{hp: #{p1: 120}}',
        documented('docs/04 SLIP Best Practices.md', 'kind = `fire`'),
        "state |apply-damage 'p1' 10 `fire`",
        'state.hp.p1',
    ]))
    assert result.status == 'ok', result.error_message
    assert result.value == 100


def test_best_practices_ref_and_cell_example(runner):
    result = runner.handle_script('\n'.join([
        'state: scope #{hp: #{p1: 40}}',
        documented('docs/04 SLIP Best Practices.md', 'p1-hp: ref `state.hp'),
        '#[p1-hp, p1-wounded?]',
    ]))
    assert result.status == 'ok', result.error_message
    assert result.value == [40, True]


def test_advanced_python_host_example():
    namespace = {}
    exec(documented('docs/03 SLIP Advanced.md',
                    'class CharacterHost(SLIPHost):'), namespace)
    assert namespace['result'].status == 'ok'
    assert namespace['result'].value == 77
    with ScriptRunner(host_object=namespace['host'], background_io=False) as r:
        r.root_scope['obj'] = namespace['host']
        result = r.handle_script(documented(
            'docs/03 SLIP Advanced.md', 'obj.hp: 80',
        ))
        assert result.status == 'ok', result.error_message
        assert result.value == 80
        result = r.handle_script(documented(
            'docs/03 SLIP Advanced.md', 'take-damage 3',
        ))
        assert result.status == 'ok', result.error_message
        assert namespace['host']._data['hp'] == 77


def test_advanced_public_module_example(runner, tmp_path):
    (tmp_path / 'command-api.slip').write_text(documented(
        'docs/03 SLIP Advanced.md', '-- command-api.slip',
    ))
    (tmp_path / 'movement.slip').write_text('''
        take: fn {actor-id, object-id} [object-id]
        put: fn {actor-id, object-id, relation, target-id} [target-id]
        internal-helper: fn {} [none]
    ''')
    (tmp_path / 'combat.slip').write_text(
        'attack: fn {actor-id, target-id} [target-id]',
    )
    runner.source_dir = str(tmp_path)
    commands = runner.import_public_module('file://command-api.slip')
    assert set(commands.public_names()) == {'take', 'put', 'attack'}
    assert 'internal-helper' not in commands.public_names()


def test_advanced_host_data_examples():
    registry = {'id:player-1': {
        '__slip__': {'type': 'scope', 'prototype': 'Character'},
        'name': 'Karl', 'location': 'room-1',
    }}
    with ScriptRunner(host_data=registry.__getitem__,
                      background_io=False) as r:
        for needle, expected in [("raw: host-data 'id:player-1'", 'room-1'),
                                 ('obj: as-slip', None),
                                 ('describe: fn {x: Character}', 'typed')]:
            result = r.handle_script(documented(
                'docs/03 SLIP Advanced.md', needle,
            ))
            assert result.status == 'ok', result.error_message
            if expected is None:
                assert result.value['name'] == 'Karl'
            else:
                assert result.value == expected


def test_advanced_file_backed_code_template(runner, tmp_path):
    (tmp_path / 'mod.slip').write_text(documented(
        'docs/03 SLIP Advanced.md', 'x: (inject module-x)',
    ))
    runner.source_dir = str(tmp_path)
    result = runner.handle_script(documented(
        'docs/03 SLIP Advanced.md', 'module-x: 5',
    ))
    assert result.status == 'ok', result.error_message
    assert result.value == 32
