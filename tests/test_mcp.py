#!/usr/bin/env python3
"""Tests for mcp_server.py and the `mcp` command: the HTTP contract, the fixed argument lists,
names checked against the config, masking, one action at a time, and writes off by default.

    python3 tests/test_mcp.py

A fake bucketool.sh stands in for the script; it logs every argument list it is called with.
"""
import http.server
import importlib.util
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SCRIPT = os.path.join(ROOT, 'bucketool.sh')
KEY = 'k' * 40                       # a 40-character test key, never a real one

FAKE = r'''#!/usr/bin/env python3
import json, os, sys, time
a = sys.argv[1:]
with open(os.environ['FAKE_LOG'], 'a') as fh:
    fh.write(json.dumps(a) + '\n')
if a[:1] == ['--version']:
    print('1.3.0')
elif a[:1] == ['_py']:
    if a[3] == 'sources':
        print('media')
        print('logs')
elif a[:1] == ['-c']:
    cmd, rest = a[2], a[3:]
    if cmd == 'list':
        print('\x1b[1mSources\x1b[0m')
        print('  media')
        print('  logs  url s3://AK:SECRETVALUE@host.example/x password=hunter2')
    elif cmd == 'status':
        print(json.dumps({'sources': [{'name': 'media', 'ok': True}]}))
    elif cmd == 'test':
        print('all checks OK')
    elif cmd == 'backup':
        if rest == ['logs']:
            time.sleep(3)
        print('backed up ' + ' '.join(rest))
    elif cmd == 'verify':
        print('verified ' + ' '.join(rest))
sys.exit(0)
'''


def load_server():
    spec = importlib.util.spec_from_file_location('mcp_server', os.path.join(ROOT, 'mcp_server.py'))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


M = load_server()
M.LOG = False


class Harness(object):
    """Starts the real HTTP handler on a free localhost port, with the fake script."""

    def __init__(self, writes=False):
        self.dir = tempfile.mkdtemp(prefix='mcp-test-')
        self.log = os.path.join(self.dir, 'calls.log')
        self.script = os.path.join(self.dir, 'bucketool.sh')
        with open(self.script, 'w') as fh:
            fh.write(FAKE)
        os.chmod(self.script, 0o755)
        os.environ['FAKE_LOG'] = self.log
        self.config = os.path.join(self.dir, 'bucketool.yml')
        with open(self.config, 'w') as fh:
            fh.write('# test\n')
        args = M.parse_args(['--name', 'bucketool', '--version', '1.3.0', '--script', self.script,
                             '--config', self.config, '--key-env', 'BUCKETOOL_MCP_KEY_TEST',
                             '--port', '0'] + (['--writes'] if writes else []))
        self.server = M.Server(args, KEY)
        self.httpd = http.server.ThreadingHTTPServer(('127.0.0.1', 0), http.server.BaseHTTPRequestHandler)
        self.port = self.httpd.server_address[1]
        allowed = set(['http://localhost:%d' % self.port, 'http://127.0.0.1:%d' % self.port])
        self.httpd.RequestHandlerClass = M.make_handler(self.server, allowed, KEY)
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()

    def close(self):
        self.httpd.shutdown()
        self.httpd.server_close()

    def request(self, method='POST', body=None, key=KEY, path='/mcp', headers=None, raw=None):
        data = raw if raw is not None else (None if body is None else json.dumps(body).encode('utf-8'))
        req = urllib.request.Request('http://127.0.0.1:%d%s' % (self.port, path), data=data, method=method)
        req.add_header('Content-Type', 'application/json')
        if key is not None:
            req.add_header('Authorization', 'Bearer ' + key)
        for k, v in (headers or {}).items():
            req.add_header(k, v)
        try:
            with urllib.request.urlopen(req, timeout=20) as r:
                text = r.read().decode('utf-8')
                return r.status, dict(r.headers), (json.loads(text) if text else None)
        except urllib.error.HTTPError as e:
            with e:
                text = e.read().decode('utf-8')
                return e.code, dict(e.headers), (json.loads(text) if text else None)

    def call(self, name, arguments=None, rid=1):
        return self.request(body={'jsonrpc': '2.0', 'id': rid, 'method': 'tools/call',
                                  'params': {'name': name, 'arguments': arguments or {}}})

    def calls(self):
        if not os.path.exists(self.log):
            return []
        with open(self.log) as fh:
            return [json.loads(line) for line in fh]


def structured(resp):
    return resp[2]['result']['structuredContent']


READ_TOOLS = {'list_config', 'list_backups', 'get_status', 'check_setup', 'get_version', 'get_job_status'}
WRITE_TOOLS = {'backup_source', 'verify_backup'}


class HttpContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.h = Harness(writes=True)

    @classmethod
    def tearDownClass(cls):
        cls.h.close()

    def test_no_key_is_401_with_bearer_challenge(self):
        st, hd, body = self.h.request(body={'jsonrpc': '2.0', 'id': 1, 'method': 'ping'}, key=None)
        self.assertEqual(st, 401)
        self.assertEqual(hd.get('WWW-Authenticate'), 'Bearer')

    def test_wrong_key_is_401(self):
        st, _, _ = self.h.request(body={'jsonrpc': '2.0', 'id': 1, 'method': 'ping'}, key='x' * 40)
        self.assertEqual(st, 401)

    def test_key_in_query_string_is_not_accepted(self):
        st, _, _ = self.h.request(body={'jsonrpc': '2.0', 'id': 1, 'method': 'ping'}, key=None,
                                  path='/mcp?api_key=' + KEY)
        self.assertEqual(st, 401)

    def test_foreign_origin_is_403_and_own_origin_passes(self):
        body = {'jsonrpc': '2.0', 'id': 1, 'method': 'ping'}
        st, _, _ = self.h.request(body=body, headers={'Origin': 'https://evil.example'})
        self.assertEqual(st, 403)
        st, _, _ = self.h.request(body=body, headers={'Origin': 'http://localhost:%d' % self.h.port})
        self.assertEqual(st, 200)

    def test_get_and_delete_are_405(self):
        self.assertEqual(self.h.request(method='GET', body=None)[0], 405)
        self.assertEqual(self.h.request(method='DELETE', body=None)[0], 405)

    def test_unknown_path_is_404(self):
        self.assertEqual(self.h.request(body={'jsonrpc': '2.0', 'id': 1, 'method': 'ping'}, path='/x')[0], 404)

    def test_initialize_negotiates_and_notifications_get_202(self):
        st, _, body = self.h.request(body={'jsonrpc': '2.0', 'id': 1, 'method': 'initialize',
                                           'params': {'protocolVersion': '2025-06-18'}})
        self.assertEqual(st, 200)
        self.assertEqual(body['result']['protocolVersion'], '2025-06-18')
        self.assertEqual(body['result']['serverInfo']['version'], '1.3.0')
        st, _, body = self.h.request(body={'jsonrpc': '2.0', 'method': 'notifications/initialized'})
        self.assertEqual((st, body), (202, None))

    def test_unsupported_protocol_header_is_400(self):
        st, _, _ = self.h.request(body={'jsonrpc': '2.0', 'id': 1, 'method': 'ping'},
                                  headers={'MCP-Protocol-Version': '1999-01-01'})
        self.assertEqual(st, 400)

    def test_oversized_body_is_413(self):
        st, _, _ = self.h.request(raw=b'{"x":"' + b'a' * (M.MAX_BODY + 10) + b'"}')
        self.assertEqual(st, 413)

    def test_bad_json_and_batches_are_400(self):
        self.assertEqual(self.h.request(raw=b'{not json')[0], 400)
        self.assertEqual(self.h.request(body=[{'jsonrpc': '2.0', 'id': 1, 'method': 'ping'}])[0], 400)

    def test_tools_list_with_writes_on_lists_all_eight_plus_job_status(self):
        st, _, body = self.h.request(body={'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'})
        names = set(t['name'] for t in body['result']['tools'])
        self.assertEqual(names, READ_TOOLS | WRITE_TOOLS)
        for t in body['result']['tools']:
            self.assertFalse(t['inputSchema'].get('additionalProperties', True), t['name'])
            self.assertEqual(set(t['annotations']), {'readOnlyHint', 'destructiveHint', 'idempotentHint',
                                                     'openWorldHint'})
            self.assertRegex(t['name'], r'^[a-z]+(_[a-z]+)+$')


class ReadOnlyByDefault(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.h = Harness(writes=False)

    @classmethod
    def tearDownClass(cls):
        cls.h.close()

    def test_writes_are_not_listed_and_cannot_be_called(self):
        _, _, body = self.h.request(body={'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'})
        names = set(t['name'] for t in body['result']['tools'])
        self.assertEqual(names, READ_TOOLS)
        st, _, body = self.h.call('backup_source', {'source': 'media'})
        self.assertEqual(body['error']['code'], -32602)
        self.assertEqual([c for c in self.h.calls() if 'backup' in c], [])

    def test_each_read_tool_answers_and_masks(self):
        st, _, body = self.h.call('list_config')
        out = structured((st, _, body))
        self.assertIn('media', out['output'])
        self.assertNotIn('SECRETVALUE', out['output'])
        self.assertNotIn('hunter2', out['output'])
        self.assertNotIn('\x1b', out['output'])
        self.assertIn('****', out['output'])
        self.assertEqual(structured(self.h.call('list_backups', {'source': 'media'}))['truncated'], False)
        self.assertEqual(structured(self.h.call('get_status'))['status']['sources'][0]['name'], 'media')
        self.assertIn('all checks OK', structured(self.h.call('check_setup'))['output'])
        self.assertEqual(structured(self.h.call('get_version'))['version'], '1.3.0')
        self.assertEqual(structured(self.h.call('get_job_status'))['state'], 'none')

    def test_read_calls_use_fixed_argument_lists(self):
        self.h.call('list_backups', {'source': 'media'})
        self.assertIn(['-c', self.h.config, 'list', 'media'], self.h.calls())


class Arguments(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.h = Harness(writes=True)

    @classmethod
    def tearDownClass(cls):
        cls.h.close()

    def assertMended(self, resp):
        self.assertEqual(resp[0], 200)
        self.assertTrue(structured(resp).get('error'))
        self.assertTrue(resp[2]['result']['isError'])

    def test_unknown_source_is_refused_with_a_hint(self):
        resp = self.h.call('backup_source', {'source': 'nope'})
        self.assertMended(resp)
        self.assertIn('list_config', structured(resp)['error'])

    def test_names_that_look_like_options_or_paths_are_refused(self):
        for bad in ['-x', '--all', '../etc', 'media;rm', 'a b', '']:
            self.assertMended(self.h.call('verify_backup', {'source': bad}))
        self.assertEqual([c for c in self.h.calls() if c[:1] == ['-c'] and 'verify' in c], [])

    def test_bad_schema_values(self):
        self.assertMended(self.h.call('verify_backup', {'source': 'media', 'level': 'partial'}))
        self.assertMended(self.h.call('verify_backup', {'source': 'media', 'extra': 1}))
        self.assertMended(self.h.call('verify_backup', {}))
        self.assertMended(self.h.call('get_job_status', {'job_id': 'one'}))
        self.assertMended(self.h.call('list_backups', {'source': 5}))

    def test_unknown_tool_is_a_protocol_error(self):
        _, _, body = self.h.call('restore_backup', {'source': 'media'})
        self.assertEqual(body['error']['code'], -32602)


class WritesAndOneAtATime(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.h = Harness(writes=True)
        cls._old = M.WAIT_SECONDS
        M.WAIT_SECONDS = 0.5

    @classmethod
    def tearDownClass(cls):
        M.WAIT_SECONDS = cls._old
        cls.h.close()

    def wait_done(self):
        for _ in range(100):
            st = structured(self.h.call('get_job_status'))
            if st.get('state') != 'running':
                return st
            threading.Event().wait(0.1)
        self.fail('job did not finish')

    def test_backup_runs_in_background_and_is_polled(self):
        st = structured(self.h.call('backup_source', {'source': 'logs'}))
        self.assertEqual(st['state'], 'running')
        done = self.wait_done()
        self.assertEqual(done['state'], 'succeeded')
        self.assertIn('backed up logs', done['output_tail'])
        self.assertIn(['-c', self.h.config, 'backup', 'logs'], self.h.calls())

    def test_second_action_is_refused_while_one_runs(self):
        st = structured(self.h.call('backup_source', {'source': 'logs'}, rid=3))
        self.assertEqual(st['state'], 'running')
        resp = self.h.call('verify_backup', {'source': 'media'})
        self.assertTrue(resp[2]['result']['isError'])
        self.assertIn('already running', structured(resp)['error'])
        self.wait_done()

    def test_verify_full_builds_the_fixed_list(self):
        structured(self.h.call('verify_backup', {'source': 'media', 'level': 'full'}))
        self.wait_done()
        self.assertIn(['-c', self.h.config, 'verify', '--latest', 'media', '--full'], self.h.calls())


class StartupRules(unittest.TestCase):
    def test_short_key_is_refused(self):
        args = M.parse_args(['--name', 'b', '--version', '1', '--script', '/x', '--config', '/y', '--port', '1'])
        os.environ[args.key_env] = 'short'
        with self.assertRaises(SystemExit):
            M.load_key(args)
        os.environ.pop(args.key_env, None)

    def test_world_readable_key_file_is_refused(self):
        d = tempfile.mkdtemp()
        path = os.path.join(d, 'key')
        with open(path, 'w') as fh:
            fh.write(KEY + '\n')
        os.chmod(path, 0o644)
        args = M.parse_args(['--name', 'b', '--version', '1', '--script', '/x', '--config', '/y', '--port', '1',
                             '--key-file', path])
        with self.assertRaises(SystemExit):
            M.load_key(args)
        os.chmod(path, 0o600)
        self.assertEqual(M.load_key(args), KEY)

    def test_masking_removes_urls_passwords_and_the_key(self):
        text = 's3://AK:SEC@h/x password="p w" token=abc AKIAABCDEFGHIJKLMNOP ' + KEY + ' Bearer zzz'
        out = M.mask(text, KEY)
        for secret in ['SEC', 'p w', 'abc', 'AKIAABCDEFGHIJKLMNOP', KEY, 'zzz']:
            self.assertNotIn(secret, out)

    def test_ansi_and_output_cap(self):
        text, truncated = M.clean(b'\x1b[31mred\x1b[0m\r\n' + b'x' * (M.OUTPUT_CAP + 10), '')
        self.assertTrue(truncated)
        self.assertNotIn('\x1b', text)
        self.assertIn('[output truncated]', text)


class McpCommand(unittest.TestCase):
    """The shell side: `mcp` is off by default and the key never reaches a command line."""

    def config(self, body):
        d = tempfile.mkdtemp(prefix='mcp-cfg-')
        cfg = os.path.join(d, 'bucketool.yml')
        env = os.path.join(d, 'bucketool.env')
        with open(env, 'w') as fh:
            fh.write('BUCKETOOL_MCP_KEY=%s\n' % KEY)
        os.chmod(env, 0o600)
        with open(cfg, 'w') as fh:
            fh.write('defaults:\n  backup_dir: %s/bk\n  log_file: ""\n  audit_log: ""\nenv_file: %s\n%s\n'
                     % (d, env, body))
        return cfg

    def run_sh(self, *args):
        return subprocess.run(['bash', SCRIPT] + list(args), stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, timeout=60, universal_newlines=True)

    def test_off_by_default(self):
        cfg = self.config('')
        r = self.run_sh('-c', cfg, 'mcp')
        self.assertNotEqual(r.returncode, 0)
        self.assertIn('mcp is off', r.stderr)

    def test_key_reader_needs_a_long_enough_key(self):
        cfg = self.config('mcp:\n  enabled: true\n  token_env: NOT_SET_ANYWHERE\n')
        r = self.run_sh('_py', 'mcp-key', cfg)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn('shorter than 32', r.stderr)
        cfg = self.config('mcp:\n  enabled: true\n')
        r = self.run_sh('_py', 'mcp-key', cfg)
        self.assertEqual(r.stdout.strip(), KEY)

    def test_unknown_mcp_setting_is_refused(self):
        cfg = self.config('mcp:\n  enabled: true\n  wirtes: true\n')
        r = self.run_sh('-c', cfg, 'mcp')
        self.assertNotEqual(r.returncode, 0)
        self.assertIn('unknown setting', r.stderr)


JOB_NAME = 'backup_source'
JOB_ARGS = {'source': 'media'}
JOB_READ_TOOL = 'get_version'


# ---------------------------------------------------------------------------
#  Hardening tests: socket timeout, bounded output, masking before the cut, concurrency limit,
#  root refusal, non-loopback warning, and no script left running after SIGTERM or a timeout.
# ---------------------------------------------------------------------------
BIG = r'''#!/usr/bin/env python3
import sys
sys.stdout.write('x' * 300000 + 'HEAD-OR-TAIL-MARKER-END\n')
'''

SLOW = r'''#!/usr/bin/env python3
import os, subprocess, sys, time
if sys.argv[1:2] == ['_py']:
    print('media')
    print('app')
    sys.exit(0)
child = subprocess.Popen(['sleep', '60'])
with open(os.path.join(os.environ['FAKE_DIR'], 'child.pid'), 'w') as fh:
    fh.write(str(child.pid))
print('started', flush=True)
time.sleep(60)
'''


def write_script(d, name, text):
    path = os.path.join(d, name)
    with open(path, 'w') as fh:
        fh.write(text)
    os.chmod(path, 0o755)
    return path


def alive(pid):
    try:
        with open('/proc/%d/stat' % pid) as fh:
            state = fh.read().rsplit(')', 1)[1].split()[0]
    except (OSError, IndexError):
        return False
    return state != 'Z'


def wait_until(fn, seconds=10.0):
    end = time.time() + seconds
    while time.time() < end:
        if fn():
            return True
        time.sleep(0.1)
    return False


def free_port():
    s = socket.socket()
    s.bind(('127.0.0.1', 0))
    port = s.getsockname()[1]
    s.close()
    return port


class Hardening(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix='mcp-hard-')
        os.environ['FAKE_DIR'] = self.dir
        self.slow = write_script(self.dir, 'slow.sh', SLOW)
        self.big = write_script(self.dir, 'big.sh', BIG)

    def server_for(self, script, extra=()):
        args = M.parse_args(['--name', 'x', '--version', '1', '--script', script, '--config', '/unused',
                             '--key-env', 'HARD_KEY_TEST', '--port', '1'] + list(extra))
        return M.Server(args, KEY)

    def job(self, server, arguments):
        return server.dispatch({'jsonrpc': '2.0', 'id': 1, 'method': 'tools/call',
                                'params': {'name': JOB_NAME, 'arguments': arguments}})['result']['structuredContent']

    def test_silent_client_is_dropped_after_the_socket_timeout(self):
        old = M.SOCKET_TIMEOUT
        M.SOCKET_TIMEOUT = 1
        try:
            h = Harness(writes=False)
        finally:
            M.SOCKET_TIMEOUT = old
        try:
            s = socket.create_connection(('127.0.0.1', h.port), timeout=10)
            self.assertEqual(s.recv(1), b'')          # closed by the server, not held open
            s.close()
        finally:
            h.close()

    def test_output_is_capped_while_reading_and_keeps_the_right_end(self):
        ctx = self.server_for(self.big).ctx
        head = ctx.execute(['x'], 30, keep='head')
        tail = ctx.execute(['x'], 30, keep='tail')
        self.assertTrue(head.truncated and tail.truncated)
        self.assertLessEqual(len(head.text.encode('utf-8')), M.OUTPUT_CAP + 100)
        self.assertNotIn('HEAD-OR-TAIL-MARKER-END', head.text)
        self.assertIn('HEAD-OR-TAIL-MARKER-END', tail.text)

    def test_secret_across_the_cut_is_masked_before_the_cut(self):
        raw = b'x' * (M.OUTPUT_CAP - 10) + b'pass' + b'word=hunter2hunter2' + b'y' * 100
        text, truncated = M.clean(raw, KEY, 'head')
        self.assertTrue(truncated)
        self.assertNotIn('hunter', text)
        self.assertNotIn('2hunter', text)

    def test_too_many_calls_at_once_get_429(self):
        h = Harness(writes=False)
        try:
            held = [h.server.slots.acquire(blocking=False) for _ in range(M.MAX_CONCURRENT)]
            self.assertEqual(held, [True] * M.MAX_CONCURRENT)
            st, hd, body = h.call(JOB_READ_TOOL)
            self.assertEqual(st, 429)
            self.assertEqual(hd.get('Retry-After'), '1')
            for _ in held:
                h.server.slots.release()
            self.assertEqual(h.call(JOB_READ_TOOL)[0], 200)
        finally:
            h.close()

    def test_root_is_refused_unless_allowed(self):
        self.assertTrue(M.refuses_root(False, 0))
        self.assertFalse(M.refuses_root(True, 0))
        self.assertFalse(M.refuses_root(False, 1000))

    def test_non_loopback_listen_warns_on_stderr(self):
        port = free_port()
        env = dict(os.environ, HARD_KEY_TEST=KEY)
        p = subprocess.Popen(['python3', os.path.join(ROOT, 'mcp_server.py'), '--name', 'x', '--version', '1',
                              '--script', self.slow, '--config', '/unused', '--key-env', 'HARD_KEY_TEST',
                              '--listen', '0.0.0.0', '--port', str(port)], stderr=subprocess.PIPE, env=env,
                             universal_newlines=True)
        try:
            line = p.stderr.readline()
            self.assertIn('WARNING', line)
            self.assertIn('without TLS', line)
        finally:
            p.terminate()
            p.wait(timeout=10)

    def test_timeout_kills_the_job_and_its_child(self):
        server = self.server_for(self.slow, ['--writes'])
        old = M.JOB_TIMEOUT
        M.JOB_TIMEOUT = 1
        try:
            st = self.job(server, JOB_ARGS)
            self.assertIn(st['state'], ('running', 'timed_out'))
            self.assertTrue(wait_until(lambda: os.path.exists(os.path.join(self.dir, 'child.pid'))))
            child = int(open(os.path.join(self.dir, 'child.pid')).read())
            self.assertTrue(wait_until(lambda: server.jobs.last.state == 'timed_out', 15))
            self.assertTrue(wait_until(lambda: not alive(child), 5), 'the job child survived its timeout')
        finally:
            M.JOB_TIMEOUT = old
            server.ctx.stop_all()

    def test_sigterm_stops_the_server_and_the_running_job(self):
        port = free_port()
        env = dict(os.environ, HARD_KEY_TEST=KEY, FAKE_DIR=self.dir)
        p = subprocess.Popen(['python3', os.path.join(ROOT, 'mcp_server.py'), '--name', 'x', '--version', '1',
                              '--script', self.slow, '--config', '/unused', '--key-env', 'HARD_KEY_TEST',
                              '--writes', '--port', str(port)], stderr=subprocess.PIPE, env=env,
                             universal_newlines=True)
        try:
            self.assertIn('MCP on', p.stderr.readline())
            body = json.dumps({'jsonrpc': '2.0', 'id': 1, 'method': 'tools/call',
                               'params': {'name': JOB_NAME, 'arguments': JOB_ARGS}}).encode('utf-8')
            req = urllib.request.Request('http://127.0.0.1:%d/mcp' % port, data=body, method='POST',
                                         headers={'Authorization': 'Bearer ' + KEY,
                                                  'Content-Type': 'application/json'})
            with urllib.request.urlopen(req, timeout=20) as r:
                self.assertEqual(r.status, 200)
            self.assertTrue(wait_until(lambda: os.path.exists(os.path.join(self.dir, 'child.pid'))))
            child = int(open(os.path.join(self.dir, 'child.pid')).read())
            p.send_signal(signal.SIGTERM)
            p.wait(timeout=15)
            self.assertTrue(wait_until(lambda: not alive(child), 5), 'the job child survived SIGTERM')
        finally:
            if p.poll() is None:
                p.kill()
                p.wait()


class SelfUpdateCompanion(unittest.TestCase):
    """An install that has the current script but no mcp_server.py gets only that file, checked the same way."""

    def setUp(self):
        self.remote = tempfile.mkdtemp(prefix='mcp-remote-')
        self.local = tempfile.mkdtemp(prefix='mcp-local-')
        shutil.copy(SCRIPT, os.path.join(self.remote, 'bucketool.sh'))
        shutil.copy(os.path.join(ROOT, 'mcp_server.py'), os.path.join(self.remote, 'mcp_server.py'))
        shutil.copy(SCRIPT, os.path.join(self.local, 'bucketool.sh'))

    def run_update(self, *args):
        env = dict(os.environ, BUCKETOOL_UPDATE_URL='file://%s/bucketool.sh' % self.remote)
        return subprocess.run(['bash', os.path.join(self.local, 'bucketool.sh'), 'self-update'] + list(args),
                              env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              universal_newlines=True, timeout=60)

    def test_check_reports_the_missing_companion(self):
        r = self.run_update('--check')
        self.assertEqual(r.returncode, 10, r.stdout)
        self.assertIn('mcp_server.py is missing', r.stdout)
        self.assertFalse(os.path.exists(os.path.join(self.local, 'mcp_server.py')))

    def test_same_version_fetches_only_the_missing_companion(self):
        r = self.run_update()
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn('installed mcp_server.py', r.stdout)
        with open(os.path.join(self.local, 'mcp_server.py')) as a, \
                open(os.path.join(self.remote, 'mcp_server.py')) as b:
            self.assertEqual(a.read(), b.read())
        again = self.run_update('--check')
        self.assertEqual(again.returncode, 0, again.stdout)
        self.assertIn('already up to date', again.stdout)


if __name__ == '__main__':
    unittest.main(verbosity=1)
