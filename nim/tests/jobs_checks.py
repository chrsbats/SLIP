"""Native I/O jobs through real threads, disposable files and sockets."""

from contextlib import contextmanager
import json
from pathlib import Path
from queue import Queue
import subprocess
import shutil
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest

ROOT = Path(__file__).resolve().parents[2]


@pytest.fixture(scope='module', params=['debug', 'release'])
def jobs(tmp_path_factory, compiler, slip, request):
    work = tmp_path_factory.mktemp('native-jobs')
    binary = work / 'check'
    command = [
        str(compiler), 'c', '--hints:off', '--boundChecks:on', '--overflowChecks:on',
        '-d:slipTestJobs', '--out:' + str(binary),
        '--nimcache:' + str(work / 'cache'),
    ]
    if request.param == 'release':
        command.append('-d:release')
    command.append(str(ROOT / 'nim/tests/jobs_embedding.nim'))
    subprocess.run(command, cwd=ROOT, check=True)
    shutil.copytree(slip.parent / 'grammar', binary.parent / 'grammar')
    for library in slip.parent.glob('*koine*'):
        shutil.copy2(library, binary.parent)
    return binary


@contextmanager
def endpoint(respond):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = 'HTTP/1.1'

        def log_message(self, *args):
            pass

        def handle_request(self):
            self.body = self.rfile.read(
                int(self.headers.get('Content-Length', 0)),
            )
            response = respond(self)
            if response is None:
                self.close_connection = True
                return
            status, headers, payload = response
            self.send_response(status)
            for name, value in headers.items():
                self.send_header(name, value)
            self.send_header('Content-Length', str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        do_GET = do_POST = do_PUT = do_DELETE = handle_request

    server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        yield f'http://127.0.0.1:{server.server_port}'
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=5)


def run(jobs, mode, *arguments):
    result = subprocess.run([str(jobs), mode, *map(str, arguments)],
                            text=True, capture_output=True, timeout=15)
    assert result.returncode == 0, result.stdout + result.stderr


def test_http_jobs_overlap_without_blocking_mechanics(jobs):
    entered, release = Queue(), threading.Event()

    def respond(request):
        entered.put(request.path)
        assert release.wait(10)
        return 200, {'Content-Type': 'application/json'}, json.dumps({
            'path': request.path,
        }).encode()

    with endpoint(respond) as url:
        process = subprocess.Popen([str(jobs), 'overlap', url], text=True,
                                   stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE,
                                   stderr=subprocess.PIPE)
        try:
            assert {entered.get(timeout=5), entered.get(timeout=5)} == {
                '/first', '/second',
            }
            assert process.stdout.readline() == 'ready\n'
            release.set()
            output, error = process.communicate('release\n', timeout=10)
            assert process.returncode == 0, output + error
        finally:
            release.set()
            if process.poll() is None:
                process.kill()
                process.communicate()


@pytest.mark.parametrize('mode', ['native', 'reentry', 'cleanup', 'reject'])
def test_native_jobs_and_ownership(jobs, mode):
    run(jobs, mode)


def test_native_http_ownership_and_failures(jobs):
    requests = []
    attempts = []

    def respond(request):
        path = request.path
        requests.append((path, request.body))
        if path == '/redirect':
            return 302, {'Location': '/ping'}, b''
        if path == '/retry':
            attempts.append(time.monotonic())
            if len(attempts) < 3:
                return None
        if path == '/down':
            return None
        if path == '/module':
            if sum(p == path for p, _ in requests) == 1:
                return 200, {'Content-Type': 'application/json'}, b'{"value":1}'
            return 200, {'Content-Type': 'text/plain'}, b'value: 8'
        if path == '/changed':
            return 200, {'Content-Type': 'text/plain'}, b'value: 9'
        return 200, {'Content-Type': 'text/plain'}, b'pong'

    with endpoint(respond) as url:
        run(jobs, 'wire', url)
    assert [path for path, _ in requests] == (
        ['/redirect', '/ping', '/ping'] * 2 + ['/retry'] * 3 +
        ['/down', '/down', '/payload', '/module', '/module', '/changed', '/ping'])
    assert ('/payload', b'<opaque>') in requests
    assert attempts[1] - attempts[0] >= .19
    assert attempts[2] - attempts[1] >= .39


@pytest.mark.parametrize('mode', ['shutdown', 'bounded'])
def test_cancellation_cleanup_and_queued_work(jobs, tmp_path, mode):
    run(jobs, mode, tmp_path)


@pytest.mark.parametrize('mode', ['session', 'optout'])
def test_session_reuse_and_worker_free_opt_out(jobs, mode):
    connections = []

    def respond(request):
        connections.append(request.client_address)
        if request.path == '/login':
            return 200, {'Set-Cookie': 'session=one'}, b'logged in'
        return 200, {}, request.headers.get('Cookie', 'missing').encode()

    with endpoint(respond) as url:
        run(jobs, mode, url)
    assert len(connections) == 2
    assert connections[0] == connections[1]


def test_foreground_io_does_not_pump_host_callbacks(jobs):
    with endpoint(lambda request: (200, {}, b'pong')) as url:
        run(jobs, 'foreground', url)


def test_job_verbs_once_only_metadata_protocol_failures_and_binary(jobs):
    calls = []

    def respond(request):
        calls.append((request.command, request.path, request.body))
        if request.path == '/missing':
            return 404, {}, b'missing'
        return 200, {'Content-Type': 'application/json'}, b'{"ok":true}'

    with endpoint(respond) as url:
        run(jobs, 'verbs', url)
    assert [call[0] for call in calls] == [
        'POST', 'PUT', 'GET', 'DELETE', 'GET', 'GET', 'POST',
    ]
    assert json.loads(calls[0][2]) == {'value': 7}
    assert calls[-1][2] == b'\0\xff'


def test_retry_backoff_does_not_block_other_jobs(jobs):
    entered = Queue()

    def respond(request):
        if request.path == '/backoff':
            entered.put(True)
            return None
        return 200, {}, b'done'

    with endpoint(respond) as url:
        process = subprocess.Popen([str(jobs), 'backoff', url], text=True,
                                   stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE,
                                   stderr=subprocess.PIPE)
        try:
            assert entered.get(timeout=5)
            assert process.stdout.readline() == 'ready\n'
            output, error = process.communicate('continue\n', timeout=10)
            assert process.returncode == 0, output + error
        finally:
            if process.poll() is None:
                process.kill()
                process.communicate()
