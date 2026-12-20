"""Real socket checks through the relocated native interpreter."""

import json
from pathlib import Path
import socket
import shutil
import subprocess
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest

from cli_checks import execute

ROOT = Path(__file__).resolve().parents[2]


@pytest.fixture
def server():
    calls = []

    class Handler(BaseHTTPRequestHandler):
        protocol_version = 'HTTP/1.1'

        def log_message(self, *args):
            pass

        def respond(self):
            body = self.rfile.read(int(self.headers.get('Content-Length', 0)))
            headers = {name.lower(): value
                       for name, value in self.headers.items()}
            calls.append((self.command, self.path, body,
                          headers, self.client_address))
            path = self.path.split('?')[0]
            if path == '/retry' and len(calls) < 3:
                self.connection.shutdown(socket.SHUT_RDWR)
                self.connection.close()
                return
            status, content_type = 200, 'application/json'
            if path == '/players':
                name = 'A' if len(calls) == 1 else 'B'
                payload = json.dumps([{'name': name, 'hp': 10}]).encode()
            elif path == '/module.slip':
                content_type = 'text/plain'
                payload = b'value: 7; read: fn {} [https-placeholder]'
                address = f'http://127.0.0.1:{self.server.server_port}'
                payload = payload.replace(b'https-placeholder',
                                          (address + '/ping').encode())
            elif path == '/redirect':
                status, payload = 302, b''
            elif path == '/missing':
                status, payload = 404, b'{"message":"missing"}'
            elif path == '/yaml':
                content_type = 'application/yaml'
                payload = b'name: on\nenabled: false\n'
            elif path == '/toml':
                content_type = 'application/toml'
                payload = b'name = "on"\nenabled = false\n'
            elif path == '/xml':
                content_type = 'application/xml'
                payload = b'<root><name>Karl</name></root>'
            elif path == '/cdata':
                content_type = 'application/xml'
                payload = b'<root><![CDATA[Karl & Ada]]></root>'
            elif path == '/latin':
                content_type = 'text/plain; charset=iso-8859-1'
                payload = b'caf\xe9'
            elif path == '/sniff':
                content_type, payload = 'text/plain', b'{"sniffed":7}'
            elif path == '/yaml-fallback':
                payload = b'{name: on}'
            elif path == '/broken':
                payload = b'{'
            elif path in ('/ping', '/retry'):
                content_type, payload = 'text/plain', b'pong'
            else:
                payload = json.dumps({'method': self.command}).encode()
            self.send_response(status)
            self.send_header('Content-Type', content_type)
            self.send_header('X-Test', 'one')
            if status == 302:
                self.send_header('Location', '/ping')
            self.send_header('Content-Length', str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        do_GET = do_PUT = do_POST = do_DELETE = respond

    server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        yield f'http://127.0.0.1:{server.server_port}', calls
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=5)


def run_value(slip, tmp_path, source):
    result = execute(slip, ['-'], tmp_path,
                     source + '; print (to `json` result); none')
    assert result.returncode == 0, result.stderr
    assert result.stderr == ''
    return json.loads(result.stdout)


def test_live_queries_and_bind_time_io(slip, tmp_path, server):
    url, calls = server
    source = f'names: fn {{limit}} [{url}/players[.hp < limit].name]; none'
    result = execute(slip, ['-'], tmp_path, source)
    assert result.returncode == 0 and calls == []
    assert run_value(slip, tmp_path, f'''
        names: fn {{limit}} [{url}/players[.hp < limit].name]
        result: #[names 50, names 50]
    ''') == [['A'], ['B']]
    assert len(calls) == 2
    assert calls[0][4] == calls[1][4]


def test_verbs_handles_and_binary_payloads(slip, tmp_path, server):
    url, calls = server
    assert run_value(slip, tmp_path, f'''
        api: resource `{url}/items#(content-type: 'application/json')`
        a: put api #{{name: 'one'}}
        b: api |post #{{name: 'two'}}
        c: {url}/direct<- 'three'
        d: {url}/direct: 'four'
        e: del api
        f: ~{url}/direct
        {url}/bytes<- u8#[0, 255]
        result: #[a.method, b.method, c.method, d, e.method, f.method]
    ''') == ['PUT', 'POST', 'POST', 'four', 'DELETE', 'DELETE']
    assert [call[0] for call in calls] == [
        'PUT', 'POST', 'POST', 'PUT', 'DELETE', 'DELETE', 'POST',
    ]
    assert json.loads(calls[0][2]) == {'name': 'one'}
    assert calls[-1][2] == b'\0\xff'


def test_protocol_failures_and_full_response_envelopes(slip, tmp_path, server):
    url, calls = server
    assert run_value(slip, tmp_path, f'''
        failed: do [emit 'audit' 'before'; {url}/missing]
        full: {url}/missing#(response-mode: `full`)
        result: #[failed.status = err, failed.error.kind = `protocol`,
            failed.error.code = `http-error`, failed.error.protocol = `http`,
            failed.error.protocol-status, failed.error.data,
            len failed.effects,
            full.status, full.value, full.meta.headers['x-test']]
    ''') == [True, True, True, True, 404, {'message': 'missing'}, 1,
             404, {'message': 'missing'}, 'one']
    assert len(calls) == 2


@pytest.mark.parametrize('options', [
    'response-mode: `lite`', "response-mode: 'none'",
    'full: true', 'lite: false',
])
def test_invalid_modes_fail_before_request(slip, tmp_path, server, options):
    url, calls = server
    assert run_value(slip, tmp_path, f'''
        out: do [{url}/items#({options})]
        result: out.status = err
    ''') is True
    assert calls == []


@pytest.mark.parametrize(('path', 'expected'), [
    ('yaml', {'name': 'on', 'enabled': False}),
    ('toml', {'name': 'on', 'enabled': False}),
    ('xml', {'root': {'name': 'Karl'}}),
    ('cdata', {'root': 'Karl & Ada'}),
    ('latin', 'café'), ('sniff', {'sniffed': 7}),
    ('yaml-fallback', {'name': 'on'}), ('broken', '{'),
])
def test_wire_decoding_policy(slip, tmp_path, server, path, expected):
    url, _ = server
    assert run_value(slip, tmp_path, f'result: {url}/{path}') == expected


def test_request_options_and_payload(slip, tmp_path, server):
    url, calls = server
    assert run_value(slip, tmp_path, f'''
        data: #{{root: #{{name: 'Karl'}}}}
        result: {url}/echo#(content-type: 'application/json';
            headers: #{{'X-Load': 'one'}};
            params: #{{page: 2}}; timeout: 1.5)<- data
    ''') == {'method': 'POST'}
    method, path, body, headers, _ = calls[0]
    assert method == 'POST' and path == '/echo?page=2'
    assert headers['x-load'] == 'one'
    assert headers['content-type'] == 'application/json'
    assert json.loads(body) == {'root': {'name': 'Karl'}}


def test_default_retries_and_redirects(slip, tmp_path, server):
    url, calls = server
    source = f'result: {url}/retry#(backoff: 0)'
    assert run_value(slip, tmp_path, source) == 'pong'
    assert len(calls) == 3
    assert run_value(slip, tmp_path, f'result: {url}/redirect') == 'pong'
    assert [call[1] for call in calls[-2:]] == ['/redirect', '/ping']


def test_http_module_exports_are_cached_and_shadowed(slip, tmp_path, server):
    url, calls = server
    assert run_value(slip, tmp_path, f'''
        first: import `{url}/module.slip`
        second: import '{url}/module.slip'
        first.value: 100
        result: #[first.value, second.value, first = second, second.read]
    ''') == [100, 7, False, 'pong']
    assert [call[1] for call in calls] == ['/module.slip', '/ping']


@pytest.fixture(scope='session', params=['debug', 'release'])
def embedding_binary(tmp_path_factory, compiler, slip, request):
    binary = tmp_path_factory.mktemp('http-embedding') / 'check'
    command = [
        str(compiler), 'c', '--hints:off', '--out:' + str(binary),
        '--nimcache:' + str(binary.parent / 'cache'),
    ]
    if request.param == 'release':
        command.append('-d:release')
    command.append(str(ROOT / 'nim/tests/http_embedding.nim'))
    subprocess.run(command, cwd=ROOT, check=True)
    shutil.copytree(slip.parent / 'grammar', binary.parent / 'grammar')
    for library in slip.parent.glob('*koine*'):
        shutil.copy2(library, binary.parent)
    return binary


def test_borrowed_client_lifetime(embedding_binary, server):
    url, calls = server
    result = subprocess.run([str(embedding_binary), url], text=True,
                            capture_output=True, timeout=10)
    assert result.returncode == 0, result.stderr
    assert len(calls) == 3
    assert len({call[4] for call in calls}) == 1
    assert all(call[3]['x-session'] == 'borrowed' for call in calls)
