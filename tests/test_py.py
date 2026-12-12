#!/usr/bin/env python3
"""Unit tests for the python helper embedded in bucketool.sh.

    python3 tests/test_py.py
"""
import contextlib
import gzip
import importlib.util
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SCRIPT = os.path.join(ROOT, 'bucketool.sh')


def load_helper():
    text = open(SCRIPT, encoding='utf-8').read()
    m = re.search(r"<<'PYEOF' \|\| true\n(.*?)\nPYEOF\n", text, re.S)
    assert m, 'embedded python not found'
    tmp = tempfile.NamedTemporaryFile('w', suffix='.py', delete=False)
    tmp.write(m.group(1))
    tmp.close()
    spec = importlib.util.spec_from_file_location('bucketool_helper', tmp.name)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    os.unlink(tmp.name)
    return mod


H = load_helper()


def capture(fn, *a):
    buf = io.StringIO()
    with redirect_stdout(buf):
        fn(*a)
    return buf.getvalue()


def shell_vars(text):
    """Parse NAME='value' lines emitted by the helper."""
    out = {}
    for line in text.splitlines():
        k, _, v = line.partition('=')
        out[k] = v.strip("'")
    return out


def shell_assign(text):
    """Parse NAME='value' and NAME=('a' 'b') lines emitted by the helper into a dict."""
    import shlex
    out = {}
    for line in text.splitlines():
        name, sep, raw = line.partition('=')
        if not sep:
            continue
        raw = raw.strip()
        if raw.startswith('('):
            out[name] = shlex.split(raw[1:].rstrip(')'))
        else:
            vals = shlex.split(raw)
            out[name] = vals[0] if vals else ''
    return out


class UrlTests(unittest.TestCase):
    def test_s3_url_defaults_to_tls(self):
        d = H.parse_s3_url('s3://AK:S%2FK@minio.example.com:9000?provider=Minio&path_style=true')
        self.assertEqual(d['endpoint'], 'https://minio.example.com:9000')
        self.assertEqual((d['access_key'], d['secret_key']), ('AK', 'S/K'))
        self.assertEqual(d['provider'], 'Minio')

    def test_http_and_tls_false(self):
        self.assertEqual(H.parse_s3_url('http://a:b@h:9000')['endpoint'], 'http://h:9000')
        self.assertEqual(H.parse_s3_url('s3://a:b@h:9000?tls=false')['endpoint'], 'http://h:9000')

    def test_unknown_params_pass_through(self):
        d = H.parse_s3_url('s3://a:b@h?storage_class=STANDARD_IA')
        self.assertEqual(d['options'], {'storage_class': 'STANDARD_IA'})

    def test_endpoint_id(self):
        ep = H.build_endpoint({'name': 'x', 'url': 'https://a:b@Host.Example:443'})
        self.assertEqual(H.endpoint_id(ep), 'host.example:443')
        ep = H.build_endpoint({'name': 'x', 'provider': 'AWS', 'region': 'eu-west-1', 'env_auth': True})
        self.assertEqual(H.endpoint_id(ep), 'aws-eu-west-1')


class KeyTests(unittest.TestCase):
    def test_problems(self):
        for key in ('a\nb', '/lead', 'x//y', 'a/../b', 'a/./b', 'dir/', 'L' * 256):
            self.assertTrue(H.key_problem(key), key)
        for key in ('plain.txt', 'sp ace/unié.txt', 'a/b/c', '.hidden', 'x' * 255):
            self.assertEqual(H.key_problem(key), '', key)

    def test_classify_markers_tiers_collisions(self):
        items = [
            {'Path': 'a', 'Size': 1, 'ModTime': '2026-01-01T00:00:00Z', 'IsDir': False},
            {'Path': 'a/b', 'Size': 2, 'ModTime': '2026-01-01T00:00:00Z', 'IsDir': False},
            {'Path': 'cold.bin', 'Size': 3, 'ModTime': '2026-01-01T00:00:00Z', 'IsDir': False, 'Tier': 'DEEP_ARCHIVE'},
            {'Path': 'marker', 'Size': 0, 'IsDir': True},
            {'Path': 'implied', 'Size': -1, 'IsDir': True},
        ]
        files, markers, skipped = H.classify(items)
        self.assertEqual(sorted(files), ['a/b'])
        self.assertEqual(markers, ['marker/'])
        reasons = {s['k']: s['reason'] for s in skipped}
        self.assertIn('folder', reasons['a'])
        self.assertIn('DEEP_ARCHIVE', reasons['cold.bin'])


class TimeTests(unittest.TestCase):
    def test_mtime_roundtrip(self):
        for s in ('2026-11-13T05:29:31.036000000Z', '2026-11-13T05:29:31Z', '2026-11-13T05:29:31.02Z'):
            ns = H.mtime_ns(s)
            self.assertEqual(H.mtime_ns(H.ns_str(ns)), ns)
        self.assertEqual(H.mtime_ns('2026-01-01T05:30:00+05:30'), H.mtime_ns('2026-01-01T00:00:00Z'))

    def test_parse_when(self):
        self.assertEqual(H.parse_when('2026-03-01'), H.ts_epoch('20260301T235959Z'))
        self.assertEqual(H.parse_when('20260301T020000Z'), H.ts_epoch('20260301T020000Z'))


class RetentionTests(unittest.TestCase):
    TS = ['20260301T020000Z', '20260215T020000Z', '20260201T020000Z', '20260115T020000Z',
          '20260101T020000Z', '20251201T020000Z']
    NOW = H.ts_epoch('20260310T000000Z')

    def plan(self, backups, **kw):
        a = dict(days=0, min_keep=1, kd=0, kw=0, km=0, ky=0)
        a.update(kw)
        return H.plan_retention(backups, a['days'], a['min_keep'], a['kd'], a['kw'], a['km'], a['ky'], self.NOW)

    def test_days(self):
        out = self.plan([(t, True) for t in self.TS], days=30)
        self.assertEqual(sorted(out), ['20251201T020000Z', '20260101T020000Z', '20260115T020000Z', '20260201T020000Z'])

    def test_min_keep_floor(self):
        out = self.plan([(t, True) for t in self.TS], days=1, min_keep=3)
        self.assertEqual(len(out), 3)
        self.assertNotIn('20260201T020000Z', out)

    def test_gfs_monthly(self):
        out = self.plan([(t, True) for t in self.TS], km=3)
        kept = sorted(set(self.TS) - set(out))
        self.assertEqual(kept, ['20260115T020000Z', '20260215T020000Z', '20260301T020000Z'])

    def test_failed_backups_never_count(self):
        bs = [('20260301T020000Z', False), ('20260215T020000Z', True), ('20260201T020000Z', True)]
        out = self.plan(bs, days=1, min_keep=1)
        self.assertNotIn('20260301T020000Z', out)      # newer than every good one: kept
        self.assertNotIn('20260215T020000Z', out)      # newest good backup: always kept
        self.assertIn('20260201T020000Z', out)

    def test_zero_days_keeps_everything(self):
        self.assertEqual(self.plan([(t, True) for t in self.TS]), {})


class ReconcileTests(unittest.TestCase):
    """The hardlink invariants: an older snapshot is never modified."""

    def setUp(self):
        self.d = tempfile.mkdtemp()

    def p(self, *a):
        return os.path.join(self.d, *a)

    def write(self, path, data, mtime):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, 'w') as fh:
            fh.write(data)
        os.utime(path, ns=(mtime, mtime))

    def test_snapshot_reconcile(self):
        t0 = H.mtime_ns('2026-01-01T00:00:00Z')
        t1 = H.mtime_ns('2026-01-02T00:00:00Z')
        prev = self.p('prev', 'data')
        for k in ('same.txt', 'changed.txt', 'gone.txt'):
            self.write(os.path.join(prev, k), 'v1', t0)
        rows = {k: (2, t0, 'h-' + k) for k in ('same.txt', 'changed.txt', 'gone.txt')}
        H.write_manifest(self.p('prev', 'manifest.jsonl.gz'), rows, [])
        subprocess.check_call(['cp', '-al', prev, self.p('work')])
        listing = [
            {'Path': 'same.txt', 'Size': 2, 'ModTime': H.ns_str(t0), 'IsDir': False},
            {'Path': 'changed.txt', 'Size': 2, 'ModTime': H.ns_str(t1), 'IsDir': False},
            {'Path': 'new.txt', 'Size': 5, 'ModTime': H.ns_str(t1), 'IsDir': False},
        ]
        json.dump(listing, open(self.p('listing.json'), 'w'))
        os.makedirs(self.p('sd'))
        out = shell_vars(capture(H.cmd_reconcile, 'snapshot', self.p('listing.json'),
                                 self.p('prev', 'manifest.jsonl.gz'), prev, self.p('work'), self.p('sd'), ''))
        self.assertEqual(out['R_DL_COUNT'], '2')
        self.assertTrue(os.path.exists(self.p('work', 'same.txt')))
        self.assertFalse(os.path.exists(self.p('work', 'changed.txt')))   # unlinked, not overwritten
        self.assertFalse(os.path.exists(self.p('work', 'gone.txt')))
        self.assertEqual(open(os.path.join(prev, 'changed.txt')).read(), 'v1')
        self.assertEqual(sorted(H.read_lines(self.p('sd', 'delta.txt'))), ['changed.txt', 'new.txt'])
        self.assertEqual(H.read_lines(self.p('sd', 'deleted.txt')), ['gone.txt'])
        st = H.load_state(self.p('sd'))
        self.assertEqual(st['rows']['same.txt'][2], 'h-same.txt')       # hash inherited via shared inode

    def test_resumed_download_is_kept(self):
        t1 = H.mtime_ns('2026-01-02T00:00:00Z')
        self.write(self.p('work', 'done.bin'), 'abc', t1)                # finished by a killed run
        self.write(self.p('work', 'x.bin.partial'), 'ab', t1)            # temp file of a killed run
        json.dump([{'Path': 'done.bin', 'Size': 3, 'ModTime': H.ns_str(t1), 'IsDir': False}],
                  open(self.p('listing.json'), 'w'))
        os.makedirs(self.p('sd'))
        out = shell_vars(capture(H.cmd_reconcile, 'snapshot', self.p('listing.json'), '', '',
                                 self.p('work'), self.p('sd'), ''))
        self.assertEqual(out['R_DL_COUNT'], '0')
        self.assertFalse(os.path.exists(self.p('work', 'x.bin.partial')))


class ConfigTests(unittest.TestCase):
    def emit(self, path, *mode):
        r = subprocess.run([sys.executable, '-c', 'import sys;sys.argv=["h"]+sys.argv[1:];exec(open(%r).read())' % self.helper]
                           + [mode[0], path] + list(mode[1:]), capture_output=True, text=True, env=self.env)
        self.assertEqual(r.returncode, 0, r.stderr)
        return r.stdout

    def setUp(self):
        text = open(SCRIPT, encoding='utf-8').read()
        m = re.search(r"<<'PYEOF' \|\| true\n(.*?)\nPYEOF\n", text, re.S)
        fd, self.helper = tempfile.mkstemp(suffix='.py')
        os.write(fd, m.group(1).encode())
        os.close(fd)
        self.env = dict(os.environ, MINIO_ACCESS_KEY='ak', MINIO_SECRET_KEY='sk', AWS_ACCESS_KEY_ID='a',
                        AWS_SECRET_ACCESS_KEY='s', OFFSITE_ACCESS_KEY='o', OFFSITE_SECRET_KEY='o')

    def tearDown(self):
        os.unlink(self.helper)

    def test_yaml_and_json_examples_agree(self):
        y = os.path.join(ROOT, 'bucketool.example.yml')
        j = os.path.join(ROOT, 'bucketool.example.json')
        for mode in (('defaults', 'CFG_'), ('names', 'sources'), ('names', 'targets'),
                     ('source', 'media', 'S_'), ('source', 'invoices', 'S_'), ('source', 'minio_all', 'S_'),
                     ('target', 'scratch', 'T_'), ('section', 'offsite', 'O_'), ('section', 'drill', 'D_'),
                     ('section', 'notify', 'N_')):
            self.assertEqual(self.emit(y, *mode), self.emit(j, *mode), mode)

    def test_endpoint_emits_env_not_argv(self):
        out = self.emit(os.path.join(ROOT, 'bucketool.example.yml'), 'endpoint', 'minio_prod', 'SRC', 'E_')
        self.assertIn("export RCLONE_CONFIG_SRC_SECRET_ACCESS_KEY='sk'", out)
        self.assertIn("E_ID='minio.example.com:9000'", out)

    def test_bad_values_are_rejected(self):
        d = tempfile.mkdtemp()
        p = os.path.join(d, 'c.yml')
        for body in ('defaults:\n  format: rar\n', 'defaults:\n  retention_days: soon\n',
                     'endpoints:\n  e: {url: "s3://a:b@h"}\nsources:\n  - name: x\n    endpoint: e\n'):
            open(p, 'w').write(body)
            r = subprocess.run([sys.executable, self.helper, 'defaults', p, 'C_'] if 'sources' not in body
                               else [sys.executable, self.helper, 'source', p, 'x', 'S_'],
                               capture_output=True, text=True)
            self.assertNotEqual(r.returncode, 0, body)

    def test_age_needs_tar_format(self):
        d = tempfile.mkdtemp()
        p = os.path.join(d, 'c.yml')
        open(p, 'w').write('endpoints:\n  e: {url: "s3://a:b@h"}\nsources:\n  - name: x\n    endpoint: e\n'
                           '    bucket: bkt\n    format: zip\n    encrypt: age\n    age_recipients: [age1x]\n')
        r = subprocess.run([sys.executable, self.helper, 'source', p, 'x', 'S_'], capture_output=True, text=True)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn('tar.zst', r.stderr)


class NotifyTests(unittest.TestCase):
    """notify: alert policy + email settings (what the shell gates alerts on)."""

    def setUp(self):
        text = open(SCRIPT, encoding='utf-8').read()
        m = re.search(r"<<'PYEOF' \|\| true\n(.*?)\nPYEOF\n", text, re.S)
        fd, self.helper = tempfile.mkstemp(suffix='.py')
        os.write(fd, m.group(1).encode())
        os.close(fd)
        self.dir = tempfile.mkdtemp()

    def tearDown(self):
        os.unlink(self.helper)

    def emit(self, notify_body):
        p = os.path.join(self.dir, 'c.yml')
        with open(p, 'w', encoding='utf-8') as fh:
            fh.write('defaults: {backup_dir: /tmp/bt-test}\n')
            fh.write(notify_body)
        r = subprocess.run([sys.executable, self.helper, 'section', p, 'notify', 'NOTIFY_'],
                           capture_output=True, text=True)
        return r

    def vars(self, notify_body):
        r = self.emit(notify_body)
        self.assertEqual(r.returncode, 0, r.stderr)
        return shell_assign(r.stdout), r.stderr

    def fails(self, notify_body, *needles):
        r = self.emit(notify_body)
        self.assertNotEqual(r.returncode, 0, 'expected a failure for:\n' + notify_body)
        for needle in needles:
            self.assertIn(needle, r.stderr)
        return r.stderr

    # ---- status list ----
    def test_status_defaults_and_aliases(self):
        v, _ = self.vars('notify:\n  status: [success, errors, warnings]\n')
        self.assertEqual(v['NOTIFY_STATUS'], ['ok', 'failed', 'warning'])
        v, _ = self.vars('notify:\n  status: ["failed"]\n')
        self.assertEqual(v['NOTIFY_STATUS'], ['failed'])

    def test_status_order_normalised_and_deduped(self):
        v, _ = self.vars('notify:\n  status: [warning, failed, error, fail]\n')
        self.assertEqual(v['NOTIFY_STATUS'], ['failed', 'warning'])

    def test_on_success_back_compat(self):
        v, _ = self.vars('notify:\n  on_success: true\n')
        self.assertEqual(v['NOTIFY_STATUS'], ['ok', 'failed', 'warning'])
        self.assertEqual(v['NOTIFY_ON_SUCCESS'], 'true')
        v, _ = self.vars('notify:\n  on_success: false\n')
        self.assertEqual(v['NOTIFY_STATUS'], ['failed', 'warning'])
        # status wins when both are written
        v, _ = self.vars('notify:\n  on_success: true\n  status: [failed]\n')
        self.assertEqual(v['NOTIFY_STATUS'], ['failed'])
        self.assertEqual(v['NOTIFY_ON_SUCCESS'], 'false')
        # and writing ok in status sets the legacy flag, for configs that read it back
        v, _ = self.vars('notify:\n  status: [ok]\n')
        self.assertEqual(v['NOTIFY_ON_SUCCESS'], 'true')

    def test_only_scheduled_defaults_on(self):
        v, _ = self.vars('notify:\n  webhook: ""\n')
        self.assertEqual(v['NOTIFY_ONLY_SCHEDULED'], 'true')
        v, _ = self.vars('notify:\n  only_scheduled: false\n')
        self.assertEqual(v['NOTIFY_ONLY_SCHEDULED'], 'false')

    def test_bare_on_key_says_use_status(self):
        err = self.fails('notify:\n  on: [failed]\n', 'status:')
        self.assertIn('notify', err)

    def test_unknown_notify_setting(self):
        self.fails('notify:\n  webook: "x"\n', 'unknown setting')

    def test_status_rejects_nonsense(self):
        self.fails('notify:\n  status: [maybe]\n', 'is not a status')

    # ---- email settings ----
    def test_email_flattened_to_shell_vars(self):
        v, _ = self.vars(
            'notify:\n  email:\n'
            '    to: [ops@a.com, oncall@a.com]\n    cc: dba@a.com\n'
            '    from: me@a.com\n    from_name: Backups (host01)\n'
            '    subject_prefix: "[bucketool]"\n    smtplib: smtp.a.com:587\n'
            '    username: user\n    password_env: SMTP_PASSWORD\n')
        self.assertEqual(v['NOTIFY_EMAIL_ENABLED'], 'true')      # implied by to + smtplib
        self.assertEqual(v['NOTIFY_EMAIL_TO'], ['ops@a.com', 'oncall@a.com'])
        self.assertEqual(v['NOTIFY_EMAIL_CC'], ['dba@a.com'])
        self.assertEqual(v['NOTIFY_EMAIL_FROM'], 'me@a.com')
        self.assertEqual(v['NOTIFY_EMAIL_SMTPLIB'], 'smtp.a.com:587')
        self.assertEqual(v['NOTIFY_EMAIL_SMTP_TLS'], 'false')
        self.assertEqual(v['NOTIFY_EMAIL_STARTTLS'], 'true')
        self.assertEqual(v['NOTIFY_EMAIL_TIMEOUT'], '20')
        self.assertEqual(v['NOTIFY_EMAIL_ONLY_SCHEDULED'], 'true')

    def test_email_disabled_by_default(self):
        v, _ = self.vars('notify:\n  webhook: ""\n')
        self.assertEqual(v['NOTIFY_EMAIL_ENABLED'], 'false')
        self.assertEqual(v['NOTIFY_EMAIL_TO'], [])

    def test_email_address_deduped_case_insensitively(self):
        v, _ = self.vars('notify:\n  email:\n    to: [a@x.com, A@x.com]\n    cc: [a@x.com, b@x.com]\n'
                         '    smtplib: h:25\n')
        self.assertEqual(v['NOTIFY_EMAIL_TO'], ['a@x.com'])
        self.assertEqual(v['NOTIFY_EMAIL_CC'], ['b@x.com'])

    def test_tls_follows_the_server_string(self):
        for smtplib, host, tls in (('smtp.a.com:465', 'smtp.a.com:465', 'true'),
                                   ('smtp.a.com:587', 'smtp.a.com:587', 'false'),
                                   ('smtp.a.com', 'smtp.a.com:587', 'false'),
                                   ('smtps://smtp.a.com', 'smtp.a.com:465', 'true'),
                                   ('smtp://smtp.a.com:465', 'smtp.a.com:465', 'false'),
                                   ('smtp+tls://smtp.a.com:25', 'smtp.a.com:25', 'true'),
                                   ('[::1]:2525', '[::1]:2525', 'false')):
            v, _ = self.vars('notify:\n  email: {to: [a@x.com], smtplib: "%s"}\n' % smtplib)
            self.assertEqual(v['NOTIFY_EMAIL_SMTPLIB'], host, smtplib)
            self.assertEqual(v['NOTIFY_EMAIL_SMTP_TLS'], tls, smtplib)

    def test_email_enabled_without_recipient_or_server(self):
        self.fails('notify:\n  email:\n    enabled: true\n    smtplib: h:25\n', 'no recipient')
        self.fails('notify:\n  email:\n    enabled: true\n    to: [a@x.com]\n', 'smtplib is empty')

    def test_email_rejects_bad_input(self):
        self.fails('notify:\n  email:\n    to: [not-an-address]\n    smtplib: h:25\n', 'not an email address')
        self.fails('notify:\n  email: {to: [a@x.com], smtplib: "ftp://h"}\n', 'unknown scheme')
        self.fails('notify:\n  email: {to: [a@x.com], smtplib: "h:99999"}\n', 'out of range')
        self.fails('notify:\n  email: {to: [a@x.com], smtplib: h:25, timeout: 900}\n', 'out of range')
        self.fails('notify:\n  email: {to: [a@x.com], smtplib: h:25, timeout: "soon"}\n', 'not a number')
        self.fails('notify:\n  email:\n    to: [a@x.com]\n    smptplib: h:25\n', 'unknown setting')

    def test_pasted_password_in_password_env_is_not_echoed(self):
        secret = 'hunter2-super-secret'
        err = self.fails('notify:\n  email:\n    to: [a@x.com]\n    smtplib: h:25\n'
                         '    password_env: "%s"\n' % secret, 'must be the NAME of a variable')
        self.assertNotIn(secret, err)

    def test_email_only_scheduled_override(self):
        v, _ = self.vars('notify:\n  only_scheduled: true\n'
                         '  email: {to: [a@x.com], smtplib: h:25, only_scheduled: false}\n')
        self.assertEqual(v['NOTIFY_ONLY_SCHEDULED'], 'true')
        self.assertEqual(v['NOTIFY_EMAIL_ONLY_SCHEDULED'], 'false')

    def test_from_defaults_to_first_recipient(self):
        v, err = self.vars('notify:\n  email: {to: [a@x.com, b@x.com], smtplib: h:25}\n')
        self.assertEqual(v['NOTIFY_EMAIL_FROM'], 'a@x.com')
        self.assertIn('no "from" address', err)

    def test_helper_survives_without_email_section(self):
        # the emit shape the shell relies on must stay in place
        v, _ = self.vars('notify:\n  webhook: https://h/x\n  healthcheck_url: https://hc/y\n')
        self.assertEqual(v['NOTIFY_WEBHOOK'], 'https://h/x')
        self.assertEqual(v['NOTIFY_HEALTHCHECK_URL'], 'https://hc/y')
        self.assertEqual(v['NOTIFY_EMAIL_ENABLED'], 'false')

    def test_mini_yaml_parses_the_example_notify(self):
        # hosts without PyYAML read the example with the in-house parser; the
        # nested email block and its comments must survive it unchanged
        with open(os.path.join(ROOT, 'bucketool.example.yml'), encoding='utf-8') as fh:
            cfg = H.mini_yaml(fh.read())
        node = dict(H.SECTION_DEFAULTS['notify'])
        node.update(cfg.get('notify') or {})
        out = shell_vars(capture(H.alert_policy, cfg, node))
        self.assertEqual(out['NOTIFY_EMAIL_ENABLED'], 'false')
        self.assertEqual(out['NOTIFY_EMAIL_PASSWORD_ENV'], 'SMTP_PASSWORD')
        self.assertEqual(out['NOTIFY_EMAIL_SUBJECT_PREFIX'], '[bucketool]')

    def shell_gate(self, funcs, body, env=None, tty=False):
        """Run the extracted alert-gating shell functions under bash."""
        pre = ('VERBOSE=false\nlog() { :; }\nwarn() { :; }\n'
               "NOTIFY_STATUS=('failed' 'warning')\nNOTIFY_ONLY_SCHEDULED=true\n")
        script = pre + funcs + '\n' + body + '\n'
        args = ['bash', '-c', script]
        if tty:
            # `script` runs the command on a fresh pty; nothing may redirect
            # inside it or the child would no longer see a terminal
            args = ['script', '-qec', script, '/dev/null']
        return subprocess.run(args, capture_output=True, text=True,
                              env=dict(os.environ, **(env or {}))).returncode

    def test_manual_runs_do_not_alert(self):
        text = open(SCRIPT, encoding='utf-8').read()
        funcs = text[text.index('scheduled_run() {'):text.index('mail_alert() {')]
        env = {k: v for k, v in os.environ.items() if k != 'BUCKETOOL_SCHEDULED'}
        # a cron-like run (no terminal): scheduled, and failed/warning alert, ok does not
        self.assertEqual(self.shell_gate(funcs, 'scheduled_run', env), 0)
        self.assertEqual(self.shell_gate(funcs, 'alert_allowed failed', env), 0)
        self.assertEqual(self.shell_gate(funcs, 'alert_allowed warning', env), 0)
        self.assertEqual(self.shell_gate(funcs, 'alert_allowed ok', env), 1)
        # BUCKETOOL_SCHEDULED=0 forces the manual answer: nothing alerts
        self.assertEqual(self.shell_gate(funcs, 'alert_allowed failed', dict(env, BUCKETOOL_SCHEDULED='0')), 1)
        # BUCKETOOL_SCHEDULED=1 forces scheduled even with a terminal
        self.assertEqual(self.shell_gate(funcs, 'alert_allowed failed', dict(env, BUCKETOOL_SCHEDULED='1'), tty=True), 0)
        # a real terminal with no override is a manual run: silent
        self.assertEqual(self.shell_gate(funcs, 'alert_allowed failed', env, tty=True), 1)


class ManifestTests(unittest.TestCase):
    def test_roundtrip_and_markers(self):
        d = tempfile.mkdtemp()
        p = os.path.join(d, 'm.jsonl.gz')
        rows = {'b': (1, H.mtime_ns('2026-01-01T00:00:00Z'), 'hb'), 'a\tb': (2, 5, 'ha')}
        H.write_manifest(p, rows, ['dir/'])
        got, markers = H.load_manifest(p)
        self.assertEqual(got, rows)
        self.assertEqual(markers, ['dir/'])
        with gzip.open(p, 'rt') as fh:
            self.assertEqual(json.loads(fh.readline())['k'], 'a\tb')   # sorted, tab survives


class EnterpriseTests(unittest.TestCase):
    def test_secret_from_command(self):
        self.assertEqual(H.secret_from_cmd('endpoint x', 'secret_key_cmd', 'printf "s3cret\\n"'), 's3cret')

    def test_secret_command_failure_never_prints_output(self):
        err = io.StringIO()
        with self.assertRaises(SystemExit), contextlib.redirect_stderr(err):
            H.secret_from_cmd('endpoint x', 'secret_key_cmd', 'sh -c "echo TOPSECRET; exit 3"')
        self.assertIn('exited 3', err.getvalue())
        self.assertNotIn('TOPSECRET', err.getvalue())

    def test_secret_cmd_takes_precedence(self):
        e = {'name': 'x', 'secret_key': 'plain', 'secret_key_cmd': 'echo fromcmd'}
        self.assertEqual(H._secret(e, ('secret_key',), 'secret_key_env', 'secret_key_file'), 'fromcmd')

    def test_xml_settings(self):
        body = ('<ObjectLockConfiguration><ObjectLockEnabled>Enabled</ObjectLockEnabled><Rule><DefaultRetention>'
                '<Mode>COMPLIANCE</Mode><Days>30</Days></DefaultRetention></Rule></ObjectLockConfiguration>')
        self.assertEqual(H._xml_text(body, 'Mode'), 'COMPLIANCE')
        self.assertEqual(H._xml_text(body, 'Days'), '30')
        self.assertEqual(H._xml_text('<VersioningConfiguration/>', 'Status'), '')

    def test_status_and_audit(self):
        d = tempfile.mkdtemp()
        b = os.path.join(d, 'media', '20261201T010000Z')
        os.makedirs(b)
        json.dump({'verify': 'quick-ok', 'objects': 3, 'bytes': 10, 'format': 'snapshot',
                   'finished_epoch': int(__import__('time').time()) - 3600}, open(os.path.join(b, 'meta.json'), 'w'))
        os.makedirs(os.path.join(d, 'reports'))
        open(os.path.join(d, 'reports', 'drill_media_20261202T050000Z.txt'), 'w').write('result:  PASS\n')
        st = H.build_status(d, 'host1', '9.9')
        lab = st['labels'][0]
        self.assertEqual((lab['label'], lab['last_good'], lab['drill']['result']), ('media', '20261201T010000Z', 'PASS'))
        self.assertTrue(3500 < lab['last_good_age_s'] < 3700)
        ev = os.path.join(d, 'ev.jsonl')
        H.cmd_event(ev, ['type=backup', 'objects=3'])
        log = os.path.join(d, 'audit', 'a.jsonl')
        H.cmd_audit(log, ev, ['command=backup', 'exit=0', 'user=ops'])
        rec = json.loads(open(log).read())
        self.assertEqual((rec['command'], rec['exit'], rec['events'][0]['objects']), ('backup', 0, 3))


class V13Tests(unittest.TestCase):
    def test_vpath_is_flat_and_safe(self):
        p = H.vpath('a/../b c', 'v/1..x')
        self.assertTrue(p.startswith('versions/'))
        self.assertEqual(p.count('/'), 3)
        self.assertNotIn('..', p.split('/')[-1].replace('..', '__') if False else p.split('/')[2])
        self.assertEqual(H.vpath('k', 'abc'), H.vpath('k', 'abc'))

    def test_tags_xml(self):
        body = ('<?xml version="1.0"?><Tagging xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><TagSet>'
                '<Tag><Key>team</Key><Value>ops</Value></Tag><Tag><Key>e&amp;v</Key><Value></Value></Tag>'
                '</TagSet></Tagging>')
        self.assertEqual(H._parse_tags(body), {'team': 'ops', 'e&v': ''})

    def test_shard_plan_partitions_folders(self):
        folders = ['f%d' % i for i in range(40)]

        def plan(shard):
            import contextlib
            old = sys.stdin
            sys.stdin = io.StringIO('\n'.join(folders) + '\n')
            try:
                out = capture(H.cmd_shard_plan, 'src', '', shard)
            finally:
                sys.stdin = old
            return [l.split('\x1f') for l in out.splitlines()]
        a, b, c = plan('1/3'), plan('2/3'), plan('3/3')
        labels = [r[0] for r in a + b + c]
        self.assertEqual(len(labels), 41)                    # every folder once, plus the root label
        self.assertEqual(len(set(labels)), 41)
        self.assertEqual([r[0] for r in a if r[2] == '1'], ['src__root'])
        self.assertEqual(plan('2/3'), b)                      # deterministic

    def test_split_label_is_dir_safe(self):
        self.assertEqual(H.split_label('s', 'photos'), 's__photos')
        lab = H.split_label('s', 'sp ace/../.x')
        self.assertTrue(H.NAME_RE.match(lab.split('__', 1)[1]))


if __name__ == '__main__':
    unittest.main(verbosity=1)
