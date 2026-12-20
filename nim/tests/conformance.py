"""Opt-in pytest plugin for executing shared ScriptRunner assertions in Nim."""

from collections import UserDict
from concurrent.futures import Future
import inspect
import json
import os
from pathlib import Path
import re
import select
import signal
import subprocess
import sys

import httpx
import pytest

from slip import ScriptRunner, SLIPHost
from slip.slip_core import Failure, IString
from slip.slip_embedding import ExecutionResult
from slip.slip_syntax import parse, to_path
from .jobs_checks import endpoint


def pytest_collection_modifyitems(config, items):
    if 'SLIP_NIM_SHARED' not in os.environ:
        return
    from nim.tools.conformance import route
    shared, separate = [], []
    for item in items:
        (shared if route(item.nodeid)[0] == 'shared' else separate).append(item)
    config.hook.pytest_deselected(items=separate)
    items[:] = shared


def decode(value, functions):
    if not isinstance(value, list):
        return value
    tag, data = value
    if tag == 'dict':
        return {decode(key, functions): decode(item, functions) for key, item in data}
    if tag == 'list':
        return [decode(item, functions) for item in data]
    if tag in ('function', 'frame'):
        return functions.setdefault(data, object())
    if tag == 'opaque':
        return functions[data]
    if tag == 'code':
        return parse(data)[0][0]
    return {'path': to_path, 'bytes': bytes, 'i-string': IString}[tag](data)


def environment():
    return os.getcwd(), {k: v for k, v in os.environ.items() if k != 'PYTEST_CURRENT_TEST'}


def stop(process):
    process.stdin.close()
    process.stdout.close()
    if process.wait(timeout=10):
        raise RuntimeError('Probe failed', process.returncode)


idle = None
baseline = None
reuse = False


@pytest.fixture(scope='session')
def probe_session():
    global baseline, idle
    baseline = environment()
    yield
    if idle is not None:
        stop(idle)
        idle = None


class NativeRunner:
    source_dir = ''

    def __init__(self, host_object=None, host_data=None, *, background_io=True, http_client=None,
                 callables=False, no_parser=False):
        setup = {'background': background_io, 'noParser': no_parser,
                 'borrowed': http_client is not None}
        if callables:
            setup['callables'] = True
        self.inputs = {}
        self.servers = {}
        self.client = http_client
        if http_client is not None and not (
                isinstance(http_client, httpx.Client) and
                isinstance(http_client._transport, httpx.MockTransport)):
            raise NotImplementedError('Native client registration check required')
        if host_data is not None:
            setup['loader'] = self.input(host_data, 'host-data')
        global idle
        self.reusable = reuse and not no_parser and environment() == baseline
        self.closed = False
        setup['reuse'] = self.reusable
        line = json.dumps(setup)
        self.process = idle if self.reusable else None
        if self.process is not None:
            idle = None
        else:
            self.process = subprocess.Popen(
                [os.environ['SLIP_NIM_PROBE']], text=True,
                stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            )
        runners.append(self)
        print(line, file=self.process.stdin, flush=True)
        self.functions = {}
        self.root_scope = Bindings(self, root=True)
        self.scope = Bindings(self, root=False)
        if host_object is not None:
            for name, method in inspect.getmembers(type(host_object)):
                if getattr(method, '_slip_api_method', False):
                    self.root_scope[name.replace('_', '-')] = getattr(host_object, name)

    def input(self, value, name=''):
        """Transfer plain host inputs once; identity assertions run in Nim."""
        if value is None or type(value) in (str, int, bool, float):
            return value
        key = id(value)
        if key in self.inputs:
            return ['ref', key]
        self.inputs[key] = value
        if type(value) is dict:
            return ['dict', key, [[self.input(k), self.input(v)] for k, v in value.items()]]
        if type(value) is list:
            return ['list', key, [self.input(v) for v in value]]
        if isinstance(value, (bytes, bytearray)):
            return ['bytes', key, list(value)]
        if isinstance(value, (SLIPHost, UserDict)):
            def access(operation, field, *values):
                if operation == 'read':
                    return value[field]
                if operation == 'contains':
                    return field in value
                if operation == 'write':
                    value[field], = values
                else:
                    assert operation == 'delete'
                    del value[field]
            self.inputs[key] = access
            return ['host', key]
        if inspect.isawaitable(value):
            self.functions[key] = value
            return ['opaque', key]
        if inspect.iscoroutinefunction(value):
            raise NotImplementedError('Async registration needs a native type check')
        if inspect.isroutine(value):
            if name == 'host-data':
                return ['callback', key, name, 1, 1]
            params = inspect.signature(value).parameters.values()
            fixed = [p for p in params if p.kind in (p.POSITIONAL_ONLY, p.POSITIONAL_OR_KEYWORD)]
            minimum = sum(p.default is p.empty for p in fixed)
            maximum = sys.maxsize if any(p.kind == p.VAR_POSITIONAL for p in params) else len(fixed)
            return ['callback', key, name, minimum, maximum]
        raise NotImplementedError(f'Native assertion required for {type(value)}')

    def request(self, **request):
        if self.closed:
            raise ValueError('Closed native runner')
        print(json.dumps(request), file=self.process.stdin, flush=True)
        while True:
            if not select.select([self.process.stdout], [], [], 10)[0]:
                self.process.kill()
                raise TimeoutError(request)
            answer = json.loads(self.process.stdout.readline())
            if not isinstance(answer, dict) or 'callback' not in answer:
                break
            callback = self.inputs[answer['callback']]
            args = [decode(v, self.functions) for v in answer['args']]
            try:
                reply = {'result': self.input(callback(*args))}
            except Exception as exc:
                print(json.dumps({'exception': str(exc)}), file=self.process.stdin, flush=True)
                if isinstance(exc, (NotImplementedError, AssertionError)):
                    raise
                continue
            print(json.dumps(reply), file=self.process.stdin, flush=True)
        if 'bind' not in request:
            calls.append(request)
        if 'transport' in answer:
            if 'Runner-owned async client' in answer['transport']:
                raise TypeError(answer['transport'])
            raise ValueError(answer['transport'])
        return answer

    def local_url(self, match):
        """Serve the reference mock through a real socket for the native client."""
        origin = match.group()
        if origin not in self.servers:
            def respond(request):
                try:
                    response = self.client.request(
                        request.command, origin + request.path, content=request.body,
                        headers=dict(request.headers),
                    )
                except httpx.TransportError:
                    return None
                body = response.content
                if request.path.endswith('.slip'):
                    body = body.replace(origin.encode(), url.encode())
                headers = dict(response.headers)
                headers.pop('content-length', None)
                return response.status_code, headers, body

            server = endpoint(respond)
            url = server.__enter__()
            self.servers[origin] = server, url
        return self.servers[origin][1]

    def handle_script(self, source, *, source_path=None):
        if self.client is not None:
            source = re.sub(r'https?://[\w.:-]+', self.local_url, source)
        return self.execute(source=source, path=str(source_path or ''))

    def handle_file(self, path):
        return self.execute(source='', file=str(path))

    def submit(self, target, args=None):
        if not isinstance(target, str):
            raise NotImplementedError('Use native operation assertions')
        answer = self.request(source='', submit=target, args=args)
        return NativeJob(self, answer['job'])

    def execute(self, **operation):
        response = self.request(directory=str(self.source_dir or ''), **operation)
        return self.result(response)

    def import_public_module(self, locator):
        answer = self.request(source='', directory=str(self.source_dir or ''),
                              **{'import': locator})
        return Module(self, answer['module'])

    def result(self, response):
        if 'job' in response:
            response['value'] = NativeJob(self, response.pop('job'))
        return ExecutionResult(**{
            key: [decode(v, self.functions) for v in value] if key == 'side_effects'
            else decode(value, self.functions)
            for key, value in response.items()
        })

    def close(self):
        global idle
        if self.closed:
            return
        self.closed = True
        for server, _ in self.servers.values():
            server.__exit__(None, None, None)
        self.servers.clear()
        if self.reusable:
            try:
                print('{"closeSession":true}', file=self.process.stdin, flush=True)
                if not select.select([self.process.stdout], [], [], 10)[0]:
                    raise TimeoutError('Closing native session')
                assert json.loads(self.process.stdout.readline()) == {'closed': True}
            except BaseException:
                self.process.kill()
                self.process.wait()
                raise
            if idle is None:
                idle = self.process
                return
        stop(self.process)

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()


class NativeJob(Future):
    def __init__(self, runner, index):
        super().__init__()
        self.runner = runner
        self.index = index

    def done(self):
        return self.runner.request(source='', job=self.index, action='done')['done']

    def cancel(self):
        return self.runner.request(source='', job=self.index, action='cancel')['cancelled']

    def result(self, timeout=None):
        answer = self.runner.request(source='', job=self.index, action='result',
                                     ms=int(1000 * (9 if timeout is None else timeout)))
        if 'timeout' in answer:
            raise TimeoutError('I/O job is not complete')
        if 'failure' in answer:
            raise Failure(decode(answer['failure'], self.runner.functions))
        return decode(answer['value'], self.runner.functions)


class Module:
    def __init__(self, runner, index):
        self.runner = runner
        self.index = index

    def request(self, operation, source='', command=None, host=None, params=()):
        return self.runner.request(module=self.index, operation=operation,
                                   source=source, command=command, host=host,
                                   params=sorted(params))

    def public_names(self):
        return self.request('names')

    def json_schema(self, host_parameters=()):
        return self.request('schema', params=host_parameters)

    def commands_schema(self, host_parameters=()):
        return self.request('schemas', params=host_parameters)

    def validate_json_command(self, command, host_parameters=()):
        self.request('validate', command=command, params=host_parameters)

    def json_command_from_source(self, source, host_parameters=()):
        return self.request('convert', source, params=host_parameters)

    def run_json_command(self, command, host_arguments=None):
        return self.runner.result(self.request('run', command=command, host=host_arguments))

    def run_json_commands(self, commands, host_arguments=None):
        return [self.runner.result(r) for r in
                self.request('batch', command=commands, host=host_arguments)]


class Bindings:
    """Only plain input data. Host identity and mutation require native checks."""

    def __init__(self, runner, *, root):
        self.runner = runner
        self.root = root
        self.bindings = LocalNames(self)

    def __getitem__(self, name):
        answer = self.runner.request(source='', lookup=name, root=self.root)
        if 'missing' in answer:
            raise KeyError(name)
        return decode(answer['value'], self.runner.functions)

    def __contains__(self, name):
        return 'missing' not in self.runner.request(source='', lookup=name, root=self.root)

    def __setitem__(self, name, value):
        assert self.runner.request(source='', bind=name, root=self.root,
                                   value=self.runner.input(value, name))['bound']


class LocalNames:
    def __init__(self, frame):
        self.frame = frame

    def __contains__(self, name):
        return self.frame.runner.request(source='', lookup=name, local=True,
                                         root=self.frame.root)['present']


def check_parse(source):
    with NativeRunner(background_io=False) as runner:
        answer = runner.request(source=source, parse=True)
        if 'syntax' in answer:
            raise SyntaxError(answer['syntax'])
        assert answer['parsed']


runners = []
calls = []

CALLABLE_CASES = {
    'test_optional_arguments_use_declared_defaults',
    'test_zero_argument_functions_are_passed_without_invocation',
    'test_expression_heads_and_explicit_groups_invoke_once',
    'test_completed_groups_keep_callable_results_without_another_call',
    'test_bare_callable_pipeline_inputs_retain_identity_at_every_arity',
    'test_explicit_calls_and_prefix_arguments_pipe_the_result_once',
    'test_missing_arguments_at_call_heads_are_errors',
    'test_pipe_requires_a_left_input',
    'test_lazy_forms_do_not_consume_a_pipe_as_an_operand',
}


def check_callable(test, args):
    source = args['source']
    with NativeRunner(background_io=False, callables=True) as runner:
        answer = runner.handle_script(source)
        if test == 'test_pipe_requires_a_left_input':
            assert answer.status == 'err' and 'left input' in answer.error_message
            return
        if test in {'test_missing_arguments_at_call_heads_are_errors',
                    'test_lazy_forms_do_not_consume_a_pipe_as_an_operand'}:
            assert answer.status == 'err'
            assert any(s in answer.error_message for s in ('Missing', 'requires'))
            return
        assert answer.status == 'ok', answer.error_message
        calls = []
        if test == 'test_optional_arguments_use_declared_defaults':
            assert answer.value == args['expected']
        elif test == 'test_completed_groups_keep_callable_results_without_another_call':
            value = answer.value
            if isinstance(value, list):
                value, = value
            assert value is runner.root_scope['zero']
            calls = ['make']
        elif test == 'test_expression_heads_and_explicit_groups_invoke_once':
            assert answer.value == 7
            calls = ['time']
        elif test == 'test_explicit_calls_and_prefix_arguments_pipe_the_result_once':
            assert answer.value == 7
            if source != '1 + 6 |keep':
                calls = ['one' if source.startswith('one ') else 'zero']
        else:
            assert answer.value is runner.root_scope[args.get('name', 'time')]
        assert answer.side_effects == [
            {'topics': ['calls'], 'message': name} for name in calls
        ]


def check_cli(name, directory):
    binary = Path(os.environ['SLIP_NIM_PROBE']).with_name('slip')
    if name.startswith('test_repl_'):
        import pty
        marker = directory / 'closed'
        master, slave = pty.openpty()
        try:
            with subprocess.Popen([binary], cwd=directory, stdin=slave, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, env=dict(os.environ, SLIP_CLOSED=str(marker))) as process:
                calls.append(name)
                try:
                    assert select.select([process.stdout], [], [], 10)[0]
                    assert process.stdout.readline() == b'SLIP REPL\n'
                    assert process.stdout.readline() == b"Type 'exit' or press Ctrl+D to quit.\n"
                    if name == 'test_repl_interrupt_closes_owned_resources':
                        process.send_signal(signal.SIGINT)
                    else:
                        os.write(master, {
                            'test_repl_exit_immediately': b'exit\n',
                            'test_repl_eof_quits_and_closes_owned_resources': b'\x04',
                            'test_repl_prints_side_effects_and_values':
                                b'emit "stdout" "hello from slip"\nx: 1\nx + 2\nexit\n',
                            'test_repl_errors_print_to_stderr_once_and_allow_next_input':
                                b'add 1 "a"\n1 + 2\nexit\n',
                        }[name])
                    out, err = process.communicate(timeout=10)
                finally:
                    if process.poll() is None:
                        process.kill()
        finally:
            os.close(master)
            os.close(slave)
        assert process.returncode == (130 if 'interrupt' in name else 0), err
        assert marker.read_text() == 'closed' and b'Exiting.' in out
        if 'errors' in name:
            assert err.count(b'TypeError:') == 1 and b'SLIP stacktrace:' in err
            assert b'3\n' in out
        else:
            assert not err
            if 'prints' in name:
                assert b'hello from slip' in out and b'3\n' in out
        return
    path = directory / 'script.slip'
    (directory / 'data.json').write_text('{"answer":42}')
    source, status, expected = {
        'test_script_file_uses_its_directory_and_reports_stderr':
            ("stderr 'note'; data: file://data.json; data.answer", 0, '42\n'),
        'test_script_error_retains_file_location_and_prior_effects':
            ("print 'before'; stderr 'note'; 1 / 0", 1, 'before\n'),
        'test_function_results_are_displayed_without_calling':
            ('make: fn {} [fn {} [7]]; (make)', 0, '<function>\n'),
        'test_missing_script_does_not_construct_a_runner': (None, 1, ''),
    }[name]
    if source:
        path.write_text(source)
    cache = directory / 'cache'
    result = subprocess.run([binary, path], text=True, capture_output=True, timeout=10,
                            env=dict(os.environ, SLIP_CACHE_DIR=str(cache)))
    calls.append(name)
    assert result.returncode == status and result.stdout == expected, result
    if not source:
        assert str(path) in result.stderr and not cache.exists()
    elif status:
        assert result.stderr.startswith('note\n') and result.stderr.count('ZeroDivisionError:') == 1
        assert str(path) in result.stderr and '^' in result.stderr
    else:
        assert result.stderr == ('note\n' if 'stderr' in name else '')


@pytest.hookimpl(tryfirst=True)
def pytest_pyfunc_call(pyfuncitem):
    name = pyfuncitem.originalname
    args = pyfuncitem.funcargs
    if name == 'test_public_module_schemas_discovery_and_marker_isolation':
        from jsonschema import Draft202012Validator, ValidationError
        commands = args['commands']
        assert commands.public_names() == ['put', 'take']
        markers = commands.request('markers', 'take')
        assert markers['export'] is True and not markers['original']
        schema = commands.json_schema(host_parameters={'actor'})
        Draft202012Validator.check_schema(schema)
        assert 'actor' not in json.dumps(schema)
        assert len(schema['anyOf'][0]['properties']['arguments']['anyOf']) == 2
        validator = Draft202012Validator(schema)
        validator.validate({'function': 'take', 'arguments': {'object': 'key'}})
        with pytest.raises(ValidationError):
            validator.validate({'function': 'take', 'arguments': {'object': 'key', 'extra': 1}})
        return True
    if name == 'test_native_prototype_parameters_require_host_binding':
        from jsonschema import Draft202012Validator
        path = args['tmp_path'] / 'api.slip'
        path.write_text('Item: scope #{}\ntake: fn {request-id, object: Item} '
                        '[#[request-id, object.name]] |public')
        with NativeRunner() as runner:
            module = runner.import_public_module('file://' + str(path))
            with pytest.raises(ValueError, match='no JSON-compatible signatures'):
                module.json_schema()
            command = {'function': 'take', 'arguments': {}}
            schema = module.json_schema(host_parameters={'request-id', 'object'})
            Draft202012Validator(schema).validate(command)
            answer = module.request('prototype', 'Item', command,
                                    {'request-id': 'request-1', 'object': {'name': 'Brass Key'}})
            result = runner.result(answer)
            assert result.status == 'ok', result.error_message
            assert result.value == ['request-1', 'Brass Key']
        return True
    if name == 'test_public_import_uses_persistent_code_cache':
        directory = args['tmp_path']
        args['monkeypatch'].setenv('SLIP_CACHE_DIR', str(directory / 'cache'))
        path = directory / 'commands.slip'
        path.write_text('answer: fn {n: `int`} [n + 1] |public\n')
        for cached in (False, True):
            with NativeRunner(no_parser=cached) as runner:
                commands = runner.import_public_module('file://' + str(path))
                result = commands.run_json_command({'function': 'answer', 'arguments': {'n': 41}})
                assert result.status == 'ok', result.error_message
                assert result.value == 42
            assert len(list((directory / 'cache').rglob('artifacts/*.json'))) == 2
        return True
    if pyfuncitem.path.stem == 'test_repl':
        check_cli(name, pyfuncitem._request.getfixturevalue('tmp_path'))
        return True
    if name == 'test_empty_streams_and_symbolic_source_round_trip':
        source = args['kind'] + '#[]'
        with NativeRunner(background_io=False) as runner:
            check = runner.request(source=source, roundTrip=True)
            assert check['code'] and check['equal'] and check['unbound']
            answer = runner.handle_script(source)
            assert answer.status == 'ok' and answer.value == b''
        return True
    if name in {'test_handle_file_reuses_disk_code_and_binds_each_fresh_process',
                'test_fresh_process_constructs_runner_from_cached_stdlib_without_parser'}:
        public = name.startswith('test_fresh_process')
        path = args['tmp_path'] / 'preload.slip'
        path.write_text('read: fn {} [host-number]' + (' |public' if public else '') + '\n')
        for value in (11, 29):
            with NativeRunner(background_io=False, no_parser=value == 29) as runner:
                runner.root_scope['host-number'] = lambda: value
                assert runner.request(source='', library=True)['path'] == '<stdlib>'
                if public:
                    module = runner.import_public_module('file://' + str(path))
                    result = module.run_json_command(
                        {'function': 'read', 'arguments': {}}, host_arguments={})
                    assert result.status == 'ok', result.error_message
                    assert result.value == value
                else:
                    loaded = runner.handle_file(path)
                    assert loaded.status == 'ok', loaded.error_message
                    assert runner.request(source='', invoke='read')['value'] == value
        return True
    if name == 'test_runners_receive_isolated_unbound_standard_library_code':
        with NativeRunner(background_io=False) as first:
            original = first.request(source='', library=True, clear=True)
        assert original['path'] == '<stdlib>' and original['unbound'] and original['source']
        with NativeRunner(background_io=False, no_parser=True) as second:
            assert second.request(source='', library=True) == original
        return True
    if name == 'test_http_payload_headers_params_and_timeout':
        # The HTTP client timeout is not a wire header. Inspect native request
        # preparation for it, and observe the payload and headers on the wire.
        requests = []

        def respond(request):
            requests.append(request)
            return httpx.Response(200, text='accepted')

        mime = args['content_type']
        with httpx.Client(transport=httpx.MockTransport(respond)) as client:
            with NativeRunner(http_client=client) as runner:
                prepared = runner.request(source='https://api/items',
                                          httpOptions={'timeout': 1.5})
                assert prepared['timeout'] == 1500
                answer = runner.handle_script(f"""
                    data: #{{root: #{{name: "Karl"}}}}
                    https://api/items#(content-type: '{mime}';
                        headers: #{{'X-Test': 'one'}};
                        params: #{{page: 2}}; timeout: 1.5)<- data
                """)
                assert answer.status == 'ok', answer.error_message
        request, = requests
        assert request.headers['content-type'] == mime
        assert request.headers['x-test'] == 'one'
        assert request.url.params['page'] == '2'
        assert args['decode'](request.content.decode()) == {'root': {'name': 'Karl'}}
        return True
    if name == 'test_identity_paths_are_read_only':
        with NativeRunner(background_io=False) as runner:
            runner.root_scope['obj'] = {'n': 1}
            answer = runner.handle_script(args['source'])
            assert answer.status == 'err' and 'read-only' in answer.error_message
            assert runner.root_scope['obj'] == {'n': 1}
        return True
    if name == 'test_task_and_sleep_are_explicitly_deferred':
        with NativeRunner(background_io=False) as runner:
            answer = runner.handle_script(args['source'])
        assert answer.status == 'err' and 'unsupported' in answer.error_message
        assert 'synchronous' in answer.error_message
        assert answer.side_effects == [{'topics': ['stderr'], 'message': answer.error_message}]
        return True
    if name == 'test_random_streams_are_runner_local':
        with NativeRunner() as first, NativeRunner() as second:
            expected = first.handle_script('seed-random 42; random')
            assert expected.status == 'ok'
            assert first.handle_script('seed-random 42').status == 'ok'
            assert second.handle_script('seed-random 99; random; random').status == 'ok'
            assert first.handle_script('random').value == expected.value
        return True
    if name == 'test_call_without_an_argument_list_invokes_its_target':
        seen = []
        with NativeRunner(background_io=False) as runner:
            runner.root_scope['zero'] = lambda: seen.append('zero') or 42
            answer = runner.handle_script('call ' + args['target'])
            assert answer.status == 'ok' and answer.value == 42 and seen == ['zero']
        return True
    if name in CALLABLE_CASES:
        check_callable(name, args)
        return True
    if name in {'test_symbolic_source_round_trip',
                'test_remaining_symbolic_source_round_trip'}:
        with NativeRunner(background_io=False) as runner:
            check = runner.request(source=args['source'], roundTrip=True)
        assert check['code'] and check['equal'] and check['stable'] and check['unbound'], check
        return True
    if name == 'test_addition_spellings_share_operands_without_mutation':
        with NativeRunner(background_io=False) as runner:
            check = runner.request(source=args['source'], addition=True,
                                   left=args['left'], right=args['right'])
        assert check == {'value': args['expected'], 'left': args['left'],
                         'right': args['right'], 'fresh': True}
        return True
    # These tests call the Python core with a fresh library scope rather
    # than ScriptRunner. Use their live parametrizations and expectations.
    if pyfuncitem.originalname in {
            'test_documented_library', 'test_documented_metaprogramming',
            'test_documented_script', 'test_group_and_pipe_boundaries',
            'test_public_contracts'}:
        with NativeRunner(background_io=False) as runner:
            answer = runner.handle_script(pyfuncitem.funcargs['source'])
        assert answer.status == 'ok', answer.error_message
        assert answer.value == pyfuncitem.funcargs['expected']
        assert answer.side_effects == []
        return True
    grammar = {
        'test_parser': (0, False),
        'test_root_comment_and_sig_integration': (0, False),
        'test_parser_slices': (0, False),
        'test_parser_placeholder': (0, True),
        'test_parser_paths': (1, True),
        'test_parser_sig': (2, True),
    }.get(pyfuncitem.path.stem)
    if grammar and 'parser' in pyfuncitem.funcargs:
        class Parser:
            def parse(self, source, start_rule=''):
                with NativeRunner(background_io=False) as runner:
                    return runner.request(source=source, start=start_rule,
                                          grammar=grammar[0], placeholder=grammar[1])
        pyfuncitem.funcargs['parser'] = Parser()


@pytest.fixture(autouse=True)
def native_boundary(request, monkeypatch, probe_session):
    global reuse
    reuse = not any(word in request.node.nodeid for word in
                    ('cache', 'process', 'shutdown', 'close', 'test_repl', 'test_cli'))
    runners.clear()
    calls.clear()
    for module in (request.module, sys.modules.get('tests.conftest'),
                   sys.modules.get('conftest')):
        if getattr(module, 'ScriptRunner', None) is ScriptRunner:
            monkeypatch.setattr(module, 'ScriptRunner', NativeRunner)
    if request.node.name.startswith('test_documentation_example_parses_and_transforms['):
        monkeypatch.setattr(request.module, 'parse', check_parse)
    if request.node.name.startswith('test_documentation_python_example_executes['):
        monkeypatch.setattr(sys.modules['slip'], 'ScriptRunner', NativeRunner)
        monkeypatch.setattr(request.module, 'PublicModule', Module)
    yield
    for runner in runners:
        runner.close()


@pytest.hookimpl(hookwrapper=True)
def pytest_runtest_makereport(item, call):
    report = (yield).get_result()
    if report.when == 'call' or not report.passed:
        item.native_outcome = report.outcome


@pytest.hookimpl(hookwrapper=True)
def pytest_runtest_protocol(item):
    calls.clear()
    yield
    with Path(os.environ['SLIP_NIM_LOG']).open('a') as stream:
        print(json.dumps([item.nodeid, len(calls), getattr(item, 'native_outcome', 'missing')]),
              file=stream)
