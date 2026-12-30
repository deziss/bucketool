#!/usr/bin/env bash
#
# bucketool.sh — S3 / MinIO bucket backup, restore and verify
#
# Description: Config-driven (YAML or JSON) backup tool for any S3-compatible
#              object store (AWS S3, MinIO, Ceph, R2, Wasabi, Garage, ...).
#              Backups land on local disk as hardlinked incremental snapshots
#              or as tar.zst / tar.gz / zip archives, each with a manifest that
#              drives verification, restore checks, retention and off-site copy.
# Usage:       ./bucketool.sh <command> [options]     (run with -h for full help)
# Prereqs:     bash 4+, python3, GNU coreutils/tar, flock, and either rclone
#              >= 1.66 or docker. Optional: zstd, pigz, age, curl.
#
# Copyright (C) 2026 Anshu Kushwaha
#
# This program is free software: you can redistribute it and/or modify it under
# the terms of the GNU Affero General Public License as published by the Free
# Software Foundation, either version 3 of the License, or (at your option) any
# later version.
#
# This program is distributed in the hope that it will be useful, but WITHOUT
# ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS
# FOR A PARTICULAR PURPOSE.  See the GNU Affero General Public License for more
# details: <https://www.gnu.org/licenses/>.
#
set -Eeuo pipefail
umask 077

readonly BUCKETOOL_VERSION="1.3.0"
SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_NAME SCRIPT_DIR
SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s/%s' "$SCRIPT_DIR" "$SCRIPT_NAME")"
BUCKETOOL_REPO="${BUCKETOOL_REPO:-deziss/bucketool}"
BUCKETOOL_UPDATE_CHANNEL="${BUCKETOOL_UPDATE_CHANNEL:-release}"
BUCKETOOL_UPDATE_URL="${BUCKETOOL_UPDATE_URL:-}"
readonly RCLONE_MIN="1.66.0"

# ===========================================================================
#  Embedded helper: config parsing + backup engine (python3 stdlib only)
# ===========================================================================
read -r -d '' BUCKETOOL_PY <<'PYEOF' || true
#!/usr/bin/env python3
# bucketool helper: config parsing and the backup engine (listing diff, reconcile,
# hashing, manifests, verify, retention, archives). Called by bucketool.sh.
import sys, os, re, json, gzip, hashlib, fnmatch, stat, time, calendar
import urllib.parse, tarfile, zipfile
from concurrent.futures import ThreadPoolExecutor

PROG = 'bucketool'
TS_RE = re.compile(r'^\d{8}T\d{6}Z$')


def die(msg, code=1):
    sys.stderr.write('%s: %s\n' % (PROG, msg))
    sys.exit(code)


def warn(msg):
    sys.stderr.write('%s: warning: %s\n' % (PROG, msg))


# ---------- minimal YAML subset parser (used only when PyYAML is absent) ----------
def _split_flow(s):
    out, buf, q, depth = [], '', None, 0
    for ch in s:
        if q:
            buf += ch
            if ch == q:
                q = None
        elif ch in '"\'':
            q = ch; buf += ch
        elif ch in '[{':
            depth += 1; buf += ch
        elif ch in ']}':
            depth -= 1; buf += ch
        elif ch == ',' and depth == 0:
            out.append(buf); buf = ''
        else:
            buf += ch
    if buf.strip():
        out.append(buf)
    return out


def _scalar(s):
    s = s.strip()
    if len(s) >= 2 and s[0] == s[-1] and s[0] in '"\'':
        return s[1:-1]
    if s in ('', '~', 'null', 'Null', 'NULL'):
        return None
    if s in ('true', 'True', 'TRUE', 'yes', 'on'):
        return True
    if s in ('false', 'False', 'FALSE', 'no', 'off'):
        return False
    if re.fullmatch(r'-?\d+', s):
        return int(s)
    if re.fullmatch(r'-?\d+\.\d+', s):
        return float(s)
    if s.startswith('[') and s.endswith(']'):
        inner = s[1:-1].strip()
        return [_scalar(x) for x in _split_flow(inner)] if inner else []
    if s.startswith('{') and s.endswith('}'):
        inner = s[1:-1].strip()
        d = {}
        for part in (_split_flow(inner) if inner else []):
            k, _, v = part.partition(':')
            d[k.strip().strip('"\'')] = _scalar(v)
        return d
    return s


def _strip_comment(line):
    q = None
    for i, ch in enumerate(line):
        if q:
            if ch == q:
                q = None
        elif ch in '"\'':
            q = ch
        elif ch == '#' and (i == 0 or line[i - 1] in ' \t'):
            return line[:i]
    return line


def _tokens(text):
    out = []
    for raw in text.splitlines():
        line = _strip_comment(raw).rstrip()
        if not line.strip() or line.strip() in ('---', '...'):
            continue
        indent = len(line) - len(line.lstrip(' '))
        out.append((indent, line.strip()))
    return out


def _parse(lines, i, indent):
    if i >= len(lines):
        return None, i
    _, first = lines[i]
    if first == '-' or first.startswith('- '):
        arr = []
        while i < len(lines):
            ind, content = lines[i]
            if ind != indent or not (content == '-' or content.startswith('- ')):
                break
            rest = content[2:].strip() if content.startswith('- ') else ''
            if rest == '':
                i += 1
                if i < len(lines) and lines[i][0] > ind:
                    child, i = _parse(lines, i, lines[i][0])
                    arr.append(child)
                else:
                    arr.append(None)
            elif re.match(r'^[^:\[{]+:(\s|$)', rest):
                sub = [(ind + 2, rest)]
                j = i + 1
                while j < len(lines) and lines[j][0] > ind:
                    sub.append(lines[j]); j += 1
                obj, _ = _parse(sub, 0, ind + 2)
                arr.append(obj); i = j
            else:
                arr.append(_scalar(rest)); i += 1
        return arr, i
    d = {}
    while i < len(lines):
        ind, content = lines[i]
        if ind < indent:
            break
        if ind > indent:
            die('config: cannot parse the line "%s" (indentation?) — install PyYAML or fix the YAML' % content)
        m = re.match(r'^("[^"]*"|\'[^\']*\'|[^:]+):\s*(.*)$', content)
        if not m:
            i += 1; continue
        k = m.group(1).strip().strip('"\'')
        v = m.group(2).strip()
        if v == '':
            nxt = i + 1
            if nxt < len(lines) and (lines[nxt][0] > ind or
                                     (lines[nxt][0] == ind and (lines[nxt][1] == '-' or lines[nxt][1].startswith('- ')))):
                child, i = _parse(lines, nxt, lines[nxt][0])
                d[k] = child
            else:
                d[k] = None; i += 1
        else:
            d[k] = _scalar(v); i += 1
    return d, i


def mini_yaml(text):
    obj, _ = _parse(_tokens(text), 0, 0)
    return obj if obj is not None else {}


def load_cfg(path):
    with open(path, 'r', encoding='utf-8') as fh:
        text = fh.read()
    stripped = text.lstrip()
    if stripped.startswith('{') or path.endswith('.json'):
        return json.loads(text)
    try:
        import yaml  # noqa
        return yaml.safe_load(text) or {}
    except ImportError:
        return mini_yaml(text)


# ---------- env handling ----------
ENVRE = re.compile(r'\$\{([A-Za-z_][A-Za-z0-9_]*)(?::-([^}]*))?\}')


def load_env_file(path):
    if not os.path.isfile(path):
        warn('env_file not found: %s' % path)
        return
    with open(path, 'r', encoding='utf-8') as fh:
        for line in fh:
            line = line.strip()
            if not line or line.startswith('#'):
                continue
            if line.startswith('export '):
                line = line[7:].strip()
            if '=' not in line:
                continue
            k, v = line.split('=', 1)
            k = k.strip(); v = v.strip()
            if len(v) >= 2 and v[0] == v[-1] and v[0] in '"\'':
                v = v[1:-1]
            os.environ.setdefault(k, v)


def expand(val):
    if not isinstance(val, str):
        return val

    def sub(m):
        name, default = m.group(1), m.group(2)
        if name in os.environ:
            return os.environ[name]
        if default is not None:
            return default
        warn('${%s} is not set (expanded to empty)' % name)
        return ''
    return ENVRE.sub(sub, val)


def deep_expand(o):
    if isinstance(o, dict):
        return {k: deep_expand(v) for k, v in o.items()}
    if isinstance(o, list):
        return [deep_expand(v) for v in o]
    return expand(o)


# ---------- shell emission ----------
def q(v):
    if v is None:
        return "''"
    if isinstance(v, bool):
        v = 'true' if v else 'false'
    return "'" + str(v).replace("'", "'\\''") + "'"


def emit(name, value):
    if isinstance(value, (list, tuple)):
        print('%s=(%s)' % (name, ' '.join(q(x) for x in value)))
    else:
        print('%s=%s' % (name, q(value)))


# ---------- config model ----------
DEFAULTS = {
    'backup_dir': '/backup/s3',
    'log_file': '',
    'format': 'snapshot',
    'compression_level': 6,
    'zstd_long': True,
    'cache': 'keep',
    'hash_workers': 4,
    'verify': 'quick',
    'retention_days': 30,
    'retention_min_keep': 3,
    'keep_daily': 0,
    'keep_weekly': 0,
    'keep_monthly': 0,
    'keep_yearly': 0,
    'transfers': 16,
    'checkers': 32,
    'bwlimit': '',
    'max_size': '',
    'min_free_space': '10%',
    'timeout': 14400,
    'lock_wait': 3600,
    'part_max_age_days': 7,
    'metadata': True,
    'tags': False,
    'acls': False,
    'versions': False,
    'versions_keep': 0,
    'versions_max_age_days': 0,
    'split': 'none',
    'shard': '',
    'parallel': 1,
    'meta_workers': 16,
    'log_format': 'text',
    'audit_log': '',
    'max_delete_percent': 50,
    'rclone': 'auto',
    'rclone_image': 'rclone/rclone:1.75.2@sha256:2687085f718d3c628f7fdfb77c52a1d344332aed543110bb88088f2c70d43eb5',
    'rclone_flags': [],
    'engine': 'rclone',
    'aws_image': 'amazon/aws-cli:2.40.2@sha256:acc32af784911165a8e78b63950625d174ba79b800a66a436c974689c87cd755',
    'encrypt': 'none',
    'age_recipients': [],
    'age_recipients_file': '',
    'age_identity_file': '',
}
CHOICES = {
    'format': ('snapshot', 'tar.zst', 'tar.gz', 'zip'),
    'verify': ('none', 'quick', 'full'),
    'cache': ('keep', 'drop'),
    'encrypt': ('none', 'age'),
    'rclone': ('auto', 'native', 'docker'),
    'engine': ('rclone', 'aws'),
    'log_format': ('text', 'json'),
    'split': ('none', 'prefix'),
}
INTS = ('compression_level', 'hash_workers', 'retention_days', 'retention_min_keep', 'keep_daily',
        'keep_weekly', 'keep_monthly', 'keep_yearly', 'transfers', 'checkers', 'timeout',
        'lock_wait', 'part_max_age_days', 'max_delete_percent', 'versions_keep', 'versions_max_age_days',
        'parallel', 'meta_workers')
BOOLS = ('zstd_long', 'metadata', 'tags', 'acls', 'versions')
LISTS = ('age_recipients', 'rclone_flags')
OVERRIDABLE = ('tags', 'acls', 'versions', 'versions_keep', 'versions_max_age_days', 'split', 'shard', 'parallel',
               'meta_workers',
               'format', 'compression_level', 'zstd_long', 'metadata', 'cache', 'verify', 'retention_days',
               'retention_min_keep', 'keep_daily', 'keep_weekly', 'keep_monthly', 'keep_yearly',
               'transfers', 'checkers', 'bwlimit', 'max_size', 'encrypt', 'age_recipients',
               'age_recipients_file', 'hash_workers')
NAME_RE = re.compile(r'^[A-Za-z0-9][A-Za-z0-9._-]*$')
BUCKET_RE = re.compile(r'^[A-Za-z0-9][A-Za-z0-9._-]*$')


def as_bool(v, where):
    if isinstance(v, bool):
        return v
    if v is None:
        return False
    s = str(v).strip().lower()
    if s in ('true', 'yes', 'on', '1'):
        return True
    if s in ('false', 'no', 'off', '0', ''):
        return False
    die('%s: expected true or false, got %r' % (where, v))


def as_list(v):
    if v in (None, ''):
        return []
    if isinstance(v, (list, tuple)):
        return [str(x) for x in v if x not in (None, '')]
    return [str(v)]


def norm_settings(d, where):
    out = {}
    for k, v in d.items():
        if k in INTS:
            try:
                v = int(str(v).strip())
            except ValueError:
                die('%s.%s must be a whole number (got %r)' % (where, k, v))
            if v < 0:
                die('%s.%s must not be negative' % (where, k))
        elif k in BOOLS:
            v = as_bool(v, '%s.%s' % (where, k))
        elif k in CHOICES:
            v = '' if v is None else str(v).strip().lower()
            if v not in CHOICES[k]:
                die('%s.%s must be one of %s (got %r)' % (where, k, ' | '.join(CHOICES[k]), v))
        elif k in LISTS:
            v = as_list(v)
        elif v is None:
            v = ''
        out[k] = v
    return out


def effective_defaults(cfg):
    node = cfg.get('defaults') or {}
    if not isinstance(node, dict):
        die('defaults: must be a mapping')
    for k in node:
        if k not in DEFAULTS:
            warn('defaults.%s is not a known setting (typo?)' % k)
    d = dict(DEFAULTS)
    d.update(norm_settings({k: v for k, v in node.items() if k in DEFAULTS}, 'defaults'))
    return d


def entries(cfg, section):
    node = cfg.get(section)
    if node is None:
        return []
    out = []
    if isinstance(node, dict):
        for k, v in node.items():
            e = dict(v or {})
            e.setdefault('name', k)
            out.append(e)
    elif isinstance(node, list):
        out = [dict(e) for e in node if isinstance(e, dict)]
    else:
        die('%s: must be a list or a mapping' % section)
    for e in out:
        n = e.get('name')
        if n is None or not NAME_RE.match(str(n)):
            die('%s: every entry needs a name of letters, digits, ".", "_" or "-" (got %r)' % (section, n))
        e['name'] = str(n)
        if section == 'sources' and e['name'] in ('reports',):
            die('sources: "%s" is a reserved name' % e['name'])
    return out


def find(cfg, section, name):
    for e in entries(cfg, section):
        if e['name'] == name:
            return e
    die('"%s" is not defined under %s:' % (name, section))


# ---------- endpoints ----------
def parse_s3_url(url):
    url = url.strip()
    scheme, sep, rest = url.partition('://')
    if not sep:
        die('not an S3 URL: %s' % url)
    scheme = scheme.lower()
    if scheme not in ('s3', 'http', 'https'):
        die('unsupported URL scheme %r (use s3://, https:// or http://)' % scheme)
    userinfo, _, hostpart = rest.rpartition('@') if '@' in rest else ('', '', rest)
    hostport, _, query = hostpart.partition('?')
    hostport = hostport.split('/')[0]
    params = dict(urllib.parse.parse_qsl(query)) if query else {}
    ak = sk = ''
    if userinfo:
        a, _, s = userinfo.partition(':')
        ak, sk = urllib.parse.unquote(a), urllib.parse.unquote(s)
    tls = params.pop('tls', params.pop('secure', None))
    if scheme == 'http':
        secure = False
    elif scheme == 'https':
        secure = True
    else:
        secure = True if tls is None else as_bool(tls, 'url tls')
    out = {'endpoint': (('https://' if secure else 'http://') + hostport) if hostport else '',
           'access_key': ak, 'secret_key': sk}
    for k in ('provider', 'region', 'path_style', 'env_auth', 'engine'):
        if k in params:
            out[k] = params.pop(k)
    out['options'] = params
    return out


def secret_from_cmd(owner, key, cmd):
    """Run a configured command and return its stdout as the secret (never printed)."""
    import shlex
    import subprocess
    try:
        argv = shlex.split(str(cmd))
    except ValueError as x:
        die('%s: %s cannot be parsed: %s' % (owner, key, x))
    if not argv:
        die('%s: %s is empty' % (owner, key))
    try:
        r = subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           timeout=60, check=False)
    except FileNotFoundError:
        die('%s: %s: command not found: %s' % (owner, key, argv[0]))
    except subprocess.TimeoutExpired:
        die('%s: %s: %s did not finish within 60 s' % (owner, key, argv[0]))
    if r.returncode != 0:
        # its output is not shown: a secrets tool may print the secret on either stream
        die('%s: %s: %s exited %d (run it by hand to see why)' % (owner, key, argv[0], r.returncode))
    out = r.stdout.decode('utf-8', 'replace').strip()
    if not out:
        die('%s: %s: %s printed nothing' % (owner, key, argv[0]))
    return out


def _secret(e, keys, envkey, filekey, quiet=False):
    v = None
    cmdkey = envkey[:-4] + '_cmd'
    if e.get(cmdkey):
        return secret_from_cmd('endpoint %s' % e['name'], cmdkey, e[cmdkey])
    for a in keys:
        if e.get(a) not in (None, ''):
            v = str(e[a]); break
    if e.get(envkey):
        name = str(e[envkey])
        if not re.match(r'^[A-Za-z_][A-Za-z0-9_]*$', name) or (name not in os.environ and name.lower() == name):
            # most likely the secret itself was pasted here: never echo it
            die('endpoint %s: %s must be the NAME of a variable in env_file (e.g. MINIO_SECRET_KEY), '
                'not the key itself — put the value in the env file, or use %s: instead'
                % (e['name'], envkey, envkey[:-4]))
        if name not in os.environ:
            warn('endpoint %s: environment variable %s is not set (is env_file loaded?)' % (e['name'], name))
        v = os.environ.get(name, v)
    if e.get(filekey):
        p = os.path.expanduser(str(e[filekey]))
        try:
            with open(p, encoding='utf-8') as fh:
                v = fh.read().strip()
        except OSError as x:
            die('endpoint %s: cannot read %s: %s' % (e['name'], filekey, x))
    return v


def build_endpoint(e, default_engine='rclone', need_creds=True):
    if e.get('name') != 'url':
        check_keys(e, ENDPOINT_KEYS, 'endpoint')
    base = parse_s3_url(str(e['url'])) if e.get('url') else {'options': {}}
    engine = str(e.get('engine') or base.get('engine') or default_engine).strip().lower()
    if engine not in CHOICES['engine']:
        die('endpoint %s.engine must be rclone or aws (got %r)' % (e['name'], engine))
    ep = {
        'name': e['name'],
        'engine': engine,
        'provider': str(e.get('provider') or base.get('provider') or 'Other'),
        'endpoint': str(e.get('endpoint') or e.get('endpoint_url') or base.get('endpoint') or ''),
        'region': str(e.get('region') or base.get('region') or ''),
        'access_key': _secret(e, ('access_key', 'access_key_id'), 'access_key_env', 'access_key_file')
                      or base.get('access_key') or '',
        'secret_key': _secret(e, ('secret_key', 'secret_access_key'), 'secret_key_env', 'secret_key_file')
                      or base.get('secret_key') or '',
        'session_token': _secret(e, ('session_token',), 'session_token_env', 'session_token_file') or '',
        'env_auth': as_bool(e.get('env_auth', base.get('env_auth', False)), 'endpoint %s.env_auth' % e['name']),
        'path_style': e.get('path_style', base.get('path_style')),
        'options': dict(base.get('options') or {}),
    }
    opts = e.get('options') or {}
    if not isinstance(opts, dict):
        die('endpoint %s.options must be a mapping' % e['name'])
    ep['options'].update({str(k): v for k, v in opts.items()})
    if ep['endpoint'] and not re.match(r'^https?://', ep['endpoint']):
        ep['endpoint'] = 'https://' + ep['endpoint']
    if need_creds and not ep['env_auth'] and not (ep['access_key'] and ep['secret_key']):
        die('endpoint %s: no credentials (use access_key_env/secret_key_env, a url with key:secret, '
            'or env_auth: true)' % e['name'])
    return ep


def endpoint_id(ep):
    if ep['endpoint']:
        u = urllib.parse.urlsplit(ep['endpoint'])
        port = u.port or (443 if u.scheme == 'https' else 80)
        return '%s:%s' % ((u.hostname or '').lower(), port)
    return 'aws-%s' % (ep['region'] or 'default')


def emit_endpoint(ep, remote, pfx):
    r = 'RCLONE_CONFIG_%s_' % remote.upper()

    def ex(k, v):
        if isinstance(v, bool):
            v = 'true' if v else 'false'
        print('export %s%s=%s' % (r, k, q(v)))
    ex('TYPE', 's3')
    ex('PROVIDER', ep['provider'])
    if ep['endpoint']:
        ex('ENDPOINT', ep['endpoint'])
    if ep['region']:
        ex('REGION', ep['region'])
    if ep['env_auth']:
        ex('ENV_AUTH', 'true')
    if ep['access_key']:
        ex('ACCESS_KEY_ID', ep['access_key'])
    if ep['secret_key']:
        ex('SECRET_ACCESS_KEY', ep['secret_key'])
    if ep['session_token']:
        ex('SESSION_TOKEN', ep['session_token'])
    if ep['path_style'] not in (None, ''):
        ex('FORCE_PATH_STYLE', as_bool(ep['path_style'], 'path_style'))
    for k, v in sorted(ep['options'].items()):
        if not re.match(r'^[A-Za-z0-9_]+$', k):
            die('endpoint %s: invalid rclone option name %r' % (ep['name'], k))
        ex(k.upper(), v)
    emit(pfx + 'ID', endpoint_id(ep))
    emit(pfx + 'URL', ep['endpoint'] or '(AWS default endpoint)')
    emit(pfx + 'PROVIDER', ep['provider'])
    # for the aws-cli engine: plain shell variables, exported only inside its subshell
    emit(pfx + 'ENGINE', ep['engine'])
    emit(pfx + 'EPURL', ep['endpoint'])
    emit(pfx + 'REGION', ep['region'])
    emit(pfx + 'AK', ep['access_key'])
    emit(pfx + 'SK', ep['secret_key'])
    emit(pfx + 'TOKEN', ep['session_token'])
    emit(pfx + 'ENV_AUTH', ep['env_auth'])
    ps = ep['path_style']
    emit(pfx + 'PATH_STYLE', '' if ps in (None, '') else as_bool(ps, 'path_style'))


# ---------- sources / targets ----------
SOURCE_KEYS = {'name', 'endpoint', 'bucket', 'prefix', 'all_buckets', 'enabled', 'include', 'exclude',
               'include_buckets', 'exclude_buckets'} | set(OVERRIDABLE)
TARGET_KEYS = {'name', 'endpoint', 'bucket', 'prefix', 'create', 'scratch', 'verify'}
ENDPOINT_KEYS = {'access_key_cmd', 'secret_key_cmd', 'session_token_cmd',
                 'name', 'url', 'engine', 'provider', 'endpoint', 'endpoint_url', 'region', 'access_key', 'access_key_id',
                 'access_key_env', 'access_key_file', 'secret_key', 'secret_access_key', 'secret_key_env',
                 'secret_key_file', 'session_token', 'session_token_env', 'session_token_file', 'env_auth',
                 'path_style', 'options'}


def check_keys(e, known, what):
    for k in e:
        if k not in known:
            die('%s %s: unknown setting %r (typo?)' % (what, e['name'], k))


def build_source(cfg, e, d):
    check_keys(e, SOURCE_KEYS, 'source')
    w = 'source %s' % e['name']
    out = {
        'NAME': e['name'],
        'ENDPOINT': str(e.get('endpoint') or ''),
        'BUCKET': str(e.get('bucket') or ''),
        'PREFIX': str(e.get('prefix') or '').strip('/'),
        'ALL_BUCKETS': as_bool(e.get('all_buckets', False), w + '.all_buckets'),
        'ENABLED': as_bool(e.get('enabled', True), w + '.enabled'),
        'INCLUDE': as_list(e.get('include')),
        'EXCLUDE': as_list(e.get('exclude')),
        'INCLUDE_BUCKETS': as_list(e.get('include_buckets')),
        'EXCLUDE_BUCKETS': as_list(e.get('exclude_buckets')),
    }
    if not out['ENDPOINT']:
        die('%s: endpoint is required' % w)
    find(cfg, 'endpoints', out['ENDPOINT'])
    if out['ALL_BUCKETS'] == bool(out['BUCKET']):
        die('%s: set exactly one of bucket: or all_buckets: true' % w)
    if out['BUCKET'] and not BUCKET_RE.match(out['BUCKET']):
        die('%s: invalid bucket name %r' % (w, out['BUCKET']))
    eff = dict(d)
    eff.update(norm_settings({k: e[k] for k in OVERRIDABLE if k in e}, w))
    for k in OVERRIDABLE:
        out[k.upper()] = eff[k]
    if eff['versions'] and eff['format'] != 'snapshot':
        die('%s: versions: true needs format snapshot (got %s)' % (w, eff['format']))
    if eff['shard']:
        m = re.fullmatch(r'\s*(\d+)\s*/\s*(\d+)\s*', str(eff['shard']))
        if not m or not 1 <= int(m.group(1)) <= int(m.group(2)):
            die('%s: shard must look like "1/3" (this host\'s share of N)' % w)
        if eff['split'] != 'prefix':
            die('%s: shard needs split: prefix' % w)
        eff['shard'] = '%d/%d' % (int(m.group(1)), int(m.group(2)))
    if eff['parallel'] < 1:
        eff['parallel'] = 1
    if (eff['tags'] or eff['acls'] or eff['versions']):
        ep = build_endpoint(find(cfg, 'endpoints', out['ENDPOINT']), d['engine'], need_creds=False)
        if ep['env_auth']:
            die('%s: tags, acls and versions need access keys on endpoint %s (env_auth is not supported for them)'
                % (w, out['ENDPOINT']))
    for k in ('tags', 'acls', 'versions', 'versions_keep', 'versions_max_age_days', 'split', 'shard', 'parallel',
              'meta_workers'):
        out[k.upper()] = eff[k]
    if eff['encrypt'] == 'age':
        if not eff['format'].startswith('tar.'):
            die('%s: encrypt: age needs format tar.zst or tar.gz (got %s)' % (w, eff['format']))
        if not eff['age_recipients'] and not eff['age_recipients_file']:
            die('%s: encrypt: age needs age_recipients or age_recipients_file' % w)
    return out


def build_target(cfg, e):
    check_keys(e, TARGET_KEYS, 'target')
    w = 'target %s' % e['name']
    out = {
        'NAME': e['name'],
        'ENDPOINT': str(e.get('endpoint') or ''),
        'BUCKET': str(e.get('bucket') or ''),
        'PREFIX': str(e.get('prefix') or '').strip('/'),
        'CREATE': as_bool(e.get('create', False), w + '.create'),
        'SCRATCH': as_bool(e.get('scratch', False), w + '.scratch'),
        'VERIFY': str(e.get('verify') or ''),
    }
    if not out['ENDPOINT'] or not out['BUCKET']:
        die('%s: endpoint and bucket are required' % w)
    find(cfg, 'endpoints', out['ENDPOINT'])
    if not BUCKET_RE.match(out['BUCKET']):
        die('%s: invalid bucket name %r' % (w, out['BUCKET']))
    if out['VERIFY'] and out['VERIFY'] not in CHOICES['verify']:
        die('%s.verify must be none | quick | full' % w)
    return out


def source_for_label(cfg, label):
    best = None
    for e in entries(cfg, 'sources'):
        if e['name'] == label:
            return e, ''
        split = str(e.get('split') or '').lower() == 'prefix'
        if (as_bool(e.get('all_buckets', False), 'all_buckets') or split) and label.startswith(e['name'] + '_'):
            if best is None or len(e['name']) > len(best['name']):
                best = e
    if best:
        return best, label[len(best['name']) + 1:]
    return None, ''


SECTION_DEFAULTS = {
    'notify': {'webhook': '', 'on_success': False, 'healthcheck_url': '',
               'status': [], 'only_scheduled': True, 'email': {}},
    'metrics': {'textfile_dir': ''},
    'offsite': {'enabled': False, 'endpoint': '', 'bucket': '', 'prefix': '', 'retention_days': 90,
                'require_object_lock': False, 'require_versioning': False},
    'catalog': {'enabled': False, 'endpoint': '', 'bucket': '', 'prefix': 'bucketool-catalog'},
    'drill': {'target': '', 'sources': []},
    'mcp': {'enabled': False, 'listen': '127.0.0.1', 'port': 8765, 'token_env': 'BUCKETOOL_MCP_KEY',
            'token_file': '', 'writes': False},
}


def emit_section(cfg, name, pfx):
    node = dict(SECTION_DEFAULTS[name])
    given = cfg.get(name) or {}
    if not isinstance(given, dict):
        die('%s: must be a mapping' % name)
    node.update(given)
    if name == 'mcp':
        for k in node:
            if k not in SECTION_DEFAULTS['mcp']:
                die('mcp: unknown setting %r (typo?)' % k)
        node['enabled'] = as_bool(node['enabled'], 'mcp.enabled')
        node['writes'] = as_bool(node['writes'], 'mcp.writes')
        if not isinstance(node['port'], int) or isinstance(node['port'], bool) or not 1 <= node['port'] <= 65535:
            die('mcp.port must be a number between 1 and 65535')
        node['listen'] = str(node['listen'])
    if name == 'offsite':
        node['enabled'] = as_bool(node['enabled'], 'offsite.enabled')
        node['prefix'] = str(node.get('prefix') or '').strip('/')
        if node['enabled']:
            if not node['endpoint'] or not node['bucket']:
                die('offsite: endpoint and bucket are required when enabled')
            find(cfg, 'endpoints', str(node['endpoint']))
    if name == 'offsite':
        node['require_object_lock'] = as_bool(node['require_object_lock'], 'offsite.require_object_lock')
        node['require_versioning'] = as_bool(node['require_versioning'], 'offsite.require_versioning')
        for k in node:
            if k not in SECTION_DEFAULTS['offsite']:
                warn('offsite: unknown setting %r ignored (typo?)' % k)
    if name == 'catalog':
        node['enabled'] = as_bool(node['enabled'], 'catalog.enabled')
        node['prefix'] = str(node.get('prefix') or '').strip('/')
        if node['enabled']:
            if not node['endpoint'] or not node['bucket']:
                die('catalog: endpoint and bucket are required when enabled')
            find(cfg, 'endpoints', str(node['endpoint']))
    if name == 'notify':
        alert_policy(cfg, node)
    if name == 'drill':
        node['sources'] = as_list(node.get('sources'))
    for k, v in node.items():
        emit(pfx + k.upper(), v)


# ---------- alert policy (notify: on / only_scheduled / email) ----------
ALERT_STATUSES = ('ok', 'failed', 'warning')
ALIAS = {'ok': 'ok', 'success': 'ok', 'ok*': 'ok',
         'error': 'failed', 'errors': 'failed', 'fail': 'failed', 'failed': 'failed',
         'warning': 'warning', 'warnings': 'warning', 'warn': 'warning'}
EMAIL_RE = re.compile(r'^[^@\s]+@[^@\s]+\.[^@\s]+$')
EMAIL_KEYS = {'enabled', 'to', 'cc', 'bcc', 'from', 'from_name', 'subject_prefix', 'smtplib',
              'username', 'password', 'password_env', 'password_file', 'password_cmd', 'starttls', 'timeout',
              'only_scheduled'}
EMAIL_DEFAULTS = {'enabled': False, 'to': [], 'cc': [], 'bcc': [], 'from': '', 'from_name': '',
                  'subject_prefix': '', 'smtplib': '', 'username': '', 'password': '',
                  'password_env': '', 'password_file': '', 'password_cmd': '', 'starttls': True, 'timeout': 20,
                  'only_scheduled': None}


def _addr(v, where):
    a = str(v).strip()
    if not EMAIL_RE.match(a):
        die('%s: %r is not an email address' % (where, a))
    return a


def _smtp_server(v, where):
    """Accepts host, host:port, smtp://host:port, smtps://host:port.
    No scheme + tls -> 465, with a scheme the scheme wins."""
    raw = str(v).strip()
    scheme, tls = '', None
    if '://' in raw:
        head, raw = raw.split('://', 1)
        scheme = head.strip().lower()
        if scheme not in ('smtp', 'smtps', 'smtp+starttls', 'smtp+tls'):
            die('%s: unknown scheme %r (use smtp://, smtps:// or host:port)' % (where, head))
        tls = scheme in ('smtps', 'smtp+tls')
    raw = raw.rstrip('/')
    host, port = raw, None
    if raw.startswith('['):                       # [::1]:25
        m = re.match(r'^\[([0-9a-fA-F:.]+)\](?::(\d+))?$', raw)
        if not m:
            die('%s: cannot read server %r' % (where, v))
        host, port = m.group(1), m.group(2)
    elif raw.count(':') == 1:
        host, port = raw.split(':', 1)
    elif ':' in raw:
        die('%s: cannot read server %r (expected host or host:port)' % (where, v))
    host = host.strip()
    if not host:
        die('%s: SMTP host is empty' % where)
    if port in (None, ''):
        port = 465 if tls is True else 587
    try:
        port = int(port)
    except ValueError:
        die('%s: port %r is not a number' % (where, port))
    if not 1 <= port <= 65535:
        die('%s: port %d is out of range' % (where, port))
    # no scheme written: 465 is the implicit-TLS port, anything else upgrades with STARTTLS
    if tls is None:
        tls = (port == 465)
    if ':' in host:                                 # IPv6: keep the brackets for host:port
        host = '[%s]' % host
    return '%s:%d' % (host, port), ('true' if tls else 'false')


def _addr_list(node, key, where, seen):
    out = []
    for x in as_list(node.get(key)):
        a = _addr(x, '%s.%s' % (where, key))
        if a.lower() not in seen:
            seen.add(a.lower())
            out.append(a)
    return out


def email_map(node):
    """Validate notify.email and return the flattened settings the sender uses."""
    e = node.get('email') or {}
    if not isinstance(e, dict):
        die('notify.email: must be a mapping')
    for k in e:
        if k not in EMAIL_KEYS:
            die('notify.email: unknown setting %r (typo?)' % k)
    m = dict(EMAIL_DEFAULTS)
    m.update(e)
    m['enabled'] = as_bool(m['enabled'], 'notify.email.enabled')
    m['starttls'] = as_bool(m['starttls'], 'notify.email.starttls')
    # enabled may also be implied by just filling in the settings
    if 'enabled' not in e and not m['enabled']:
        m['enabled'] = bool(m['to'] or m['smtplib'])
    seen = set()
    to = _addr_list(m, 'to', 'notify.email', seen)
    cc = _addr_list(m, 'cc', 'notify.email', seen)
    bcc = _addr_list(m, 'bcc', 'notify.email', seen)
    m['to'], m['cc'], m['bcc'] = to, cc, bcc
    m['from_name'] = str(m['from_name'] or '').strip()
    m['subject_prefix'] = str(m['subject_prefix'] or '').strip()
    m['username'] = str(m['username'] or '').strip()
    m['password'] = str(m['password'] or '')
    m['password_env'] = str(m['password_env'] or '').strip()
    m['password_file'] = str(m['password_file'] or '').strip()
    m['password_cmd'] = str(m.get('password_cmd') or '').strip()
    if m['enabled']:
        if not to:
            die('notify.email: enabled but no recipient — set to: to one address or a list')
    if m['smtplib']:
        m['smtplib'], m['smtp_tls'] = _smtp_server(m['smtplib'], 'notify.email.smtplib')
    else:
        m['smtplib'], m['smtp_tls'] = '', 'false'
    try:
        timeout = int(str(m['timeout']).strip())
    except ValueError:
        die('notify.email.timeout: %r is not a number' % (m['timeout'],))
    if not 1 <= timeout <= 300:
        die('notify.email.timeout: %d is out of range (1-300 seconds)' % timeout)
    m['timeout'] = timeout
    if m['password_env'] and not re.match(r'^[A-Za-z_][A-Za-z0-9_]*$', m['password_env']):
        # most likely the password itself was pasted here: never echo it
        die("notify.email: password_env must be the NAME of a variable in env_file (e.g. SMTP_PASSWORD), "
            "not the password itself — put the value in the env file, or use password: instead")
    if m['enabled'] and m['password_env'] and m['password_env'] not in os.environ:
        warn('notify.email: environment variable %s is not set (is env_file loaded?)' % m['password_env'])
    if m['enabled'] and not m['password'] and not m['password_env'] and not m['password_file'] \
            and not m['password_cmd'] \
            and m['username']:
        warn('notify.email: username is set but no password (password_env / password_file) — sending unauthenticated')
    if m['enabled'] and not m['smtplib']:
        die('notify.email: enabled but smtplib is empty — set it to the server, e.g. smtp.example.com:587')
    frm = str(m['from'] or '').strip()
    if m['enabled'] and not frm:
        frm = m['to'][0]
        warn('notify.email: no "from" address — using the first recipient as the sender')
    m['from'] = _addr(frm, 'notify.email.from') if frm else ''
    if m['only_scheduled'] is None:
        # send_mail() calls this on the raw config node, which has no defaults filled in
        m['only_scheduled'] = node.get('only_scheduled', True) is not False
    else:
        m['only_scheduled'] = as_bool(m['only_scheduled'], 'notify.email.only_scheduled')
    return m


def alert_policy(cfg, node):
    """Normalise notify: into node['status'] and flat NOTIFY_EMAIL_* keys."""
    where = 'notify'
    given = cfg.get('notify') or {}
    for k in given:
        if k not in SECTION_DEFAULTS['notify']:
            if isinstance(k, bool):       # YAML 1.1 parses bare on/off as booleans
                die('%s: %r must be quoted in YAML (write "on" as status:)' % (where, k))
            die('%s: unknown setting %r (typo?)' % (where, k))
    node['on_success'] = as_bool(node.get('on_success', False), where + '.on_success')
    sched = node.get('only_scheduled', True)
    node['only_scheduled'] = True if sched is None else as_bool(sched, where + '.only_scheduled')
    on = [str(x).strip().lower() for x in as_list(node.get('status')) if str(x).strip()]
    for a in on:
        if a not in ALIAS:
            die("%s.status: %r is not a status (ok/success, failed/error, warning)" % (where, a))
    on = [ALIAS[a] for a in on]
    if not on:                                   # back-compat: on_success drives 'ok'
        on = ['ok', 'failed', 'warning'] if node['on_success'] else ['failed', 'warning']
    ordered = [s for s in ALERT_STATUSES if s in on]
    node['status'] = ordered
    node['on_success'] = 'ok' in ordered

    m = email_map(node)
    node.pop('email', None)
    for k, v in m.items():
        emit('NOTIFY_EMAIL_%s' % k.upper(), v)


# ---------- SMTP sender (used by the `send-mail` mode) ----------
def send_mail(cfg, payload_file):
    """Send one alert. Settings come from the config (notify.email), the subject
    and body from a JSON payload file written by the shell. The SMTP password is
    resolved here, from env_file, so it never travels through a command line."""
    import smtplib, ssl
    from email.message import EmailMessage
    from email.utils import formataddr, formatdate, make_msgid

    try:
        with open(payload_file, encoding='utf-8') as fh:
            payload = json.load(fh)
    except (OSError, ValueError) as x:
        die('notify.email: cannot read the mail request: %s' % x)
    notify_node = dict(cfg.get('notify') or {})
    m = email_map(notify_node)
    if not m['enabled']:
        return
    to, cc, bcc = m['to'], m['cc'], m['bcc']
    host, _, port = m['smtplib'].rpartition(':')
    if not host or not port.isdigit():
        die('notify.email: smtplib %r is not host:port' % (m['smtplib'],))
    host = host[1:-1] if host.startswith('[') and host.endswith(']') else host

    password = ''
    if m['password_cmd']:
        password = secret_from_cmd('notify.email', 'password_cmd', m['password_cmd'])
    elif m['password_env']:
        password = os.environ.get(m['password_env'], '')
    elif m['password_file']:
        path = os.path.expanduser(m['password_file'])
        try:
            with open(path, encoding='utf-8') as fh:
                password = fh.read().strip()
        except OSError as x:
            die('notify.email: cannot read password_file: %s' % x.strerror)
    else:
        password = m['password']

    subject = str(payload.get('subject') or 'bucketool report')
    if m['subject_prefix'] and not subject.startswith(m['subject_prefix']):
        subject = m['subject_prefix'] + ' ' + subject
    msg = EmailMessage()
    sender = m['from'] or to[0]
    msg['From'] = formataddr((m['from_name'], sender)) if m['from_name'] else sender
    msg['To'] = ', '.join(to)
    if cc:
        msg['Cc'] = ', '.join(cc)
    msg['Subject'] = subject
    msg['Date'] = formatdate(localtime=True)
    msg['Message-ID'] = make_msgid(domain=sender.rpartition('@')[2] or None)
    msg['X-Mailer'] = 'bucketool ' + str(payload.get('version') or '')
    msg['Auto-Submitted'] = 'auto-generated'
    msg.set_content(str(payload.get('body') or ''))

    tls = m['smtp_tls'] == 'true'
    try:
        ctx = ssl.create_default_context()
        if tls:
            smtp = smtplib.SMTP_SSL(host, int(port), context=ctx, timeout=m['timeout'])
        else:
            smtp = smtplib.SMTP(host, int(port), timeout=m['timeout'])
        with smtp:
            smtp.ehlo()
            if not tls and m['starttls'] and smtp.has_extn('starttls'):
                smtp.starttls(context=ctx)
                smtp.ehlo()
            if m['username']:
                smtp.login(m['username'], password)
            smtp.sendmail(sender, to + cc + bcc, msg.as_string())
    except (smtplib.SMTPException, OSError, ssl.SSLError) as x:
        die('notify.email: sending failed: %s' % (x,))
    sys.stderr.write('bucketool: alert mail sent to ' + ', '.join(to + cc + bcc) + '\n')


# ---------- time helpers ----------
MT_RE = re.compile(r'^(\d{4})-(\d\d)-(\d\d)[T ](\d\d):(\d\d):(\d\d)(?:\.(\d{1,9}))?(Z|[+-]\d\d:?\d\d)?$')


def mtime_ns(s):
    m = MT_RE.match(s or '')
    if not m:
        return 0
    y, mo, d, h, mi, se = (int(x) for x in m.groups()[:6])
    frac = (m.group(7) or '0').ljust(9, '0')
    ns = calendar.timegm((y, mo, d, h, mi, se, 0, 0, 0)) * 10 ** 9 + int(frac)
    tz = m.group(8)
    if tz and tz != 'Z':
        sign = 1 if tz[0] == '+' else -1
        t = tz[1:].replace(':', '')
        ns -= sign * (int(t[:2]) * 3600 + int(t[2:]) * 60) * 10 ** 9
    return ns


def ns_str(ns):
    s, frac = divmod(int(ns), 10 ** 9)
    return time.strftime('%Y-%m-%dT%H:%M:%S', time.gmtime(s)) + '.%09dZ' % frac


def ts_epoch(ts):
    return calendar.timegm(time.strptime(ts, '%Y%m%dT%H%M%SZ'))


def parse_when(s):
    """--at value -> epoch (UTC). A bare date means the end of that day."""
    s = s.strip()
    if TS_RE.match(s):
        return ts_epoch(s)
    for fmt, add in (('%Y-%m-%d', 86399), ('%Y-%m-%dT%H:%M', 59), ('%Y-%m-%d %H:%M', 59),
                     ('%Y-%m-%dT%H:%M:%S', 0), ('%Y-%m-%dT%H:%M:%SZ', 0)):
        try:
            return calendar.timegm(time.strptime(s, fmt)) + add
        except ValueError:
            pass
    die('cannot read the date %r (use 2026-11-10, 2026-11-10T14:30 or a backup timestamp)' % s)


# ---------- listing / keys ----------
ARCHIVE_TIERS = ('GLACIER', 'DEEP_ARCHIVE')


def key_problem(key):
    """Why an object key cannot be stored as a file below data/ ('' if it can)."""
    if not key:
        return 'empty key'
    if '\n' in key or '\r' in key:
        return 'line break in key'
    if '\x00' in key:
        return 'NUL byte in key'
    if key.startswith('/'):
        return 'leading slash'
    if key.endswith('/'):
        return 'data stored under a folder-style key ending in /'
    segs = key.split('/')
    if '' in segs:
        return 'empty path segment (//)'
    if any(s in ('.', '..') for s in segs):
        return '"." or ".." path segment'
    if any(len(s.encode('utf-8', 'surrogateescape')) > 255 for s in segs):
        return 'path segment longer than 255 bytes'
    return ''


def load_listing(path):
    with open(path, encoding='utf-8') as fh:
        data = json.load(fh)
    if not isinstance(data, list):
        die('unexpected listing format in %s' % path)
    return data


def classify(items):
    """lsjson items -> (files {key: (size, mtime_ns)}, markers [key/], skipped [dict])."""
    files, markers, skipped = {}, [], []
    for it in items:
        key = it.get('Path', '')
        if it.get('IsDir'):
            if it.get('Size') == 0 and not key_problem(key.rstrip('/')):
                markers.append(key.rstrip('/') + '/')
            continue
        reason = key_problem(key)
        tier = str(it.get('Tier') or '').upper()
        if not reason and tier in ARCHIVE_TIERS:
            reason = 'storage class %s must be restored on the server before it can be read' % tier
            skipped.append({'k': key, 's': it.get('Size'), 'reason': reason, 'tier': tier,
                            'm': mtime_ns(it.get('ModTime'))})
            continue
        if reason:
            skipped.append({'k': key, 's': it.get('Size'), 'reason': reason})
            continue
        files[key] = (int(it.get('Size') or 0), mtime_ns(it.get('ModTime')))
    dirs = set()
    for k in files:
        p = k.rfind('/')
        while p > 0:
            d = k[:p]
            if d in dirs:
                break
            dirs.add(d)
            p = k.rfind('/', 0, p)
    for k in [k for k in files if k in dirs]:
        skipped.append({'k': k, 's': files[k][0], 'reason': 'object name is also a folder of other objects'})
        del files[k]
    return files, sorted(set(markers)), skipped


def count_dirs(keys):
    dirs = set()
    for k in keys:
        p = k.rfind('/')
        while p > 0 and k[:p] not in dirs:
            dirs.add(k[:p])
            p = k.rfind('/', 0, p)
    return len(dirs)


# ---------- manifests / state ----------
def load_manifest(path):
    rows, markers = {}, []
    if not path or not os.path.isfile(path):
        return rows, markers
    with gzip.open(path, 'rt', encoding='utf-8') as fh:
        for line in fh:
            if not line.strip():
                continue
            r = json.loads(line)
            if r.get('d'):
                markers.append(r['k'])
            else:
                rows[r['k']] = (int(r['s']), mtime_ns(r['m']), r.get('h') or '')
    return rows, markers


def write_manifest(path, rows, markers):
    tmp = path + '.tmp'
    with open(tmp, 'wb') as raw:
        with gzip.GzipFile(fileobj=raw, mode='wb', compresslevel=6, mtime=0) as gz:
            for k in sorted(rows):
                s, m, h = rows[k]
                gz.write((json.dumps({'k': k, 's': s, 'm': ns_str(m), 'h': h}, ensure_ascii=False) + '\n').encode('utf-8'))
            for k in markers:
                gz.write((json.dumps({'k': k, 'd': 1}, ensure_ascii=False) + '\n').encode('utf-8'))
        raw.flush()
        os.fsync(raw.fileno())
    os.replace(tmp, path)


def state_path(sd):
    return os.path.join(sd, 'state.json')


def load_state(sd):
    with open(state_path(sd), encoding='utf-8') as fh:
        return json.load(fh)


def save_state(sd, st):
    tmp = state_path(sd) + '.tmp'
    with open(tmp, 'w', encoding='utf-8') as fh:
        json.dump(st, fh, ensure_ascii=False)
    os.replace(tmp, state_path(sd))


def write_lines(path, keys):
    with open(path, 'w', encoding='utf-8') as fh:
        for k in keys:
            fh.write(k + '\n')


def read_lines(path):
    if not path or not os.path.isfile(path):
        return []
    with open(path, encoding='utf-8') as fh:
        return [ln.rstrip('\n') for ln in fh if ln.rstrip('\n')]


def walk_files(root):
    """Yield (key, path) for every non-directory entry below root."""
    for dp, dns, fns in os.walk(root):
        for fn in fns:
            p = os.path.join(dp, fn)
            yield os.path.relpath(p, root), p


def prune_empty_dirs(root):
    for dp, dns, fns in os.walk(root, topdown=False):
        if dp != root and not os.listdir(dp):
            try:
                os.rmdir(dp)
            except OSError:
                pass


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, 'rb') as fh:
        while True:
            b = fh.read(1 << 20)
            if not b:
                break
            h.update(b)
    return h.hexdigest()


def diff_counts(files, prev):
    new = changed = unchanged = 0
    dl_bytes = largest = 0
    for k, (s, m) in files.items():
        p = prev.get(k)
        if p is None:
            new += 1
        elif (p[0], p[1]) != (s, m):
            changed += 1
        else:
            unchanged += 1
            continue
        dl_bytes += s
        largest = max(largest, s)
    deleted = sum(1 for k in prev if k not in files)
    return new, changed, deleted, unchanged, dl_bytes, largest


def cmd_estimate(listing, prev_manifest):
    files, markers, skipped = classify(load_listing(listing))
    prev, _ = load_manifest(prev_manifest)
    for sk in skipped:
        p = prev.get(sk['k']) if sk.get('tier') else None
        if p is not None and p[0] == sk['s']:
            files[sk['k']] = (p[0], p[1])
    new, changed, deleted, unchanged, dl, largest = diff_counts(files, prev)
    emit('E_FILES', len(files)); emit('E_BYTES', sum(s for s, _ in files.values()))
    emit('E_NEW', new); emit('E_CHANGED', changed); emit('E_DELETED', deleted)
    emit('E_UNCHANGED', unchanged); emit('E_DL_BYTES', dl); emit('E_DL_COUNT', new + changed)
    emit('E_LARGEST', largest); emit('E_DIRS', count_dirs(files)); emit('E_SKIPPED', len(skipped))
    emit('E_MARKERS', len(markers))


def cmd_reconcile(mode, listing, prev_manifest, prev_data, work, sd, redl_file):
    """Bring `work` in line with the listing: keep what is provably current,
    unlink everything else (this is what keeps hardlinked snapshots immutable),
    and write the list of objects that still have to be downloaded."""
    files, markers, skipped = classify(load_listing(listing))
    prev, _ = load_manifest(prev_manifest)
    # an object moved to an archive tier still exists: keep the copy we already have
    still = []
    for sk in skipped:
        p = prev.get(sk['k']) if sk.get('tier') else None
        if p is not None and p[0] == sk['s']:
            files[sk['k']] = (p[0], p[1])
            sk['reason'] += ' (kept the copy from the previous backup)'
        still.append(sk)
    skipped = still
    redl = set(read_lines(redl_file))
    os.makedirs(work, exist_ok=True)
    rows, removed = {}, 0
    for key, path in walk_files(work):
        st = os.lstat(path)
        e = files.get(key)
        keep, h = False, ''
        if e is not None and stat.S_ISREG(st.st_mode) and key not in redl and st.st_size == e[0]:
            s, m = e
            p = prev.get(key)
            same_as_prev = p is not None and (p[0], p[1]) == (s, m)
            if mode == 'snapshot':
                pst = None
                if prev_data:
                    try:
                        pst = os.lstat(os.path.join(prev_data, key))
                    except OSError:
                        pst = None
                if pst is not None and (pst.st_dev, pst.st_ino) == (st.st_dev, st.st_ino):
                    # hardlinked from the previous snapshot: valid only if the object did not change
                    if same_as_prev and p[2]:
                        keep, h = True, p[2]
                elif st.st_nlink == 1 and abs(st.st_mtime_ns - m) < 10 ** 9:
                    keep = True   # downloaded by an interrupted run of this backup
            elif abs(st.st_mtime_ns - m) < 10 ** 9:
                keep = True   # staging mirror: always re-hashed, its bytes are not trusted
        if keep:
            rows[key] = [e[0], e[1], h]
        else:
            os.unlink(path)
            removed += 1
    prune_empty_dirs(work)
    download = sorted(k for k in files if k not in rows)
    for k in download:
        rows[k] = [files[k][0], files[k][1], '']
    changed = sorted(k for k, (s, m) in files.items() if k not in prev or (prev[k][0], prev[k][1]) != (s, m))
    deleted = sorted(k for k in prev if k not in files)
    write_lines(os.path.join(sd, 'delta.txt'), download)
    write_lines(os.path.join(sd, 'changed.txt'), changed)
    write_lines(os.path.join(sd, 'deleted.txt'), deleted)
    new, nchanged, ndeleted, unchanged, _, _ = diff_counts(files, prev)
    save_state(sd, {'rows': rows, 'markers': markers, 'skipped': skipped, 'warnings': [],
                    'counts': {'new': new, 'changed': nchanged, 'deleted': ndeleted, 'unchanged': unchanged}})
    emit('R_DL_COUNT', len(download)); emit('R_DL_BYTES', sum(files[k][0] for k in download))
    emit('R_KEPT', len(rows) - len(download)); emit('R_REMOVED', removed)


def cmd_gate(sd, work, relist):
    st = load_state(sd)
    rows = st['rows']
    present, strays = {}, 0
    for key, path in walk_files(work):
        if key not in rows:
            os.unlink(path)       # deleted object, or a temp file of a killed transfer
            strays += 1
            continue
        present[key] = os.lstat(path).st_size
    mismatch = sorted(k for k, r in rows.items() if present.get(k) != r[0])
    if not relist:
        write_lines(os.path.join(sd, 'mismatch.txt'), mismatch)
        emit('G_MISMATCH', len(mismatch)); emit('G_STRAYS', strays)
        return
    now = {}
    for it in load_listing(relist):
        if not it.get('IsDir'):
            now[it.get('Path', '')] = (int(it.get('Size') or 0), mtime_ns(it.get('ModTime')))
    failed, dropped, accepted = [], [], []
    for k in mismatch:
        local = os.path.join(work, k)
        if k not in now:
            dropped.append({'k': k, 's': rows[k][0], 'reason': 'deleted on the source during the backup'})
        elif present.get(k) == now[k][0]:
            rows[k] = [now[k][0], now[k][1], '']
            accepted.append(k)
            continue
        elif (rows[k][0], rows[k][1]) != now[k]:
            dropped.append({'k': k, 's': now[k][0], 'reason': 'changed on the source during the backup'})
        else:
            failed.append(k)
            continue
        rows.pop(k, None)
        if os.path.lexists(local):
            os.unlink(local)
    st['skipped'].extend(dropped)
    st['warnings'].extend('%s: %s' % (d['k'], d['reason']) for d in dropped)
    save_state(sd, st)
    write_lines(os.path.join(sd, 'failed.txt'), failed)
    emit('G_FAILED', len(failed)); emit('G_DROPPED', len(dropped)); emit('G_ACCEPTED', len(accepted))


def cmd_finalize(sd, work, outdir, workers, mode):
    st = load_state(sd)
    rows = st['rows']
    todo = [k for k, r in rows.items() if not r[2]]

    def one(k):
        return k, sha256_file(os.path.join(work, k))
    with ThreadPoolExecutor(max(1, int(workers))) as ex:
        for k, d in ex.map(one, todo):
            rows[k][2] = d
    write_manifest(os.path.join(outdir, 'manifest.jsonl.gz'), {k: tuple(r) for k, r in rows.items()}, st['markers'])
    if st['skipped']:
        with open(os.path.join(outdir, 'skipped.jsonl'), 'w', encoding='utf-8') as fh:
            for s in st['skipped']:
                fh.write(json.dumps(s, ensure_ascii=False) + '\n')
    unique = 0
    if mode == 'snapshot':
        for k, r in rows.items():
            if os.lstat(os.path.join(work, k)).st_nlink == 1:
                unique += r[0]
    c = st['counts']
    emit('F_OBJECTS', len(rows)); emit('F_BYTES', sum(r[0] for r in rows.values()))
    emit('F_HASHED', len(todo)); emit('F_UNIQUE', unique); emit('F_SKIPPED', len(st['skipped']))
    emit('F_MARKERS', len(st['markers'])); emit('F_NEW', c['new']); emit('F_CHANGED', c['changed'])
    emit('F_DELETED', c['deleted']); emit('F_UNCHANGED', c['unchanged']); emit('F_WARNINGS', len(st['warnings']))


def cmd_members(manifest, out):
    rows, _ = load_manifest(manifest)
    with open(out, 'wb') as fh:
        for k in sorted(rows):
            fh.write(k.encode('utf-8', 'surrogateescape') + b'\0')


# ---------- meta.json ----------
def _coerce(v):
    if v.startswith('json:'):
        return json.loads(v[5:])
    if re.fullmatch(r'-?\d+', v):
        return int(v)
    if v in ('true', 'false'):
        return v == 'true'
    return v


def cmd_meta_set(path, pairs):
    meta = {}
    if os.path.isfile(path):
        with open(path, encoding='utf-8') as fh:
            meta = json.load(fh)
    for p in pairs:
        k, _, v = p.partition('=')
        meta[k] = _coerce(v)
    import tempfile
    fd, tmp = tempfile.mkstemp(prefix='.meta.', dir=os.path.dirname(os.path.abspath(path)))
    with os.fdopen(fd, 'w', encoding='utf-8') as fh:
        json.dump(meta, fh, indent=2, sort_keys=True, ensure_ascii=False)
        fh.write('\n')
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, path)


def read_meta(bdir):
    try:
        with open(os.path.join(bdir, 'meta.json'), encoding='utf-8') as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return None


def list_backups(ldir):
    """Completed backups of one label, newest first: (ts, good, meta, path)."""
    out = []
    if not os.path.isdir(ldir):
        return out
    for n in os.listdir(ldir):
        p = os.path.join(ldir, n)
        if TS_RE.match(n) and os.path.isdir(p):
            meta = read_meta(p)
            if meta is None:
                continue
            out.append((n, meta.get('verify') not in ('failed', 'pending'), meta, p))
    out.sort(key=lambda b: b[0], reverse=True)
    return out


def labels_in(bdir):
    try:
        names = sorted(os.listdir(bdir))
    except OSError:
        return []
    return [n for n in names if not n.startswith('.') and n != 'reports' and os.path.isdir(os.path.join(bdir, n))]


def cmd_resolve(bdir, name):
    """NAME -> labels: the label itself, or every label an all_buckets source produced."""
    if os.path.isdir(os.path.join(bdir, name)) and not name.startswith('.'):
        print(name)
        return
    hits = []
    for lab in labels_in(bdir):
        b = list_backups(os.path.join(bdir, lab))
        if b and str(b[0][2].get('source')) == name:
            hits.append(lab)
    for h in hits:
        print(h)


def cmd_pick(ldir, which, when):
    bs = list_backups(ldir)
    if which == 'any':
        bs = bs[:1]
    elif which == 'good':
        bs = [b for b in bs if b[1]][:1]
    elif which == 'at':
        lim = parse_when(when)
        bs = [b for b in bs if b[1] and ts_epoch(b[0]) <= lim][:1]
    if bs:
        print(bs[0][3])


# ---------- retention ----------
def plan_retention(backups, days, min_keep, kd, kw, km, ky, now):
    """backups: [(ts, good)] newest first -> {ts: reason} to delete."""
    goods = [ts for ts, good in backups if good]
    keep = set(goods[:max(1, min_keep)])
    if any((kd, kw, km, ky)):
        for n, fmt in ((kd, '%Y-%m-%d'), (kw, '%G-W%V'), (km, '%Y-%m'), (ky, '%Y')):
            last, left = None, n
            for ts in goods:
                if left <= 0:
                    break
                key = time.strftime(fmt, time.gmtime(ts_epoch(ts)))
                if key != last:
                    keep.add(ts); left -= 1; last = key
        why = 'outside keep_daily/weekly/monthly/yearly'
    elif days > 0:
        cutoff = now - days * 86400
        keep.update(ts for ts in goods if ts_epoch(ts) >= cutoff)
        why = 'older than %d days' % days
    else:
        keep.update(goods)
        why = ''
    out = {}
    newest_good = goods[0] if goods else None
    for ts, good in backups:
        if ts in keep:
            continue
        if not good:
            if newest_good and ts < newest_good:
                out[ts] = 'failed verification, newer good backup exists'
        elif why:
            out[ts] = why
    return out


def cmd_retention(ldir, days, min_keep, kd, kw, km, ky, now):
    bs = [(b[0], b[1]) for b in list_backups(ldir)]
    plan = plan_retention(bs, int(days), int(min_keep), int(kd), int(kw), int(km), int(ky), int(now))
    for ts in sorted(plan):
        print('%s\t%s' % (ts, plan[ts]))


def cmd_label_policy(cfg, label, pfx):
    d = effective_defaults(cfg)
    e, _ = source_for_label(cfg, label)
    if e is not None:
        d.update(norm_settings({k: e[k] for k in OVERRIDABLE if k in e}, 'source ' + e['name']))
    if e is not None and 'retention_days' in e and any(d[k] for k in ('keep_daily', 'keep_weekly', 'keep_monthly', 'keep_yearly')):
        warn('source %s sets retention_days, but keep_* (GFS) is active and takes precedence' % e['name'])
    for k in ('retention_days', 'retention_min_keep', 'keep_daily', 'keep_weekly', 'keep_monthly', 'keep_yearly'):
        emit(pfx + k.upper(), d[k])
    emit(pfx + 'KNOWN', e is not None)


def cmd_freeable(bdir):
    total = 0
    for _, p in walk_files(bdir):
        st = os.lstat(p)
        if st.st_nlink == 1:
            total += st.st_size
    print(total)


# ---------- verify ----------
def report(lines, path):
    if path:
        with open(path, 'a', encoding='utf-8') as fh:
            for ln in lines:
                fh.write(ln + '\n')


def cmd_verify_tree(bdir, data, full, workers, ldir, sel, rep):
    rows, _ = load_manifest(os.path.join(bdir, 'manifest.jsonl.gz'))
    if sel:
        want = set(read_lines(sel))
        rows = {k: v for k, v in rows.items() if k in want}
    present = {}
    if os.path.isdir(data):
        for key, path in walk_files(data):
            present[key] = os.lstat(path)
    probs = []
    for k, (s, m, h) in sorted(rows.items()):
        st = present.get(k)
        if st is None:
            probs.append(('MISSING', k, ''))
        elif st.st_size != s:
            probs.append(('SIZE', k, 'expected %d bytes, found %d' % (s, st.st_size)))
    if not sel:
        for k in sorted(set(present) - set(rows)):
            probs.append(('EXTRA', k, 'not in the manifest'))
    bad_size = {p[1] for p in probs}
    if full:
        todo = [k for k in rows if k in present and k not in bad_size]

        def one(k):
            return k, sha256_file(os.path.join(data, k))
        with ThreadPoolExecutor(max(1, int(workers))) as ex:
            for k, d in ex.map(one, todo):
                if d != rows[k][2]:
                    probs.append(('HASH', k, 'content differs from the manifest'))
    lines = []
    damaged = [p[1] for p in probs if p[0] in ('SIZE', 'HASH')]
    for kind, k, why in probs:
        lines.append('%-8s %s%s' % (kind, k, ('  (' + why + ')') if why else ''))
    if damaged and ldir:
        # a damaged inode is shared by every snapshot that hardlinks it
        for k in damaged:
            st = present[k]
            shared = []
            for ts, _, _, p in list_backups(ldir):
                try:
                    o = os.lstat(os.path.join(p, 'data', k))
                except OSError:
                    continue
                if (o.st_dev, o.st_ino) == (st.st_dev, st.st_ino) and os.path.realpath(p) != os.path.realpath(bdir):
                    shared.append(ts)
            if shared:
                lines.append('SHARED   %s  (same damaged file in: %s)' % (k, ', '.join(shared)))
        with open(os.path.join(ldir, '.redownload'), 'a', encoding='utf-8') as fh:
            for k in damaged:
                fh.write(k + '\n')
    for ln in lines:
        print(ln)
    report(lines, rep)
    print('checked %d objects (%s): %s' % (len(rows), 'size+sha256' if full else 'presence+size',
                                           'OK' if not probs else '%d problem(s)' % len(probs)))
    sys.exit(1 if probs else 0)


def _compare_members(rows, seen, full, rep):
    probs = []
    for k, (s, m, h) in sorted(rows.items()):
        got = seen.get(k)
        if got is None:
            probs.append('MISSING  %s' % k)
        elif got[0] != s:
            probs.append('SIZE     %s  (expected %d bytes, found %d)' % (k, s, got[0]))
        elif full and got[1] != h:
            probs.append('HASH     %s  (content differs from the manifest)' % k)
    for k in sorted(set(seen) - set(rows)):
        probs.append('EXTRA    %s  (not in the manifest)' % k)
    for ln in probs:
        print(ln)
    report(probs, rep)
    print('checked %d archive members (%s): %s' % (len(rows), 'size+sha256' if full else 'list+size',
                                                   'OK' if not probs else '%d problem(s)' % len(probs)))
    sys.exit(1 if probs else 0)


def _hash_stream(fh):
    h = hashlib.sha256()
    while True:
        b = fh.read(1 << 20)
        if not b:
            break
        h.update(b)
    return h.hexdigest()


def cmd_verify_tar(manifest, full, rep):
    rows, _ = load_manifest(manifest)
    seen = {}
    with tarfile.open(fileobj=sys.stdin.buffer, mode='r|') as tf:
        for ti in tf:
            if not ti.isfile():
                continue
            h = _hash_stream(tf.extractfile(ti)) if full else ''
            seen[ti.name] = (ti.size, h)
    _compare_members(rows, seen, full, rep)


def cmd_verify_zip(archive, manifest, full, rep):
    rows, _ = load_manifest(manifest)
    seen = {}
    with zipfile.ZipFile(archive) as z:
        for zi in z.infolist():
            if zi.is_dir():
                continue
            h = ''
            if full:
                with z.open(zi) as fh:     # zipfile checks each member's CRC while reading
                    h = _hash_stream(fh)
            seen[zi.filename] = (zi.file_size, h)
    _compare_members(rows, seen, full, rep)


def cmd_verify_target(sel, manifest, listing, rep):
    rows, _ = load_manifest(manifest)
    want = read_lines(sel)
    got = {}
    for it in load_listing(listing):
        if not it.get('IsDir'):
            got[it.get('Path', '')] = int(it.get('Size') or 0)
    probs = []
    for k in want:
        if k not in got:
            probs.append('MISSING  %s' % k)
        elif got[k] != rows[k][0]:
            probs.append('SIZE     %s  (expected %d bytes, found %d)' % (k, rows[k][0], got[k]))
    for ln in probs:
        print(ln)
    report(probs, rep)
    print('checked %d restored objects (presence+size): %s' % (len(want), 'OK' if not probs else '%d problem(s)' % len(probs)))
    sys.exit(1 if probs else 0)


# ---------- restore helpers ----------
def cmd_select(manifest, prefix, out, globs):
    rows, markers = load_manifest(manifest)
    prefix = prefix.strip('/')
    pre = prefix + '/' if prefix else ''

    def ok(k):
        if pre and not (k.startswith(pre) or k == prefix):
            return False
        return not globs or any(fnmatch.fnmatchcase(k, g) for g in globs)
    keys = [k for k in sorted(rows) if ok(k)]
    mk = [m for m in markers if not pre or m.startswith(pre)]
    write_lines(out, keys)
    write_lines(out + '.markers', mk)
    emit('S_COUNT', len(keys)); emit('S_BYTES', sum(rows[k][0] for k in keys)); emit('S_MARKERS', len(mk))


def _safe_dest(dest, name):
    if key_problem(name):
        die('refusing unsafe archive member %r' % name)
    p = os.path.join(dest, name)
    if not os.path.realpath(p).startswith(os.path.realpath(dest) + os.sep):
        die('refusing archive member outside the restore directory: %r' % name)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    return p


XATTR_WARNED = []


def _set_xattrs(path, pax):
    """Object metadata travels as user.* xattrs (GNU tar writes them as SCHILY.xattr.*)."""
    for k, v in (pax or {}).items():
        if not k.startswith('SCHILY.xattr.user.'):
            continue
        try:
            os.setxattr(path, k[len('SCHILY.xattr.'):], v.encode('utf-8', 'surrogateescape'))
        except OSError:
            if not XATTR_WARNED:
                XATTR_WARNED.append(1)
                warn('this filesystem does not take user xattrs: object metadata is not restored')


def cmd_tar_extract(dest, sel):
    want = set(read_lines(sel)) if sel else None
    os.makedirs(dest, exist_ok=True)
    n = 0
    with tarfile.open(fileobj=sys.stdin.buffer, mode='r|') as tf:
        for ti in tf:
            if not ti.isfile() or (want is not None and ti.name not in want):
                continue
            p = _safe_dest(dest, ti.name)
            with open(p, 'wb') as out:
                src = tf.extractfile(ti)
                while True:
                    b = src.read(1 << 20)
                    if not b:
                        break
                    out.write(b)
            _set_xattrs(p, ti.pax_headers)
            os.utime(p, (ti.mtime, ti.mtime))
            n += 1
    emit('X_COUNT', n)


def cmd_zip_pack(work, manifest, out, level):
    rows, _ = load_manifest(manifest)
    level = int(level)
    comp = zipfile.ZIP_DEFLATED if level > 0 else zipfile.ZIP_STORED
    kw = {'compresslevel': min(9, level)} if level > 0 else {}
    with zipfile.ZipFile(out, 'w', compression=comp, allowZip64=True, strict_timestamps=False, **kw) as z:
        for k in sorted(rows):
            z.write(os.path.join(work, k), arcname=k)


def cmd_zip_extract(archive, dest, sel):
    want = set(read_lines(sel)) if sel else None
    n = 0
    with zipfile.ZipFile(archive) as z:
        for zi in z.infolist():
            if zi.is_dir() or (want is not None and zi.filename not in want):
                continue
            p = _safe_dest(dest, zi.filename)
            with z.open(zi) as src, open(p, 'wb') as out:
                while True:
                    b = src.read(1 << 20)
                    if not b:
                        break
                    out.write(b)
            t = calendar.timegm(zi.date_time + (0, 0, 0))
            os.utime(p, (t, t))
            n += 1
    emit('X_COUNT', n)


# ---------- buckets / discovery ----------
def bucket_selected(name, inc, exc):
    if inc and not any(fnmatch.fnmatchcase(name, g) for g in inc):
        return False
    return not any(fnmatch.fnmatchcase(name, g) for g in exc)


def cmd_buckets(listing, spec):
    sp = json.loads(spec)
    for it in load_listing(listing):
        n = it.get('Path', '').strip('/')
        if it.get('IsDir') and n and bucket_selected(n, sp.get('include', []), sp.get('exclude', [])):
            print(n)


def cmd_discover(cfg, epid, listing):
    covers = []
    for e in entries(cfg, 'sources'):
        if not as_bool(e.get('enabled', True), 'enabled'):
            continue
        ep = build_endpoint(find(cfg, 'endpoints', str(e.get('endpoint'))))
        if endpoint_id(ep) == epid:
            covers.append(e)
    for it in load_listing(listing):
        b = it.get('Path', '').strip('/')
        if not it.get('IsDir') or not b:
            continue
        who = ''
        for e in covers:
            if as_bool(e.get('all_buckets', False), 'all_buckets'):
                if bucket_selected(b, as_list(e.get('include_buckets')), as_list(e.get('exclude_buckets'))):
                    who = '%s (all_buckets)' % e['name']; break
            elif str(e.get('bucket')) == b:
                who = e['name'] + ('  prefix ' + str(e.get('prefix')) if e.get('prefix') else ''); break
        print('%s\t%s' % (b, who))


def bare_endpoint_id(cfg, name):
    """endpoint_id without resolving credentials (they may be unreadable for this user)."""
    e = find(cfg, 'endpoints', name)
    base = parse_s3_url(str(e['url'])) if e.get('url') else {}
    ep = {'endpoint': str(e.get('endpoint') or e.get('endpoint_url') or base.get('endpoint') or ''),
          'region': str(e.get('region') or base.get('region') or '')}
    if ep['endpoint'] and not re.match(r'^https?://', ep['endpoint']):
        ep['endpoint'] = 'https://' + ep['endpoint']
    return endpoint_id(ep)


def cmd_bucket_owner(cfg, epid, bucket):
    """Name of a configured source that reads this bucket on this server.
    Exit 3 when none does; any other failure is an error the caller must not read as 'none'."""
    for e in entries(cfg, 'sources'):
        sid = bare_endpoint_id(cfg, str(e.get('endpoint')))
        # AWS bucket names are global: any two AWS-default endpoints are the same server
        if sid != epid and not (sid.startswith('aws-') and epid.startswith('aws-')):
            continue
        if as_bool(e.get('all_buckets', False), 'all_buckets'):
            if bucket_selected(bucket, as_list(e.get('include_buckets')), as_list(e.get('exclude_buckets'))):
                print(e['name']); return
        elif str(e.get('bucket')) == bucket:
            print(e['name']); return
    sys.exit(3)


# ---------- list / metrics ----------
def human(n):
    n = float(n)
    for u in ('B', 'KB', 'MB', 'GB', 'TB'):
        if n < 1024 or u == 'TB':
            return ('%.0f%s' if u == 'B' else '%.1f%s') % (n, u)
        n /= 1024


def physical_bytes(path):
    seen, total = set(), 0
    for _, p in walk_files(path):
        st = os.lstat(p)
        if (st.st_dev, st.st_ino) not in seen:
            seen.add((st.st_dev, st.st_ino))
            total += st.st_size
    return total


def cmd_list(bdir, only):
    labs = [l for l in labels_in(bdir) if not only or l == only]
    if not labs:
        print('  (no backups in %s)' % bdir)
        return
    for lab in labs:
        bs = list_backups(os.path.join(bdir, lab))
        parts = [n for n in os.listdir(os.path.join(bdir, lab)) if n.endswith('.part')]
        logical = sum(int(b[2].get('bytes') or 0) for b in bs if b[2].get('format') == 'snapshot')
        phys = physical_bytes(os.path.join(bdir, lab))
        print('\n%s  %d backup(s)%s  on disk %s%s' % (
            lab, len(bs), ('  [%d interrupted run(s)]' % len(parts)) if parts else '', human(phys),
            ('  (snapshots hold %s logical: hardlinks save %s)' % (human(logical), human(max(0, logical - phys))))
            if logical > phys else ''))
        print('  %-18s %-8s %9s %10s %10s  %-10s %s' % ('BACKUP', 'FORMAT', 'OBJECTS', 'SIZE', 'NEW DATA', 'VERIFY', 'OFFSITE'))
        for ts, good, m, p in bs:
            print('  %-18s %-8s %9s %10s %10s  %-10s %s' % (
                ts, m.get('format', '?'), m.get('objects', '?'), human(m.get('bytes') or 0),
                human(m.get('unique_bytes') or m.get('archive_bytes') or 0), m.get('verify', '?'),
                m.get('offsite') or '-'))


def cmd_metrics(bdir):
    out = []

    def g(name, help_, rows):
        out.append('# HELP bucketool_%s %s' % (name, help_))
        out.append('# TYPE bucketool_%s gauge' % name)
        for lab, v in rows:
            out.append('bucketool_%s{label="%s"} %s' % (name, lab.replace('"', ''), v))
    data = []
    for lab in labels_in(bdir):
        bs = list_backups(os.path.join(bdir, lab))
        if bs:
            data.append((lab, bs))
    goods = [(lab, [b for b in bs if b[1]]) for lab, bs in data]
    g('last_success_timestamp_seconds', 'Finish time of the newest good backup.',
      [(lab, int(gb[0][2].get('finished_epoch') or ts_epoch(gb[0][0]))) for lab, gb in goods if gb])
    g('last_backup_ok', '1 if the newest backup passed verification.',
      [(lab, 1 if bs[0][1] else 0) for lab, bs in data])
    g('backup_objects', 'Objects in the newest backup.', [(lab, int(bs[0][2].get('objects') or 0)) for lab, bs in data])
    g('backup_bytes', 'Logical bytes in the newest backup.', [(lab, int(bs[0][2].get('bytes') or 0)) for lab, bs in data])
    g('backup_unique_bytes', 'Bytes the newest backup added on disk.',
      [(lab, int(bs[0][2].get('unique_bytes') or bs[0][2].get('archive_bytes') or 0)) for lab, bs in data])
    g('backup_skipped_objects', 'Objects that could not be backed up.',
      [(lab, int(bs[0][2].get('skipped') or 0)) for lab, bs in data])
    g('backup_duration_seconds', 'Duration of the newest backup.',
      [(lab, int(bs[0][2].get('duration_s') or 0)) for lab, bs in data])
    g('backups', 'Number of backups kept.', [(lab, len(bs)) for lab, bs in data])
    print('\n'.join(out))


# ---------- aws-cli engine ----------
def _aws_doc(path):
    try:
        with open(path, encoding='utf-8') as fh:
            text = fh.read().strip()
    except OSError:
        return {}
    return json.loads(text) if text else {}


def aws_selected(key, spec):
    """aws-cli filter semantics: shell globs on the key relative to the prefix ('*' crosses '/')."""
    if any(fnmatch.fnmatchcase(key, g) for g in spec.get('exclude') or []):
        return False
    inc = spec.get('include') or []
    return not inc or any(fnmatch.fnmatchcase(key, g) for g in inc)


def cmd_aws_listing(raw, out, prefix, spec_json):
    """list-objects-v2 JSON -> the lsjson shape the engine reads (keys relative to prefix)."""
    spec = json.loads(spec_json or '{}')
    prefix = prefix.strip('/')
    pre = prefix + '/' if prefix else ''
    maxs = spec.get('max_size')
    items, toobig = [], []
    for o in _aws_doc(raw).get('Contents') or []:
        k = o.get('Key', '')
        if pre:
            if not k.startswith(pre):
                continue
            k = k[len(pre):]
        if not k:
            continue
        size = int(o.get('Size') or 0)
        if not aws_selected(k, spec):
            continue
        if maxs is not None and size > int(maxs):
            toobig.append(k)
            continue
        if k.endswith('/') and size == 0:
            items.append({'Path': k.rstrip('/'), 'Size': 0, 'IsDir': True})
        else:
            items.append({'Path': k, 'Size': size, 'ModTime': o.get('LastModified', ''), 'IsDir': False,
                          'Tier': o.get('StorageClass', '')})
    with open(out, 'w', encoding='utf-8') as fh:
        json.dump(items, fh, ensure_ascii=False)
    write_lines(out + '.toobig', toobig)


def _aws_escape(k):
    return ''.join('[%s]' % c if c in '*?[' else c for c in k)


def cmd_aws_sync_args(sd, spec_json, toobig, out):
    """`aws s3 sync` filter arguments that download exactly the objects bucketool expects."""
    spec = json.loads(spec_json or '{}')
    args = []
    if spec.get('include'):
        args += ['--exclude', '*']
        for g in spec['include']:
            args += ['--include', g]
    for g in spec.get('exclude') or []:
        args += ['--exclude', g]
    args += ['--exclude', '*/']                     # folder markers and folder-style keys
    for s in load_state(sd)['skipped']:
        args += ['--exclude', _aws_escape(s['k'])]
    for k in read_lines(toobig):
        args += ['--exclude', _aws_escape(k)]
    with open(out, 'wb') as fh:
        for a in args:
            fh.write(a.encode('utf-8', 'surrogateescape') + b'\0')


def cmd_aws_buckets(raw, out):
    items = [{'Path': b['Name'], 'Size': -1, 'IsDir': True} for b in _aws_doc(raw).get('Buckets') or []]
    with open(out, 'w', encoding='utf-8') as fh:
        json.dump(items, fh)


def cmd_aws_prefixes(raw):
    for p in _aws_doc(raw).get('CommonPrefixes') or []:
        print(p['Prefix'].rstrip('/').rsplit('/', 1)[-1])


def cmd_aws_delete_batches(sel, markers, prefix, outdir):
    prefix = prefix.strip('/')
    pre = prefix + '/' if prefix else ''
    keys = [pre + k for k in read_lines(sel)] + [pre + m for m in read_lines(markers)]
    os.makedirs(outdir, exist_ok=True)
    for i in range(0, len(keys), 1000):
        p = os.path.join(outdir, 'delete-%05d.json' % (i // 1000))
        with open(p, 'w', encoding='utf-8') as fh:
            json.dump({'Objects': [{'Key': k} for k in keys[i:i + 1000]], 'Quiet': True}, fh, ensure_ascii=False)
        print(p)


def cmd_stage_sel(src, sel, dest, how):
    """Selected keys of src under dest: hardlinks (staging for an upload) or real copies (--to-dir)."""
    import shutil
    n = 0
    for k in read_lines(sel):
        d = _safe_dest(dest, k)
        if how == 'link':
            try:
                os.link(os.path.join(src, k), d)
                n += 1
                continue
            except OSError:
                pass
        shutil.copy2(os.path.join(src, k), d)
        n += 1
    emit('X_COUNT', n)


def cmd_sel_minus(sel, listing, out):
    have_keys = {it.get('Path') for it in load_listing(listing) if not it.get('IsDir')}
    keep = [k for k in read_lines(sel) if k not in have_keys]
    write_lines(out, keep)
    emit('S_COUNT', len(keep))


def cmd_listing_bytes(listing):
    print(sum(int(it.get('Size') or 0) for it in load_listing(listing) if not it.get('IsDir')))


# ---------- minimal S3 SigV4 client (bucket settings only) ----------
def _uri(text, keep_slash):
    return urllib.parse.quote(text, safe='/~' if keep_slash else '~')


def s3_req(ep, method, bucket, key='', query=None, body=b'', headers=None, out_path=None, timeout=120,
           body_path=None, body_sha256=None):
    """Signed S3 request. query: list of (name, value). Follows one region redirect.
    Returns (status, body text or '', headers). With out_path a 200 body is streamed to that file."""
    region = ep['region'] or 'us-east-1'
    args = (ep, method, bucket, key, query or [], body, headers or {}, out_path, timeout)
    r = _s3_req_once(*args, region, body_path, body_sha256)
    real = r[2].get('x-amz-bucket-region', '')
    if r[0] in (301, 400) and real and real != region:
        r = _s3_req_once(*args, real, body_path, body_sha256)
    return r


def _s3_req_once(ep, method, bucket, key, query, body, extra, out_path, timeout, region, body_path=None,
                 body_sha256=None):
    import datetime
    import hmac
    import ssl
    import urllib.error
    import urllib.request
    if ep['endpoint']:
        u = urllib.parse.urlsplit(ep['endpoint'])
        scheme, host = u.scheme, u.netloc
        virtual = False
    else:
        scheme, host = 'https', 's3.%s.amazonaws.com' % region
        # dotted bucket names do not match the wildcard certificate: path style for those
        virtual = '.' not in bucket and (ep['path_style'] in (None, '') or not as_bool(ep['path_style'], 'path_style'))
    if virtual:
        host, path = '%s.%s' % (bucket, host), '/' + _uri(key, True)
    else:
        path = '/%s' % _uri(bucket, False) + ('/' + _uri(key, True) if key else '')
    qs = '&'.join('%s=%s' % (_uri(k, False), _uri(v, False)) for k, v in sorted(query))
    now = datetime.datetime.now(datetime.timezone.utc)
    amzdate, day = now.strftime('%Y%m%dT%H%M%SZ'), now.strftime('%Y%m%d')
    if body_path is not None:
        # streamed upload: the payload hash comes from the manifest, the file is never loaded whole
        payload = body_sha256 or sha256_file(body_path)
        extra = dict(extra, **{'content-length': str(os.path.getsize(body_path))})
    else:
        payload = hashlib.sha256(body).hexdigest()
    headers = {'host': host, 'x-amz-content-sha256': payload, 'x-amz-date': amzdate}
    headers.update({k.lower(): v for k, v in extra.items()})
    if ep['session_token']:
        headers['x-amz-security-token'] = ep['session_token']
    signed = ';'.join(sorted(headers))
    canon = '\n'.join([method, path, qs, ''.join('%s:%s\n' % (k, str(headers[k]).strip()) for k in sorted(headers)),
                       signed, payload])
    scope = '%s/%s/s3/aws4_request' % (day, region)
    tosign = '\n'.join(['AWS4-HMAC-SHA256', amzdate, scope, hashlib.sha256(canon.encode()).hexdigest()])
    skey = ('AWS4' + ep['secret_key']).encode()
    for part in (day, region, 's3', 'aws4_request'):
        skey = hmac.new(skey, part.encode(), hashlib.sha256).digest()
    sig = hmac.new(skey, tosign.encode(), hashlib.sha256).hexdigest()
    headers['authorization'] = 'AWS4-HMAC-SHA256 Credential=%s/%s, SignedHeaders=%s, Signature=%s' % (
        ep['access_key'], scope, signed, sig)
    del headers['host']
    url = '%s://%s%s%s' % (scheme, host, path, ('?' + qs) if qs else '')
    fh_body = open(body_path, 'rb') if body_path is not None else None
    data = fh_body if fh_body is not None else (body if method in ('PUT', 'POST') else None)
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    ctx = None
    if scheme == 'https' and as_bool(ep['options'].get('no_check_certificate', False), 'no_check_certificate'):
        ctx = ssl._create_unverified_context()
    try:
        with urllib.request.urlopen(req, timeout=timeout, context=ctx) as r:
            hdrs = {k.lower(): v for k, v in r.headers.items()}
            if out_path is not None and r.status == 200:
                with open(out_path, 'wb') as fh:
                    while True:
                        b = r.read(1 << 20)
                        if not b:
                            break
                        fh.write(b)
                return r.status, '', hdrs
            return r.status, r.read().decode('utf-8', 'replace'), hdrs
    except urllib.error.HTTPError as x:
        return x.code, x.read().decode('utf-8', 'replace'), {k.lower(): v for k, v in (x.headers or {}).items()}
    finally:
        if fh_body is not None:
            fh_body.close()


def s3_get(ep, bucket, query):
    st, body, _ = s3_req(ep, 'GET', bucket, '', [(query, '')], timeout=15)
    return st, body


def _xml_text(body, tag):
    m = re.search(r'<%s>([^<]*)</%s>' % (tag, tag), body)
    return m.group(1) if m else ''


def cmd_bucket_status(cfg, epname, bucket, pfx):
    """Versioning and Object Lock settings of a bucket, read with the endpoint's own keys."""
    ep = build_endpoint(find(cfg, 'endpoints', epname), effective_defaults(cfg)['engine'])
    out = {'VERSIONING': 'unknown', 'OBJECT_LOCK': 'unknown', 'LOCK_MODE': '', 'LOCK_DAYS': '', 'ERROR': ''}
    if ep['env_auth'] or not ep['secret_key']:
        out['ERROR'] = 'cannot check with env_auth credentials'
    else:
        try:
            st, body = s3_get(ep, bucket, 'versioning')
            if st == 200:
                out['VERSIONING'] = _xml_text(body, 'Status') or 'Off'
            else:
                out['ERROR'] = 'versioning: HTTP %d %s' % (st, _xml_text(body, 'Code'))
            st, body = s3_get(ep, bucket, 'object-lock')
            if st == 200:
                out['OBJECT_LOCK'] = _xml_text(body, 'ObjectLockEnabled') or 'Off'
                out['LOCK_MODE'] = _xml_text(body, 'Mode')
                days, years = _xml_text(body, 'Days'), _xml_text(body, 'Years')
                out['LOCK_DAYS'] = days or (str(int(years) * 365) if years.isdigit() else '')
            elif st == 404 or 'ObjectLockConfigurationNotFound' in body:
                out['OBJECT_LOCK'] = 'Off'
            else:
                out['ERROR'] = (out['ERROR'] + '; ' if out['ERROR'] else '') + \
                    'object-lock: HTTP %d %s' % (st, _xml_text(body, 'Code'))
        except Exception as x:  # noqa: BLE001 - any failure is reported, never a traceback
            out['ERROR'] = 'cannot read bucket settings from %s: %s' % (ep['endpoint'] or 'AWS', getattr(x, 'reason', x))
    for k, v in out.items():
        emit(pfx + k, v)


# ---------- object tags and ACLs ----------
def _xml_escape(t):
    return t.replace('&', '&amp;').replace('<', '&lt;').replace('>', '&gt;').replace('"', '&quot;')


def _parse_tags(body):
    import xml.etree.ElementTree as ET
    out = {}
    root = ET.fromstring(body)
    for tag in root.iter():
        if tag.tag.endswith('}Tag') or tag.tag == 'Tag':
            k = v = ''
            for c in tag:
                if c.tag.endswith('Key'):
                    k = c.text or ''
                elif c.tag.endswith('Value'):
                    v = c.text or ''
            out[k] = v
    return out


def _side_load(path):
    out = {}
    if path and os.path.isfile(path):
        with gzip.open(path, 'rt', encoding='utf-8') as fh:
            for line in fh:
                if line.strip():
                    r = json.loads(line)
                    out[r['k']] = r
    return out


def _side_write(path, rows):
    tmp = path + '.tmp'
    with open(tmp, 'wb') as raw:
        with gzip.GzipFile(fileobj=raw, mode='wb', compresslevel=6, mtime=0) as gz:
            for k in sorted(rows):
                gz.write((json.dumps(rows[k], ensure_ascii=False, sort_keys=True) + '\n').encode('utf-8'))
    os.replace(tmp, path)


def _ep_for(cfg, epname):
    return build_endpoint(find(cfg, 'endpoints', epname), effective_defaults(cfg)['engine'])


def _pool(workers, fn, items):
    from concurrent.futures import ThreadPoolExecutor
    with ThreadPoolExecutor(max(1, int(workers))) as ex:
        return list(ex.map(fn, items))


def cmd_fetch_props(cfg, epname, bucket, prefix, sd, prevdir, outdir, workers, want_tags, want_acls):
    """Tags/ACLs of new and changed objects (one request each); unchanged ones keep the previous copy."""
    ep = _ep_for(cfg, epname)
    pre = prefix.strip('/') + '/' if prefix.strip('/') else ''
    rows = load_state(sd)['rows']
    changed = set(read_lines(os.path.join(sd, 'changed.txt')))
    failed = 0
    for kind, flag, query in (('tags', want_tags, 'tagging'), ('acls', want_acls, 'acl')):
        if flag != '1':
            continue
        prev = _side_load(os.path.join(prevdir, kind + '.jsonl.gz')) if prevdir else {}
        result, todo = {}, []
        for k in rows:
            if k not in changed and k in prev:
                result[k] = prev[k]
            else:
                todo.append(k)

        def one(k, query=query, kind=kind):
            try:
                st, body, _ = s3_req(ep, 'GET', bucket, pre + k, [(query, '')], timeout=30)
            except Exception as x:  # noqa: BLE001
                return k, None, str(getattr(x, 'reason', x))
            if st != 200:
                return k, None, 'HTTP %d %s' % (st, _xml_text(body, 'Code'))
            if kind == 'tags':
                return k, {'k': k, 't': _parse_tags(body)}, ''
            return k, {'k': k, 'acl': body}, ''
        errs = []
        for k, rec, e in _pool(workers, one, todo):
            if rec is None:
                errs.append('%s: %s' % (k, e))
            elif kind == 'acls' or rec['t']:
                result[k] = rec
        if errs:
            failed += len(errs)
            warn('%d object(s): could not read %s (first: %s)' % (len(errs), kind, errs[0]))
        _side_write(os.path.join(outdir, kind + '.jsonl.gz'), result)
        emit('P_' + kind.upper(), len(result))
    emit('P_FAILED', failed)


def cmd_put_props(cfg, epname, bucket, prefix, bdir, sel, workers, want_acls):
    """Put saved tags (and, on the same server, ACLs) back on restored objects."""
    ep = _ep_for(cfg, epname)
    pre = prefix.strip('/') + '/' if prefix.strip('/') else ''
    keys = set(read_lines(sel))
    failed = done = 0
    for kind in ('tags', 'acls'):
        if kind == 'acls' and want_acls != '1':
            continue
        saved = _side_load(os.path.join(bdir, kind + '.jsonl.gz'))
        items = [saved[k] for k in sorted(keys) if k in saved]

        def one(r, kind=kind):
            if kind == 'tags':
                body = ('<Tagging><TagSet>' + ''.join(
                    '<Tag><Key>%s</Key><Value>%s</Value></Tag>' % (_xml_escape(a), _xml_escape(b))
                    for a, b in sorted(r['t'].items())) + '</TagSet></Tagging>').encode('utf-8')
                q = 'tagging'
            else:
                body, q = r['acl'].encode('utf-8'), 'acl'
            import base64
            md5 = base64.b64encode(hashlib.md5(body).digest()).decode()
            try:
                st, rb, _ = s3_req(ep, 'PUT', bucket, pre + r['k'], [(q, '')], body,
                                   {'content-md5': md5, 'content-type': 'application/xml'}, timeout=30)
            except Exception as x:  # noqa: BLE001
                return r['k'], str(getattr(x, 'reason', x))
            return r['k'], '' if st in (200, 204) else 'HTTP %d %s' % (st, _xml_text(rb, 'Code'))
        errs = [e for e in _pool(workers, one, items) if e[1]]
        done += len(items) - len(errs)
        if errs:
            failed += len(errs)
            warn('%d object(s): could not restore %s (first: %s: %s)' % (len(errs), kind, errs[0][0], errs[0][1]))
    emit('PP_DONE', done)
    emit('PP_FAILED', failed)


# ---------- object versions ----------
def vpath(key, vid):
    """versions/<2 hex>/<sha256(key)>/<version id>: flat, no key-shaped paths."""
    h = hashlib.sha256(key.encode('utf-8', 'surrogateescape')).hexdigest()
    return os.path.join('versions', h[:2], h, re.sub(r'[^A-Za-z0-9._-]', '_', vid) or 'null')


def _list_versions(ep, bucket, prefix):
    import xml.etree.ElementTree as ET
    pre = prefix.strip('/') + '/' if prefix.strip('/') else ''
    out, km, vm = [], '', ''
    while True:
        q = [('versions', ''), ('max-keys', '1000')]
        if pre:
            q.append(('prefix', pre))
        if km:
            q.append(('key-marker', km))
        if vm:
            q.append(('version-id-marker', vm))
        st, body, _ = s3_req(ep, 'GET', bucket, '', q, timeout=60)
        if st != 200:
            die('cannot list object versions of %s: HTTP %d %s' % (bucket, st, _xml_text(body, 'Code')))
        root = ET.fromstring(body)
        ns = root.tag[:root.tag.index('}') + 1] if root.tag.startswith('{') else ''
        for el in root:
            tag = el.tag[len(ns):]
            if tag not in ('Version', 'DeleteMarker'):
                continue
            g = lambda n: (el.find(ns + n).text if el.find(ns + n) is not None else '') or ''
            key = g('Key')
            if pre:
                if not key.startswith(pre):
                    continue
                key = key[len(pre):]
            out.append({'k': key, 'v': g('VersionId') or 'null', 'm': g('LastModified'),
                        'latest': g('IsLatest') == 'true', 'dm': tag == 'DeleteMarker',
                        's': int(g('Size') or 0)})
        if _xml_text(body, 'IsTruncated') != 'true':
            break
        km, vm = _xml_text(body, 'NextKeyMarker'), _xml_text(body, 'NextVersionIdMarker')
        if not km:
            break
    return out


def cmd_versions_plan(cfg, epname, bucket, prefix, sd, keep, max_age_days, spec_json, prevdir=''):
    """Which non-current versions and delete markers to keep; writes versions plan to <sd>/versions.json."""
    ep = _ep_for(cfg, epname)
    spec = json.loads(spec_json or '{}')
    rows = load_state(sd)['rows'] if os.path.isfile(state_path(sd)) else {}
    keep, max_age = int(keep), int(max_age_days)
    cutoff = (time.time() - max_age * 86400) * 10 ** 9 if max_age > 0 else None
    by_key = {}
    for v in _list_versions(ep, bucket, prefix):
        by_key.setdefault(v['k'], []).append(v)
    have = set()
    if prevdir:
        for r in _side_load(os.path.join(prevdir, 'versions.jsonl.gz')).values():
            have.update((r['k'], v['v']) for v in r.get('vs', []))
    plan, nbytes, newbytes = [], 0, 0
    for k, vs in by_key.items():
        if key_problem(k):
            continue
        # a key kept in the backup, or a deleted one that passes the filters
        if k not in rows and not (vs and any(x['latest'] and x['dm'] for x in vs) and aws_selected(k, spec)):
            continue
        vs.sort(key=lambda x: mtime_ns(x['m']), reverse=True)
        older = [x for x in vs if not x['latest'] or x['dm']]
        n = 0
        for x in older:
            if x['latest'] and not x['dm']:
                continue
            if cutoff is not None and mtime_ns(x['m']) < cutoff:
                continue
            if not x['dm']:
                n += 1
                if keep and n > keep:
                    continue
                nbytes += x['s']
                if (k, x['v']) not in have:
                    newbytes += x['s']
            x['p'] = '' if x['dm'] else vpath(k, x['v'])
            plan.append(x)
    with open(os.path.join(sd, 'versions.json'), 'w', encoding='utf-8') as fh:
        json.dump(plan, fh, ensure_ascii=False)
    emit('V_COUNT', sum(1 for x in plan if not x['dm']))
    emit('V_MARKERS', sum(1 for x in plan if x['dm']))
    emit('V_BYTES', nbytes)
    emit('V_NEW_BYTES', newbytes)


def cmd_versions_fetch(cfg, epname, bucket, prefix, sd, part, prevdir, workers):
    """Make <part>/versions hold exactly the planned versions (kept ones are hardlinks), write the manifest."""
    ep = _ep_for(cfg, epname)
    pre = prefix.strip('/') + '/' if prefix.strip('/') else ''
    with open(os.path.join(sd, 'versions.json'), encoding='utf-8') as fh:
        plan = json.load(fh)
    prev = {}
    if prevdir:
        for r in _side_load(os.path.join(prevdir, 'versions.jsonl.gz')).values():
            for v in r.get('vs', []):
                prev[(r['k'], v['v'])] = v
    want = {x['p']: x for x in plan if not x['dm']}
    vroot = os.path.join(part, 'versions')
    os.makedirs(vroot, exist_ok=True)
    for rel, path in walk_files(vroot):
        x = want.get(os.path.join('versions', rel))
        if x is None or os.lstat(path).st_size != x['s']:
            os.unlink(path)                       # not wanted any more, or a partial download
    prune_empty_dirs(vroot)
    todo = [x for x in want.values() if not os.path.exists(os.path.join(part, x['p']))]

    def one(x):
        dst = os.path.join(part, x['p'])
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        tmp = dst + '.part'
        try:
            st, body, _ = s3_req(ep, 'GET', bucket, pre + x['k'], [('versionId', x['v'])], out_path=tmp, timeout=600)
        except Exception as e:  # noqa: BLE001
            return x, str(getattr(e, 'reason', e))
        if st != 200:
            return x, 'HTTP %d %s' % (st, _xml_text(body, 'Code'))
        if os.path.getsize(tmp) != x['s']:
            os.unlink(tmp)
            return x, 'size mismatch'
        os.replace(tmp, dst)
        return x, ''
    errs = [e for e in _pool(workers, one, todo) if e[1]]
    if errs:
        warn('%d version(s) could not be downloaded (first: %s v%s: %s)' % (len(errs), errs[0][0]['k'],
                                                                           errs[0][0]['v'], errs[0][1]))
    failed = {(x['k'], x['v']) for x, _ in errs}
    recs = {}
    for x in plan:
        if (x['k'], x['v']) in failed:
            continue
        v = {'v': x['v'], 'm': x['m'], 'dm': x['dm']}
        if not x['dm']:
            p = prev.get((x['k'], x['v']))
            v.update({'s': x['s'], 'p': x['p'],
                      'h': p['h'] if p and p.get('s') == x['s'] and p.get('h') else sha256_file(os.path.join(part, x['p']))})
        recs.setdefault(x['k'], {'k': x['k'], 'vs': []})['vs'].append(v)
    for r in recs.values():
        r['vs'].sort(key=lambda v: mtime_ns(v['m']))
    _side_write(os.path.join(part, 'versions.jsonl.gz'), recs)
    emit('VF_COUNT', sum(1 for r in recs.values() for v in r['vs'] if not v['dm']))
    emit('VF_FAILED', len(errs))
    emit('VF_DOWNLOADED', len(todo) - len(errs))


def cmd_verify_versions(bdir, full, workers):
    recs = _side_load(os.path.join(bdir, 'versions.jsonl.gz'))
    items = [v for r in recs.values() for v in r['vs'] if not v['dm']]
    probs = []

    def one(v):
        p = os.path.join(bdir, v['p'])
        if not os.path.isfile(p):
            return 'MISSING  version %s' % v['p']
        if os.path.getsize(p) != v['s']:
            return 'SIZE     version %s' % v['p']
        if full == '1' and sha256_file(p) != v['h']:
            return 'HASH     version %s' % v['p']
        return ''
    probs = [e for e in _pool(workers, one, items) if e]
    for e in probs:
        print(e)
    print('checked %d object versions: %s' % (len(items), 'OK' if not probs else '%d problem(s)' % len(probs)))
    sys.exit(1 if probs else 0)


def cmd_put_versions(cfg, epname, bucket, prefix, bdir, prefix_sel, globs_json):
    """Replay saved history oldest first: PUT each version, DELETE where a delete marker was."""
    ep = _ep_for(cfg, epname)
    pre = prefix.strip('/') + '/' if prefix.strip('/') else ''
    globs = json.loads(globs_json or '[]')
    psel = prefix_sel.strip('/')
    recs = _side_load(os.path.join(bdir, 'versions.jsonl.gz'))
    done = failed = 0
    for k in sorted(recs):
        if psel and not (k.startswith(psel + '/') or k == psel):
            continue
        if globs and not any(fnmatch.fnmatchcase(k, g) for g in globs):
            continue
        for v in recs[k]['vs']:
            try:
                if v['dm']:
                    st, b, _ = s3_req(ep, 'DELETE', bucket, pre + k, timeout=60)
                else:
                    if v['s'] > 5 * 1024 ** 3:
                        warn('%s version %s is over 5 GB: not replayed' % (k, v['v']))
                        failed += 1
                        continue
                    st, b, _ = s3_req(ep, 'PUT', bucket, pre + k, timeout=3600,
                                      body_path=os.path.join(bdir, v['p']), body_sha256=v.get('h'))
            except Exception as x:  # noqa: BLE001
                st, b = 0, str(getattr(x, 'reason', x))
            if st in (200, 204):
                done += 1
            else:
                failed += 1
                if failed <= 3:
                    warn('could not replay %s version %s: %s' % (k, v['v'], b if st == 0 else 'HTTP %d %s' % (st, _xml_text(b, 'Code'))))
    emit('PV_DONE', done)
    emit('PV_FAILED', failed)


def cmd_versioning_on(cfg, epname, bucket):
    st, body = s3_get(_ep_for(cfg, epname), bucket, 'versioning')
    print(_xml_text(body, 'Status') if st == 200 else 'unknown')


# ---------- prefix split / shards ----------
def split_label(name, prefix):
    lab = re.sub(r'[^A-Za-z0-9._-]', '_', prefix.strip('/'))
    if lab != prefix.strip('/') or lab.startswith('.'):
        lab = '%s-%08x' % (lab.lstrip('.') or 'p', __import__('zlib').crc32(prefix.encode('utf-8', 'surrogateescape')))
    return '%s__%s' % (name, lab)


def cmd_shard_plan(name, base_prefix, shard):
    """stdin: top-level folder names. stdout: label US prefix US root(0/1) for this host's share (US = \\x1f)."""
    import zlib
    idx, n = (int(x) for x in shard.split('/')) if shard else (1, 1)
    base = base_prefix.strip('/')
    rows = [('%s__root' % name, base, '1')]
    for line in sys.stdin:
        d = line.strip().strip('/')
        if d:
            rows.append((split_label(name, d), (base + '/' + d) if base else d, '0'))
    for lab, pfx, root in rows:
        key = '' if root == '1' else pfx
        if root == '1' and idx != 1:
            continue
        if root == '0' and zlib.crc32(key.encode('utf-8', 'surrogateescape')) % n != idx - 1:
            continue
        print('%s\x1f%s\x1f%s' % (lab, pfx, root))


# ---------- status (per-label inventory) / audit ----------
def last_drill(bdir, label):
    rep_dir = os.path.join(bdir, 'reports')
    try:
        pat = re.compile(r'^drill_%s_\d{8}T\d{6}Z\.txt$' % re.escape(label))
        names = sorted(n for n in os.listdir(rep_dir) if pat.match(n))
    except OSError:
        return None
    if not names:
        return None
    res, when = '', names[-1].rsplit('_', 1)[-1].replace('.txt', '')
    with open(os.path.join(rep_dir, names[-1]), encoding='utf-8', errors='replace') as fh:
        for line in fh:
            if line.startswith('result:'):
                res = line.split(':', 1)[1].strip()
    return {'at': when, 'result': res}


def build_status(bdir, host, version):
    now = int(time.time())
    labels = []
    for lab in labels_in(bdir):
        bs = list_backups(os.path.join(bdir, lab))
        if not bs:
            continue
        goods = [b for b in bs if b[1]]
        newest, m = bs[0][0], bs[0][2]
        g = goods[0][2] if goods else {}
        fin = int(g.get('finished_epoch') or (ts_epoch(goods[0][0]) if goods else 0))
        labels.append({
            'label': lab, 'source': m.get('source'), 'bucket': m.get('bucket'), 'format': m.get('format'),
            'backups': len(bs), 'good_backups': len(goods), 'newest': newest, 'newest_verify': m.get('verify'),
            'last_good': goods[0][0] if goods else None, 'last_good_age_s': (now - fin) if fin else None,
            'objects': g.get('objects'), 'bytes': g.get('bytes'), 'skipped': g.get('skipped'),
            'offsite': g.get('offsite') or None, 'encrypted': g.get('encrypted'), 'drill': last_drill(bdir, lab),
        })
    return {'host': host, 'tool': 'bucketool', 'version': version, 'backup_dir': bdir,
            'generated': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(now)), 'labels': labels}


def cmd_status(bdir, host, version, fmt):
    st = build_status(bdir, host, version)
    if fmt == 'json':
        print(json.dumps(st, indent=2, ensure_ascii=False))
        return
    if not st['labels']:
        print('  (no backups in %s)' % bdir)
        return
    print('  %-28s %-18s %8s %9s %10s  %-10s %-10s %s' % ('LABEL', 'LAST GOOD', 'AGE', 'OBJECTS', 'SIZE',
                                                         'VERIFY', 'OFFSITE', 'LAST DRILL'))
    for l in st['labels']:
        age = l['last_good_age_s']
        agestr = '-' if age is None else ('%dh' % (age // 3600) if age < 172800 else '%dd' % (age // 86400))
        d = l['drill']
        print('  %-28s %-18s %8s %9s %10s  %-10s %-10s %s' % (
            l['label'], l['last_good'] or 'NONE', agestr, l['objects'] or 0, human(l['bytes'] or 0),
            l['newest_verify'] or '?', 'yes' if l['offsite'] else '-', ('%s %s' % (d['result'], d['at'])) if d else '-'))


AUDIT_INTS = {'exit', 'duration_s', 'uid', 'objects', 'bytes', 'skipped', 'freed_bytes', 'rto_s', 'status'}
AUDIT_BOOLS = {'dry_run'}


def _audit_val(k, v):
    """Audit fields are strings unless the key is known numeric/boolean: caller input is never parsed."""
    if k in AUDIT_INTS and re.fullmatch(r'-?\d+', v):
        return int(v)
    if k in AUDIT_BOOLS:
        return v == 'true'
    return v


def cmd_event(path, pairs):
    ev = {'at': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())}
    for p in pairs:
        k, _, v = p.partition('=')
        ev[k] = _audit_val(k, v)
    with open(path, 'a', encoding='utf-8') as fh:
        fh.write(json.dumps(ev, ensure_ascii=False) + '\n')


def cmd_audit(path, events, pairs):
    rec = {}
    for p in pairs:
        k, _, v = p.partition('=')
        rec[k] = _audit_val(k, v)
    rec['events'] = []
    if events and os.path.isfile(events):
        with open(events, encoding='utf-8') as fh:
            for l in fh:
                try:
                    rec['events'].append(json.loads(l))
                except ValueError:
                    rec['events'].append({'unreadable_event': l.strip()[:500]})
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o640)
    with os.fdopen(fd, 'a', encoding='utf-8') as fh:
        fh.write(json.dumps(rec, ensure_ascii=False, sort_keys=True) + '\n')
        fh.flush()
        os.fsync(fh.fileno())


# ---------- MCP key ----------
def mcp_key(cfg):
    """The API key for `bucketool mcp`: from env_file (named by mcp.token_env) or from mcp.token_file.
    Printed once, to be captured by the shell and handed to the server through its environment."""
    node = dict(SECTION_DEFAULTS['mcp'])
    node.update(cfg.get('mcp') or {})
    if node['token_file']:
        path = os.path.expanduser(expand(str(node['token_file'])))
        try:
            st = os.stat(path)
            if st.st_mode & 0o004:
                die('mcp.token_file %s is readable by everybody; chmod 0640 it' % path)
            with open(path, encoding='utf-8') as fh:
                val = fh.read().strip()
        except OSError:
            die('mcp.token_file %s cannot be read' % path)
    else:
        name = str(node['token_env'])
        if not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*', name):
            die('mcp.token_env must be the NAME of a variable in env_file (e.g. BUCKETOOL_MCP_KEY)')
        val = os.environ.get(name, '').strip()
    if len(val) < 32:
        die('mcp: the API key is missing or shorter than 32 characters (set it in env_file, never on the command line)')
    return val


# ---------- main ----------
def with_cfg(path):
    cfg = load_cfg(path)
    if not isinstance(cfg, dict):
        die('config root must be a mapping')
    envf = cfg.get('env_file')
    if envf:
        for p in ([envf] if isinstance(envf, str) else envf):
            load_env_file(os.path.expanduser(expand(str(p))))
    return deep_expand(cfg)


def main():
    a = sys.argv[1:]
    if not a:
        die('no mode')
    mode = a[0]
    if mode == 'url':
        ep = build_endpoint(dict(parse_s3_url(a[1]), name='url', url=a[1]))
        for k in ('engine', 'provider', 'endpoint', 'region', 'access_key'):
            print('%-12s %s' % (k, ep[k] or '-'))
        print('%-12s %s' % ('secret_key', '****' if ep['secret_key'] else '-'))
        print('%-12s %s' % ('id', endpoint_id(ep)))
        for k, v in sorted(ep['options'].items()):
            print('%-12s %s=%s' % ('option', k, v))
        return
    if mode == 'send-mail':
        send_mail(with_cfg(a[1]), a[2])   # credentials resolve inside the helper, never via argv
        return
    cfg_modes = ('defaults', 'section', 'names', 'source', 'target', 'endpoint', 'url-endpoint',
                 'label-policy', 'discover', 'bucket-owner', 'engines', 'bucket-status', 'fetch-props',
                 'put-props', 'versions-plan', 'versions-fetch', 'put-versions', 'versioning', 'mcp-key')
    if mode in cfg_modes:
        cfg = with_cfg(a[1])
        if mode == 'defaults':
            for k, v in effective_defaults(cfg).items():
                emit(a[2] + k.upper(), v)
        elif mode == 'section':
            emit_section(cfg, a[2], a[3])
        elif mode == 'mcp-key':
            print(mcp_key(cfg))
        elif mode == 'names':
            for e in entries(cfg, a[2]):
                if a[2] != 'sources' or as_bool(e.get('enabled', True), 'enabled'):
                    print(e['name'])
        elif mode == 'source':
            for k, v in build_source(cfg, find(cfg, 'sources', a[2]), effective_defaults(cfg)).items():
                emit(a[3] + k, v)
        elif mode == 'target':
            for k, v in build_target(cfg, find(cfg, 'targets', a[2])).items():
                emit(a[3] + k, v)
        elif mode == 'endpoint':
            emit_endpoint(build_endpoint(find(cfg, 'endpoints', a[2]), effective_defaults(cfg)['engine']), a[3], a[4])
        elif mode == 'url-endpoint':
            emit_endpoint(build_endpoint(dict(parse_s3_url(a[2]), name='url', url=a[2]),
                                         effective_defaults(cfg)['engine']), a[3], a[4])
        elif mode == 'engines':
            d = effective_defaults(cfg)['engine']
            names = set()
            for e in entries(cfg, 'endpoints'):
                names.add(str(e.get('engine') or (parse_s3_url(str(e['url'])).get('engine') if e.get('url') else '') or d).lower())
            print(' '.join(sorted(names or {d})))
        elif mode == 'label-policy':
            cmd_label_policy(cfg, a[2], a[3])
        elif mode == 'discover':
            cmd_discover(cfg, a[2], a[3])
        elif mode == 'fetch-props':
            cmd_fetch_props(cfg, *a[2:11])
        elif mode == 'put-props':
            cmd_put_props(cfg, *a[2:9])
        elif mode == 'versions-plan':
            cmd_versions_plan(cfg, *a[2:10])
        elif mode == 'versions-fetch':
            cmd_versions_fetch(cfg, *a[2:9])
        elif mode == 'put-versions':
            cmd_put_versions(cfg, *a[2:8])
        elif mode == 'versioning':
            cmd_versioning_on(cfg, a[2], a[3])
        elif mode == 'bucket-status':
            cmd_bucket_status(cfg, a[2], a[3], a[4])
        elif mode == 'bucket-owner':
            cmd_bucket_owner(cfg, a[2], a[3])
        return
    handlers = {
        'estimate': lambda: cmd_estimate(a[1], a[2]),
        'reconcile': lambda: cmd_reconcile(a[1], a[2], a[3], a[4], a[5], a[6], a[7]),
        'gate': lambda: cmd_gate(a[1], a[2], a[3]),
        'finalize': lambda: cmd_finalize(a[1], a[2], a[3], a[4], a[5]),
        'members': lambda: cmd_members(a[1], a[2]),
        'meta-set': lambda: cmd_meta_set(a[1], a[2:]),
        'meta-get': lambda: print((read_meta(a[1]) or {}).get(a[2], '')),
        'resolve': lambda: cmd_resolve(a[1], a[2]),
        'pick': lambda: cmd_pick(a[1], a[2], a[3] if len(a) > 3 else ''),
        'retention': lambda: cmd_retention(*a[1:9]),
        'freeable': lambda: cmd_freeable(a[1]),
        'verify-tree': lambda: cmd_verify_tree(a[1], a[2], a[3] == '1', a[4], a[5], a[6], a[7]),
        'verify-tar': lambda: cmd_verify_tar(a[1], a[2] == '1', a[3]),
        'verify-zip': lambda: cmd_verify_zip(a[1], a[2], a[3] == '1', a[4]),
        'verify-target': lambda: cmd_verify_target(a[1], a[2], a[3], a[4]),
        'select': lambda: cmd_select(a[1], a[2], a[3], a[4:]),
        'tar-extract': lambda: cmd_tar_extract(a[1], a[2]),
        'zip-pack': lambda: cmd_zip_pack(a[1], a[2], a[3], a[4]),
        'zip-extract': lambda: cmd_zip_extract(a[1], a[2], a[3]),
        'buckets': lambda: cmd_buckets(a[1], a[2]),
        'list': lambda: cmd_list(a[1], a[2] if len(a) > 2 else ''),
        'metrics': lambda: cmd_metrics(a[1]),
        'status': lambda: cmd_status(a[1], a[2], a[3], a[4] if len(a) > 4 else 'text'),
        'event': lambda: cmd_event(a[1], a[2:]),
        'audit': lambda: cmd_audit(a[1], a[2], a[3:]),
        'shard-plan': lambda: cmd_shard_plan(a[1], a[2], a[3]),
        'verify-versions': lambda: cmd_verify_versions(a[1], a[2], a[3]),
        'first-key': lambda: print(min(classify(load_listing(a[1]))[0], default='')),
        'aws-listing': lambda: cmd_aws_listing(a[1], a[2], a[3], a[4]),
        'aws-sync-args': lambda: cmd_aws_sync_args(a[1], a[2], a[3], a[4]),
        'aws-buckets': lambda: cmd_aws_buckets(a[1], a[2]),
        'aws-prefixes': lambda: cmd_aws_prefixes(a[1]),
        'aws-delete-batches': lambda: cmd_aws_delete_batches(a[1], a[2], a[3], a[4]),
        'stage-sel': lambda: cmd_stage_sel(a[1], a[2], a[3], a[4]),
        'sel-minus': lambda: cmd_sel_minus(a[1], a[2], a[3]),
        'listing-bytes': lambda: cmd_listing_bytes(a[1]),
        'count': lambda: print(len(load_listing(a[1]))),
    }
    if mode not in handlers:
        die('unknown helper mode %s' % mode)
    handlers[mode]()


if __name__ == '__main__':
    main()
PYEOF

# ===========================================================================
#  Globals
# ===========================================================================
CONFIG="${BUCKETOOL_CONFIG:-}"
DRY_RUN=false
ASSUME_YES=false
QUIET=false
VERBOSE=false
JSON_OUT=false
NO_OFFSITE=false
NO_PRUNE=false
RC_RETRIES=5                 # rclone --retries / aws max attempts (test lowers them to fail fast)
RC_LL_RETRIES=20
ALLOW_SHRINK=false
FORCE=false
R_VERSIONS=false             # restore: replay object history
R_NO_TAGS=false              # restore: leave tags/ACLs alone
WORST=0                      # 0 ok, 3 warnings, 1 failure — the exit status of a multi-source run

BOOT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/bucketool.XXXXXXXX")"
PY="$BOOT_DIR/bucketool.py"
RUNDIR=""                    # below backup_dir/.tmp once the config is loaded: docker can see it
CONTAINER=""                 # the rclone container currently running, killed on exit
RCLONE_MODE=""
RCLONE_BIN=""
RCLONE_VER=""
AWS_MODE=""
AWS_BIN=""
AWS_VER=""
CFG_LOG_FILE=""
declare -a DOCKER_MOUNTS=()
declare -A LOCK_FDS=()

kill_container() {
    if [[ -n $CONTAINER ]]; then docker kill "$CONTAINER" >/dev/null 2>&1 || true; CONTAINER=""; fi
}

RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$$"
RUN_T0=$SECONDS
CMD_NAME=""
CMD_ARGS=""

# One JSON line per run in defaults.audit_log: who ran what, when, and what came of it.
write_audit() {
    local rc="$1"
    [[ -n ${CFG_AUDIT_LOG:-} && -n $CMD_NAME && -f $PY ]] || return 0
    # the person behind the run: audit login uid first (survives sudo/su), then sudo's record
    local who="" luid=""
    [[ -r /proc/self/loginuid ]] && luid="$(</proc/self/loginuid)"
    if [[ $luid =~ ^[0-9]+$ && $luid != 4294967295 ]]; then who="$(id -nu "$luid" 2>/dev/null || echo "uid$luid")"
    elif [[ $EUID -eq 0 && -n ${SUDO_USER:-} ]]; then who="$SUDO_USER"
    else who="$(id -un 2>/dev/null || echo "uid$(id -u)")"; fi
    python3 "$PY" audit "$CFG_AUDIT_LOG" "${RUNDIR:+$RUNDIR/audit.events}" \
        "run_id=$RUN_ID" "at=$(date -u +%Y-%m-%dT%H:%M:%SZ)" "host=$(hostname)" "user=$who" "uid=$(id -u)" \
        "command=$CMD_NAME" "args=$CMD_ARGS" "exit=$rc" "duration_s=$(( SECONDS - RUN_T0 ))" \
        "dry_run=$DRY_RUN" "version=$BUCKETOOL_VERSION" "config=${CONFIG:-}" 2>/dev/null \
        || printf 'bucketool: cannot write audit log %s\n' "$CFG_AUDIT_LOG" >&2
}

event() {  # event key=value...   (recorded in this run's audit entry)
    [[ -n ${CFG_AUDIT_LOG:-} && -n $RUNDIR ]] || return 0
    cfgpy event "$RUNDIR/audit.events" "$@" 2>/dev/null || true
}

cleanup() {
    local rc=$?
    kill_container
    write_audit "$rc"
    rm -rf "$BOOT_DIR" 2>/dev/null || true
    [[ -n $RUNDIR && $RUNDIR == */.tmp/run.* ]] && rm -rf "$RUNDIR" 2>/dev/null
    return 0
}
trap cleanup EXIT
trap 'err "aborted (signal)"; exit 130' INT TERM

# A process environment can carry RCLONE_* settings (RCLONE_INPLACE, a config
# file with other remotes ...). None of them may leak into a backup run.
scrub_rclone_env() {
    local v
    for v in $(compgen -e); do [[ $v == RCLONE_* ]] && unset "$v"; done
    export RCLONE_CONFIG=/dev/null
}
scrub_rclone_env

# ===========================================================================
#  Logging
# ===========================================================================
if [[ -t 1 ]]; then C_R=$'\e[31m'; C_G=$'\e[32m'; C_Y=$'\e[33m'; C_B=$'\e[36m'; C_0=$'\e[0m'
else C_R=''; C_G=''; C_Y=''; C_B=''; C_0=''; fi

_ts() { date '+%Y-%m-%d %H:%M:%S'; }
json_esc() {  # JSON string body (no quotes)
    local s="$1"
    s="${s//\\/\\\\}"; s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"; s="${s//$'\t'/\\t}"; s="${s//$'\r'/\\r}"
    s="${s//[[:cntrl:]]/ }"
    printf '%s' "$s"
}
_write_log() {  # _write_log <level> <message>
    [[ -n $CFG_LOG_FILE ]] || return 0
    if [[ ${CFG_LOG_FORMAT:-text} == json ]]; then
        printf '{"ts":"%s","level":"%s","run_id":"%s","host":"%s","command":"%s","msg":"%s"}\n' \
            "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$RUN_ID" "$(json_esc "${HOSTNAME:-}")" "$(json_esc "$CMD_NAME")" \
            "$(json_esc "$2")" >>"$CFG_LOG_FILE" 2>/dev/null || true
    else
        local p=""
        [[ $1 == info ]] || p="${1^^}: "
        printf '[%s] %s%s\n' "$(_ts)" "$p" "$2" >>"$CFG_LOG_FILE" 2>/dev/null || true
    fi
}
log()  { $QUIET || printf '%s[%s]%s %s\n' "$C_B" "$(_ts)" "$C_0" "$*"; _write_log info "$*"; }
ok()   { $QUIET || printf '%s[%s] OK%s %s\n' "$C_G" "$(_ts)" "$C_0" "$*"; _write_log ok "$*"; }
warn() { printf '%s[%s] WARN%s %s\n' "$C_Y" "$(_ts)" "$C_0" "$*" >&2; _write_log warn "$*"; }
err()  { printf '%s[%s] ERROR%s %s\n' "$C_R" "$(_ts)" "$C_0" "$*" >&2; _write_log error "$*"; }
die()  { err "$*"; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

confirm() {
    $ASSUME_YES && return 0
    local reply
    printf '%s%s%s [y/N] ' "$C_Y" "$1" "$C_0" >&2
    read -r reply </dev/tty || return 1
    [[ $reply =~ ^[Yy]([Ee][Ss])?$ ]]
}

human() { local b=${1:-0}; awk -v b="$b" 'BEGIN{u="B KB MB GB TB";split(u,a," ");i=1;while(b>=1024&&i<5){b/=1024;i++}printf (i==1?"%d%s":"%.1f%s"),b,a[i]}'; }

to_bytes() {  # 500M / 20G / 1T / 1024 -> bytes, or -1
    local s="${1^^}" n u
    [[ $s =~ ^([0-9]+)([KMGT]?)I?B?$ ]] || { echo -1; return; }
    n=${BASH_REMATCH[1]}; u=${BASH_REMATCH[2]}
    case $u in K) n=$((n << 10)) ;; M) n=$((n << 20)) ;; G) n=$((n << 30)) ;; T) n=$((n << 40)) ;; esac
    echo "$n"
}

worst() {  # worst <status>: fold a per-source status into the run status
    local s=$1
    if (( s == 3 )); then (( WORST == 1 )) || WORST=3
    elif (( s != 0 )); then WORST=1; fi
}

now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# ===========================================================================
#  Config
# ===========================================================================
cfgpy() { python3 "$PY" "$@"; }

# eval the shell assignments a helper mode prints; a parse error stops the run
cfg_eval() {
    local out
    out="$(cfgpy "$@")" || exit 1
    eval "$out"
}

find_config() {
    [[ -n $CONFIG ]] && { [[ -f $CONFIG ]] || die "config not found: $CONFIG"; return; }
    local c
    for c in ./bucketool.yml ./bucketool.yaml ./bucketool.json \
             "$SCRIPT_DIR/bucketool.yml" "$SCRIPT_DIR/bucketool.yaml" "$SCRIPT_DIR/bucketool.json" \
             /etc/bucketool/bucketool.yml /etc/bucketool/bucketool.yaml /etc/bucketool/bucketool.json; do
        [[ -f $c ]] && { CONFIG="$c"; return; }
    done
    die "no config found. Pass -c <file> or create ./bucketool.yml (see bucketool.example.yml)"
}

# `sudo bucketool ...` on a host whose timers run as the service account: files it creates
# (.tmp, locks, reports, the log) must stay usable by that account, so become it.
drop_privileges() {
    [[ $EUID -eq 0 && -z ${BUCKETOOL_AS_OWNER:-} && -d $CFG_BACKUP_DIR ]] || return 0
    local owner
    owner="$(stat -c %U "$CFG_BACKUP_DIR" 2>/dev/null || true)"
    [[ -n $owner && $owner != root && $owner != UNKNOWN ]] || return 0
    have runuser || { warn "backup_dir belongs to $owner but runuser is missing — running as root"; return 0; }
    export BUCKETOOL_AS_OWNER=1
    rm -rf "$BOOT_DIR"
    trap - EXIT
    exec runuser -u "$owner" -- "$SCRIPT_PATH" ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}
}

load_config() {
    have python3 || die "python3 is required"
    find_config
    CONFIG="$(cd "$(dirname "$CONFIG")" && pwd)/$(basename "$CONFIG")"
    cfg_eval defaults "$CONFIG" CFG_
    drop_privileges
    cfg_eval section "$CONFIG" notify NOTIFY_
    cfg_eval section "$CONFIG" metrics METRICS_
    cfg_eval section "$CONFIG" offsite OFFSITE_
    cfg_eval section "$CONFIG" drill DRILL_
    cfg_eval section "$CONFIG" catalog CATALOG_
    [[ $CFG_BACKUP_DIR == /* ]] || die "defaults.backup_dir must be an absolute path"
    mkdir -p "$CFG_BACKUP_DIR" 2>/dev/null || die "cannot create backup_dir: $CFG_BACKUP_DIR"
    chmod 0700 "$CFG_BACKUP_DIR" 2>/dev/null || true
    RUNDIR="$CFG_BACKUP_DIR/.tmp/run.$$"
    mkdir -p "$RUNDIR" "$CFG_BACKUP_DIR/reports" || die "cannot write below $CFG_BACKUP_DIR"
    if [[ -n $CFG_LOG_FILE ]]; then
        mkdir -p "$(dirname "$CFG_LOG_FILE")" 2>/dev/null || true
        touch "$CFG_LOG_FILE" 2>/dev/null || { warn "cannot write $CFG_LOG_FILE — logging to the console only"; CFG_LOG_FILE=""; }
    fi
    if [[ -n $CFG_AUDIT_LOG ]]; then
        mkdir -p "$(dirname "$CFG_AUDIT_LOG")" 2>/dev/null || true
        { : >>"$CFG_AUDIT_LOG"; } 2>/dev/null || die "cannot append to audit_log $CFG_AUDIT_LOG — fix it, or unset audit_log"
    fi
    write_meta_mapper
    if [[ $CFG_MIN_FREE_SPACE != *% ]] && (( $(to_bytes "$CFG_MIN_FREE_SPACE") < 0 )); then
        die "defaults.min_free_space: '$CFG_MIN_FREE_SPACE' is neither a size (20G) nor a percentage (10%)"
    fi
}

# ===========================================================================
#  Locks — fatal when they cannot be had (never run unlocked)
#    global shared   : backup, verify, restore, drill
#    global exclusive: prune
#    label-<x> excl. : one backup of a label at a time
# ===========================================================================
lock() {  # lock <name> <shared|exclusive> [try]
    have flock || die "flock (util-linux) is required"
    local name="$1" mode=-x fd
    [[ $2 == shared ]] && mode=-s
    mkdir -p "$CFG_BACKUP_DIR/.locks"
    if [[ -n ${LOCK_FDS[$name]:-} ]]; then fd=${LOCK_FDS[$name]}
    else exec {fd}>>"$CFG_BACKUP_DIR/.locks/$name.lock" || die "cannot open lock $name"; LOCK_FDS[$name]=$fd; fi
    flock -n "$mode" "$fd" && return 0
    [[ ${3:-} == try ]] && return 1
    log "waiting up to ${CFG_LOCK_WAIT}s for lock '$name' (another bucketool run holds it)"
    flock -w "$CFG_LOCK_WAIT" "$mode" "$fd" && return 0
    die "lock '$name' is still held by another bucketool run after ${CFG_LOCK_WAIT}s"
}

# ===========================================================================
#  rclone — native binary if new enough, otherwise a pinned container
# ===========================================================================
version_ge() { [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" == "$2" ]]; }

resolve_rclone() {
    [[ -n $RCLONE_MODE ]] && return 0
    local c v
    if [[ $CFG_RCLONE != docker ]]; then
        for c in "${BUCKETOOL_RCLONE:-}" "$SCRIPT_DIR/bin/rclone" /opt/bucketool/bin/rclone "$(command -v rclone 2>/dev/null || true)"; do
            [[ -n $c && -x $c ]] || continue
            v="$("$c" version 2>/dev/null | sed -n '1s/^rclone v\([0-9.]*\).*/\1/p')"
            if [[ -n $v ]] && version_ge "$v" "$RCLONE_MIN"; then
                RCLONE_MODE=native; RCLONE_BIN="$c"; RCLONE_VER="$v"; return 0
            fi
            [[ -n $v ]] && warn "ignoring $c: rclone v$v is older than v$RCLONE_MIN"
        done
        [[ $CFG_RCLONE == native ]] && die "no rclone >= v$RCLONE_MIN found (install it, run install.sh --with-rclone, or set rclone: docker)"
    fi
    have docker && docker info >/dev/null 2>&1 \
        || die "no usable rclone: install rclone >= v$RCLONE_MIN (install.sh --with-rclone) or make docker available"
    if ! docker image inspect "$CFG_RCLONE_IMAGE" >/dev/null 2>&1; then
        log "pulling $CFG_RCLONE_IMAGE"
        docker pull -q "$CFG_RCLONE_IMAGE" >/dev/null || die "cannot pull $CFG_RCLONE_IMAGE"
    fi
    RCLONE_MODE=docker
    RCLONE_VER="$(docker run --rm "$CFG_RCLONE_IMAGE" version 2>/dev/null | sed -n '1s/^rclone v\([0-9.]*\).*/\1/p')"
}

rclone_exec() {  # rclone with no extra flags; stdout passes through, stdin only for rcat
    # Anything else gets /dev/null: rclone (and docker -i) would otherwise eat the
    # stdin of a surrounding `while read` loop.
    if [[ ${1:-} != rcat ]]; then rclone_exec_in "$@" </dev/null; else rclone_exec_in "$@"; fi
}

rclone_exec_in() {
    [[ -n $RCLONE_MODE ]] || resolve_rclone
    if [[ $RCLONE_MODE == native ]]; then
        timeout --foreground --kill-after=60 "$CFG_TIMEOUT" "$RCLONE_BIN" "$@"
    else
        container_run "$CFG_RCLONE_IMAGE" RCLONE_ "$@"
    fi
}

# rclone with the run's transfer settings; stderr is kept for error summaries
rclone_run() {
    local -a f=(--retries "$RC_RETRIES" --low-level-retries "$RC_LL_RETRIES" --contimeout 15s --transfers "${X_TRANSFERS:-$CFG_TRANSFERS}"
                --checkers "${X_CHECKERS:-$CFG_CHECKERS}" --stats 0)
    local bw="${X_BWLIMIT:-$CFG_BWLIMIT}"
    [[ -n $bw ]] && f+=(--bwlimit "$bw")
    if $VERBOSE; then f+=(-v); else f+=(-q); fi
    f+=(${CFG_RCLONE_FLAGS[@]+"${CFG_RCLONE_FLAGS[@]}"})
    : >"${ERR_FILE:-$RUNDIR/rclone.err}"
    if $VERBOSE; then rclone_exec "$@" "${f[@]}" 2> >(tee "${ERR_FILE:-$RUNDIR/rclone.err}" >&2)
    else rclone_exec "$@" "${f[@]}" 2>"${ERR_FILE:-$RUNDIR/rclone.err}"; fi
}

rclone_err() { grep -v '^[[:space:]]*$' "${ERR_FILE:-$RUNDIR/rclone.err}" 2>/dev/null | tail -3 | tr '\n' ' ' || true; }

declare -A EP_CACHE=()
use_endpoint() {  # use_endpoint <endpoint-name> <REMOTE> <PFX>   (resolved once per run, kept in memory)
    local v r="RCLONE_CONFIG_${2^^}_" k="$1|$2|$3" out
    for v in $(compgen -e); do [[ $v == "$r"* ]] && unset "$v"; done
    if [[ -z ${EP_CACHE[$k]+x} ]]; then
        out="$(cfgpy endpoint "$CONFIG" "$1" "$2" "$3")" || exit 1
        EP_CACHE[$k]="$out"
    fi
    eval "${EP_CACHE[$k]}"
}

# ===========================================================================
#  Containers (rclone and aws-cli images): backup_dir is bind-mounted at the
#  same path, so every file handed over lives below it.
# ===========================================================================
container_run() {  # container_run <image> <env-prefix> args...
    local image="$1" envp="$2"; shift 2
    local -a envs=() mounts=() m v
    for v in $(compgen -e); do [[ $v == "$envp"* ]] && envs+=(-e "$v"); done
    mounts=(--mount "type=bind,src=$CFG_BACKUP_DIR,dst=$CFG_BACKUP_DIR")
    for m in ${DOCKER_MOUNTS[@]+"${DOCKER_MOUNTS[@]}"}; do mounts+=(--mount "type=bind,src=$m,dst=$m"); done
    CONTAINER="bucketool-$$-$RANDOM"
    local rc=0
    timeout --foreground --kill-after=60 "$CFG_TIMEOUT" docker run --rm -i --init --pull never --name "$CONTAINER" \
        --network host --user "$(id -u):$(id -g)" -e HOME=/tmp ${envs[@]+"${envs[@]}"} "${mounts[@]}" \
        -w "$CFG_BACKUP_DIR" "$image" "$@" || rc=$?
    if (( rc == 0 )); then CONTAINER=""; else kill_container; fi   # a timeout kills the client, not the container
    return $rc
}

# ===========================================================================
#  aws-cli engine (endpoint or defaults `engine: aws`)
# ===========================================================================
resolve_aws() {
    [[ -n $AWS_MODE ]] && return 0
    local v
    if [[ $CFG_RCLONE != docker ]] && have aws; then
        v="$(aws --version 2>/dev/null | sed -n 's#^aws-cli/\([0-9.]*\).*#\1#p')"
        if [[ -n $v ]] && version_ge "$v" 2.0.0; then AWS_MODE=native; AWS_BIN="$(command -v aws)"; AWS_VER="$v"; return 0; fi
        [[ -n $v ]] && warn "ignoring aws-cli v$v: v2 is required"
    fi
    have docker && docker info >/dev/null 2>&1 || die "engine aws needs aws-cli v2 or docker"
    if ! docker image inspect "$CFG_AWS_IMAGE" >/dev/null 2>&1; then
        log "pulling $CFG_AWS_IMAGE"
        docker pull -q "$CFG_AWS_IMAGE" >/dev/null || die "cannot pull $CFG_AWS_IMAGE"
    fi
    AWS_MODE=docker
    AWS_VER="$(docker run --rm "$CFG_AWS_IMAGE" --version 2>/dev/null | sed -n 's#^aws-cli/\([0-9.]*\).*#\1#p')"
}

aws_bw() {  # rclone-style bwlimit -> aws max_bandwidth ('' if not expressible)
    local b="${1^^}"
    [[ -z $b ]] && return 0
    if [[ $b =~ ^([0-9]+)([KMG]?)$ ]]; then printf '%s%sB/s' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
    else warn "bwlimit '$1' (timetable) is not supported by the aws engine — running unlimited"; fi
}

aws_exec() {  # aws_exec <role> [--stdin] args...   credentials exported only inside a subshell
    local role="$1"; shift
    local stdin=false
    [[ ${1:-} == --stdin ]] && { stdin=true; shift; }
    resolve_aws
    local p cfgf ps bw ep_url
    p="$(role_pfx "$role")"; cfgf="$RUNDIR/aws-$role.$BASHPID.cfg"; ps="$(gv "${p}PATH_STYLE")"
    bw="$(aws_bw "${X_BWLIMIT:-$CFG_BWLIMIT}")"; ep_url="$(gv "${p}EPURL")"
    {
        echo '[default]'
        echo 's3 ='
        echo "    max_concurrent_requests = ${X_TRANSFERS:-$CFG_TRANSFERS}"
        if [[ $ps == true || ( -z $ps && $(gv "${p}PROVIDER") != AWS ) ]]; then echo '    addressing_style = path'; fi
        [[ -n $bw ]] && echo "    max_bandwidth = $bw"
    } >"$cfgf"
    local -a ep=(--cli-connect-timeout 15)
    [[ -n $ep_url ]] && ep+=(--endpoint-url "$ep_url")
    (
        trap kill_container EXIT
        local v
        if [[ $(gv "${p}ENV_AUTH") != true ]]; then
            for v in $(compgen -e); do [[ $v == AWS_* ]] && unset "$v"; done
            AWS_ACCESS_KEY_ID="$(gv "${p}AK")"; AWS_SECRET_ACCESS_KEY="$(gv "${p}SK")"
            export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SHARED_CREDENTIALS_FILE=/dev/null
            if [[ -n $(gv "${p}TOKEN") ]]; then AWS_SESSION_TOKEN="$(gv "${p}TOKEN")"; export AWS_SESSION_TOKEN; fi
        fi
        AWS_DEFAULT_REGION="$(gv "${p}REGION")"
        export AWS_CONFIG_FILE="$cfgf" AWS_PAGER="" AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-us-east-1}"
        # aws-cli >= 2.23 sends CRC checksums by default, which many S3-compatible servers reject
        export AWS_REQUEST_CHECKSUM_CALCULATION=when_required AWS_RESPONSE_CHECKSUM_VALIDATION=when_required
        export AWS_MAX_ATTEMPTS="$RC_RETRIES" AWS_RETRY_MODE=standard
        if [[ $AWS_MODE == native ]]; then
            if $stdin; then timeout --foreground --kill-after=60 "$CFG_TIMEOUT" "$AWS_BIN" ${ep[@]+"${ep[@]}"} "$@"
            else timeout --foreground --kill-after=60 "$CFG_TIMEOUT" "$AWS_BIN" ${ep[@]+"${ep[@]}"} "$@" </dev/null; fi
        else
            if $stdin; then container_run "$CFG_AWS_IMAGE" AWS_ ${ep[@]+"${ep[@]}"} "$@"
            else container_run "$CFG_AWS_IMAGE" AWS_ ${ep[@]+"${ep[@]}"} "$@" </dev/null; fi
        fi
    )
}

aws_run() {  # aws_run <role> args...   stderr kept for error summaries
    : >"${ERR_FILE:-$RUNDIR/rclone.err}"
    if $VERBOSE; then aws_exec "$@" 2> >(tee "${ERR_FILE:-$RUNDIR/rclone.err}" >&2)
    else aws_exec "$@" 2>"${ERR_FILE:-$RUNDIR/rclone.err}"; fi
}

aws_s3() {  # aws_s3 <role> <s3-subcommand> args...
    local role="$1" sub="$2"; shift 2
    local -a q=()
    case "$sub" in
        cp|sync|mv) q=(--only-show-errors --no-progress) ;;
        rm)         q=(--only-show-errors) ;;
    esac
    aws_run "$role" s3 "$sub" "$@" ${q[@]+"${q[@]}"}
}

# ===========================================================================
#  S3 operations — one function per operation, rclone or aws-cli per endpoint.
#  A location is <role> <bucket> <prefix>; roles: SRC, DST (targets), OFF.
# ===========================================================================
gv() { eval "printf '%s' \"\${$1-}\""; }
role_pfx() { case "$1" in SRC) echo SEP_ ;; DST) echo DEP_ ;; OFF) echo OEP_ ;; CAT) echo CEP_ ;; *) die "bad role $1" ;; esac; }

# Object metadata (Content-Type, Cache-Control, Content-Disposition, user metadata) travels as
# user.* xattrs on the backup files. The mapper runs in both directions: it drops the file
# attributes rclone would otherwise add to restored objects (mode, uid, atime ...) and, on
# download, any such keys in object metadata, so a crafted object cannot make setuid files.
write_meta_mapper() {
    META_MAPPER="$RUNDIR/meta-map.sh"
    cat >"$META_MAPPER" <<'MAPPER'
#!/bin/sh
# Download (s3 -> local): object metadata named like file attributes (s3fs/goofys keep
#   uid, gid, mode ...) is renamed to bucketool-orig-*, so it is kept but never applied to
#   the backup file; btime/tier are server facts, not metadata.
# Upload (local -> s3): the backup file's own attributes are dropped and the renamed
#   object metadata gets its original name back.
exec awk 'BEGIN { RS = "\001" }
function drop(k) {
    gsub("," "[[:space:]]*\"" k "\"[[:space:]]*:[[:space:]]*\"[^\"\\\\]*\"", "")
    gsub("\"" k "\"[[:space:]]*:[[:space:]]*\"[^\"\\\\]*\"[[:space:]]*,", "")
    gsub("\"" k "\"[[:space:]]*:[[:space:]]*\"[^\"\\\\]*\"", "")
}
{
    if ($0 ~ /"SrcFsType"[[:space:]]*:[[:space:]]*"local"/) {
        n = split("atime btime mode uid gid rdev tier", ks, " ")
        for (i = 1; i <= n; i++) drop(ks[i])
        gsub(/"bucketool-orig-/, "\"")
    } else {
        drop("btime"); drop("tier")
        gsub(/"(atime|mode|uid|gid|rdev)"[[:space:]]*:/, "@@BKT@@&")
        gsub(/@@BKT@@"/, "\"bucketool-orig-")
    }
    printf "%s", $0
}'
MAPPER
}

meta_flags() {  # meta_flags <true|false> -> META array (rclone engine only)
    META=()
    [[ $1 == true ]] || return 0
    if [[ $META_MAPPER == *[[:space:]]* ]]; then
        warn "backup_dir contains a space: object metadata is not carried (rclone cannot run the mapper)"
        return 0
    fi
    META=(-M --metadata-mapper "sh $META_MAPPER")
}
eng() { local e; e="$(gv "$(role_pfx "$1")ENGINE")"; printf '%s' "${e:-rclone}"; }
rpath() { printf '%s:%s%s' "$1" "$2" "${3:+/$3}"; }
s3url() { printf 's3://%s/%s' "$1" "${2:+$2/}"; }
joinp() { local a="${1%/}" b="${2#/}"; printf '%s' "${a:+$a${b:+/}}$b"; }

aws_spec() {  # the source's filters as JSON for the aws engine
    local mx=""
    local -a rootx=()
    [[ ${SPLIT_ROOT:-0} == 1 ]] && rootx=('*/?*')         # split root label: top-level objects only (a 'dir/' key stays, and is reported)
    [[ -n ${SRC_MAX_SIZE:-} ]] && mx="$(to_bytes "$SRC_MAX_SIZE")"
    python3 -c 'import json,sys
a=sys.argv[1:]; i=a.index("--"); j=a.index("--", i + 1)
print(json.dumps({"max_size": int(a[0]) if a[0] not in ("", "-1") else None, "include": a[1:i], "exclude": a[i+1:j]}))' \
        "$mx" ${SRC_INCLUDE[@]+"${SRC_INCLUDE[@]}"} -- ${SRC_EXCLUDE[@]+"${SRC_EXCLUDE[@]}"} ${rootx[@]+"${rootx[@]}"} --
}

s3_list() {  # s3_list <role> <bucket> <prefix> <out> [filtered] -> lsjson-shaped file, keys relative to prefix
    local role="$1" b="$2" pre="$3" out="$4" filtered="${5:-}"
    if [[ $(eng "$role") == aws ]]; then
        local -a pa=()
        [[ -n $pre ]] && pa=(--prefix "$pre/")
        aws_run "$role" s3api list-objects-v2 --bucket "$b" ${pa[@]+"${pa[@]}"} --output json >"$out.raw" || return 1
        local spec='{}'
        [[ -n $filtered ]] && spec="$(aws_spec)"
        cfgpy aws-listing "$out.raw" "$out" "$pre" "$spec"
    else
        local -a f=()
        [[ -n $filtered ]] && f=(${FILT[@]+"${FILT[@]}"})
        rclone_run lsjson -R --fast-list --use-server-modtime --no-mimetype ${f[@]+"${f[@]}"} "$(rpath "$role" "$b" "$pre")" >"$out"
    fi
}

s3_download() {  # s3_download <role> <bucket> <prefix> <data-dir> <keys-file> <state-dir>
    local role="$1" b="$2" pre="$3" data="$4" keys="$5" sd="$6"
    if [[ $(eng "$role") == aws ]]; then
        # everything already on disk is current (reconcile unlinked the rest), so a
        # sync downloads exactly the missing objects; s3transfer writes temp files
        # and renames them, which never touches a hardlinked inode
        cfgpy aws-sync-args "$sd" "$(aws_spec)" "$sd/listing.json.toobig" "$sd/aws.args" || return 1
        local -a xa=()
        mapfile -d '' -t xa <"$sd/aws.args"
        aws_s3 "$role" sync "$(s3url "$b" "$pre")" "$data" ${xa[@]+"${xa[@]}"}
    else
        meta_flags "${X_METADATA:-$CFG_METADATA}"
        rclone_run copy --files-from-raw "$keys" --no-check-dest --fast-list --use-server-modtime ${META[@]+"${META[@]}"} \
            "$(rpath "$role" "$b" "$pre")" "$data"
    fi
}

s3_buckets() {  # s3_buckets <role> <out>  -> lsjson-shaped list of buckets
    if [[ $(eng "$1") == aws ]]; then
        aws_run "$1" s3api list-buckets --output json >"$2.raw" && cfgpy aws-buckets "$2.raw" "$2"
    else
        rclone_run lsjson --dirs-only "$1:" >"$2"
    fi
}

s3_bucket_exists() {  # s3_bucket_exists <role> <bucket>
    if [[ $(eng "$1") == aws ]]; then aws_run "$1" s3api head-bucket --bucket "$2" >/dev/null 2>&1
    else rclone_run lsf --max-depth 1 "$1:$2" >/dev/null 2>&1; fi
}

s3_peek() {  # s3_peek <role> <bucket> <prefix>: can we list it at all?
    if [[ $(eng "$1") == aws ]]; then
        local -a pa=()
        [[ -n $3 ]] && pa=(--prefix "$3/")
        aws_run "$1" s3api list-objects-v2 --bucket "$2" ${pa[@]+"${pa[@]}"} --max-items 1 >/dev/null
    else rclone_run lsf --max-depth 1 "$(rpath "$1" "$2" "$3")" >/dev/null; fi
}

s3_is_empty() {  # s3_is_empty <role> <bucket> <prefix>  (0 = provably empty; any error counts as not empty)
    if ! s3_bucket_exists "$1" "$2"; then
        # missing bucket is empty; an unreachable server is not
        s3_buckets "$1" "$RUNDIR/empty-check.json" || return 1
        python3 -c 'import json,sys; sys.exit(1 if any(i.get("Path")==sys.argv[2] for i in json.load(open(sys.argv[1]))) else 0)' \
            "$RUNDIR/empty-check.json" "$2"
        return
    fi
    if [[ $(eng "$1") == aws ]]; then
        local -a pa=()
        [[ -n $3 ]] && pa=(--prefix "$3/")
        [[ "$(aws_run "$1" s3api list-objects-v2 --bucket "$2" ${pa[@]+"${pa[@]}"} --max-items 1 \
              --query 'Contents[0].Key' --output text 2>/dev/null)" == None ]]
    else
        local out
        out="$(rclone_run lsf -R --files-only "$(rpath "$1" "$2" "$3")")" || return 1
        [[ -z $out ]]
    fi
}

s3_mkbucket() {  # s3_mkbucket <role> <bucket>
    if [[ $(eng "$1") == aws ]]; then aws_s3 "$1" mb "s3://$2"
    else rclone_run mkdir "$1:$2"; fi
}

s3_upload() {  # s3_upload <role> <src-dir> <sel> <bucket> <prefix> <merge|skip-existing|mirror> <scope>
    local role="$1" src="$2" sel="$3" b="$4" pre="$5" mode="$6" scope="$7"
    if [[ $(eng "$role") == aws ]]; then
        local stage="$RUNDIR/upload" use="$sel"
        rm -rf "$stage"; mkdir -p "$stage"
        if [[ $mode == skip-existing ]]; then
            s3_list "$role" "$b" "$pre" "$RUNDIR/upload-existing.json" || return 1
            cfg_eval sel-minus "$sel" "$RUNDIR/upload-existing.json" "$RUNDIR/upload.sel"
            use="$RUNDIR/upload.sel"
        fi
        cfg_eval stage-sel "$src" "$use" "$stage" link
        case "$mode" in
            mirror) aws_s3 "$role" sync "$(joinp "$stage" "$scope")" "$(s3url "$b" "$(joinp "$pre" "$scope")")" --delete ;;
            *)      (( X_COUNT == 0 )) || aws_s3 "$role" cp --recursive "$stage" "$(s3url "$b" "$pre")" ;;
        esac
    else
        local dest; dest="$(rpath "$role" "$b" "$pre")"
        meta_flags "$CFG_METADATA"
        case "$mode" in
            mirror) rclone_run sync "$(joinp "$src" "$scope")" "$(joinp "$dest" "$scope")" --s3-no-check-bucket ${META[@]+"${META[@]}"} ;;
            skip-existing) rclone_run copy --ignore-existing --files-from-raw "$sel" --s3-no-check-bucket ${META[@]+"${META[@]}"} "$src" "$dest" ;;
            *) rclone_run copy --files-from-raw "$sel" --s3-no-check-bucket ${META[@]+"${META[@]}"} "$src" "$dest" ;;
        esac
    fi
}

s3_marker() {  # s3_marker <role> <bucket> <prefix> <marker/>
    if [[ $(eng "$1") == aws ]]; then aws_run "$1" s3api put-object --bucket "$2" --key "$(joinp "$3" "$4")" >/dev/null
    else rclone_run mkdir --s3-directory-markers "$(rpath "$1" "$2" "$3")/${4%/}"; fi
}

s3_delete_sel() {  # s3_delete_sel <role> <bucket> <prefix> <sel> <markers-file>
    local role="$1" b="$2" pre="$3" sel="$4" markers="$5" f
    if [[ $(eng "$role") == aws ]]; then
        local rc=0
        while IFS= read -r f; do
            aws_run "$role" s3api delete-objects --bucket "$b" --delete "file://$f" >/dev/null || rc=1
        done < <(cfgpy aws-delete-batches "$sel" "$markers" "$pre" "$RUNDIR/delete")
        return $rc
    fi
    if [[ -s $sel ]]; then rclone_run delete --files-from-raw "$sel" "$(rpath "$role" "$b" "$pre")" || return 1; fi
    rclone_run rmdirs --s3-directory-markers --leave-root "$(rpath "$role" "$b" "$pre")" 2>/dev/null || true
}

s3_check_full() {  # s3_check_full <role> <bucket> <prefix> <local-dir> <sel> <backup-dir>: byte-level check
    local role="$1" b="$2" pre="$3" local_dir="$4" sel="$5" bk="$6"
    if [[ $(eng "$role") == aws ]]; then
        local tmp="$RUNDIR/check"
        rm -rf "$tmp"; mkdir -p "$tmp"
        disk_guard "$CFG_BACKUP_DIR" "$(cfgpy listing-bytes "$RUNDIR/target.json")" 0 "downloading the target for a full check" || return 1
        aws_s3 "$role" sync "$(s3url "$b" "$pre")" "$tmp" || return 1
        cfgpy verify-tree "$bk" "$tmp" 1 "$CFG_HASH_WORKERS" "" "$sel" ""
        local rc=$?
        rm -rf "$tmp"
        return $rc
    fi
    rclone_run check --download --one-way --files-from-raw "$sel" "$local_dir" "$(rpath "$role" "$b" "$pre")"
}

s3_read_one() {  # s3_read_one <role> <bucket> <prefix> <key>
    if [[ $(eng "$1") == aws ]]; then
        aws_run "$1" s3api head-object --bucket "$2" --key "$(joinp "$3" "$4")" >/dev/null
    else rclone_run cat --count 1 "$(rpath "$1" "$2" "$3")/$4" >/dev/null; fi
}

s3_write_probe() {  # s3_write_probe <role> <bucket> <prefix>
    local key; key="$(joinp "$3" ".bucketool-probe-$$")"
    if [[ $(eng "$1") == aws ]]; then
        echo probe | aws_run "$1" --stdin s3 cp - "s3://$2/$key" --only-show-errors && aws_s3 "$1" rm "s3://$2/$key"
    else
        echo probe | rclone_run rcat "$1:$2/$key" && rclone_run deletefile "$1:$2/$key"
    fi
}

s3_versioning() {  # s3_versioning <role> <bucket> -> Enabled | Suspended | ...
    if [[ $(eng "$1") == aws ]]; then aws_run "$1" s3api get-bucket-versioning --bucket "$2" --query Status --output text 2>/dev/null
    else rclone_run backend versioning "$1:$2" 2>/dev/null; fi
}

s3_put_dir() {  # s3_put_dir <role> <local-dir> <bucket> <prefix> [exclude-data]
    if [[ $(eng "$1") == aws ]]; then
        local -a x=()
        [[ -n ${5:-} ]] && x=(--exclude 'data/*')
        aws_s3 "$1" cp --recursive "$2" "$(s3url "$3" "$4")" ${x[@]+"${x[@]}"}
    else
        local -a x=()
        [[ -n ${5:-} ]] && x=(--filter "- data/**")
        rclone_run copy "$2" "$(rpath "$1" "$3" "$4")" ${x[@]+"${x[@]}"}
    fi
}

s3_subdirs() {  # s3_subdirs <role> <bucket> <prefix>  -> immediate "folder" names
    if [[ $(eng "$1") == aws ]]; then
        local -a pa=()
        [[ -n $3 ]] && pa=(--prefix "$3/")
        aws_run "$1" s3api list-objects-v2 --bucket "$2" ${pa[@]+"${pa[@]}"} --delimiter / --output json >"$RUNDIR/dirs.$BASHPID.raw" \
            && cfgpy aws-prefixes "$RUNDIR/dirs.$BASHPID.raw"
    else
        rclone_run lsf --dirs-only "$(rpath "$1" "$2" "$3")" 2>/dev/null | sed 's#/$##'
    fi
}

s3_purge() {  # s3_purge <role> <bucket> <prefix>
    if [[ $(eng "$1") == aws ]]; then aws_s3 "$1" rm --recursive "$(s3url "$2" "$3")"
    else rclone_run purge "$(rpath "$1" "$2" "$3")"; fi
}

engine_version() {  # engine_version <role>
    if [[ $(eng "$1") == aws ]]; then resolve_aws; printf 'aws-cli %s' "$AWS_VER"
    else resolve_rclone; printf 'rclone %s' "$RCLONE_VER"; fi
}

# pre-resolve the engines the config uses, so subshells do not each probe them
resolve_engines() {
    local e
    for e in $(cfgpy engines "$CONFIG"); do
        case "$e" in rclone) resolve_rclone ;; aws) resolve_aws ;; esac
    done
}

# ===========================================================================
#  Disk, notifications, metrics
# ===========================================================================
disk_guard() {  # disk_guard <dir> <need-bytes> <need-inodes> <what>
    local dir="$1" need="$2" inodes="${3:-0}" what="$4" size avail margin ia
    read -r size avail < <(df -B1 --output=size,avail "$dir" | tail -1)
    if [[ $CFG_MIN_FREE_SPACE == *% ]]; then margin=$(( size / 100 * ${CFG_MIN_FREE_SPACE%\%} ))
    else margin=$(to_bytes "$CFG_MIN_FREE_SPACE"); fi
    if (( avail - need < margin )); then
        err "$what needs $(human "$need") and must leave $(human "$margin") free (min_free_space), but only $(human "$avail") is available on $dir"
        return 1
    fi
    ia="$(df --output=iavail "$dir" | tail -1 | tr -d ' ')"
    if [[ $ia =~ ^[0-9]+$ ]] && (( ia > 0 && inodes > ia )); then
        err "$what needs about $inodes inodes, only $ia are free on $dir"
        return 1
    fi
}

json_str() { python3 -c 'import json,sys;print(json.dumps(sys.argv[1]))' "$1"; }

scheduled_run() {  # 0 = unattended (cron, systemd, a timer); 1 = a human is watching
    # BUCKETOOL_SCHEDULED decides it outright when you set it: 1/true/yes/on force
    # the scheduled answer, 0/false/no/off force the manual one. It is the reliable
    # switch for wrappers; the units in systemd/ set it.
    case "${BUCKETOOL_SCHEDULED:-}" in
        1 | true | TRUE | True | yes | y | on) return 0 ;;
        0 | false | FALSE | False | no | n | off) return 1 ;;
        "") ;;
        *) warn "BUCKETOOL_SCHEDULED='$BUCKETOOL_SCHEDULED' is not a boolean — deciding on its own" ;;
    esac
    # Without it: cron and systemd never hand the run a terminal, an operator does.
    if [[ -t 0 || -t 1 || -t 2 ]]; then return 1; fi
    return 0
}

alert_wanted() {  # alert_wanted <status-word> — is this status on the notify.status list?
    local s
    for s in ${NOTIFY_STATUS[@]+"${NOTIFY_STATUS[@]}"}; do
        [[ $s == "$1" ]] && return 0
    done
    return 1
}

alert_allowed() {  # alert_allowed <status-word> — may an alert leave the machine?
    if [[ ${NOTIFY_ONLY_SCHEDULED:-true} == true ]] && ! scheduled_run; then
        $VERBOSE && log "alerts skipped: manual run (notify.only_scheduled: true)"
        return 1
    fi
    alert_wanted "$1"
}

mail_alert_allowed() {  # mail may override notify.only_scheduled for itself
    local gate="${NOTIFY_EMAIL_ONLY_SCHEDULED:-${NOTIFY_ONLY_SCHEDULED:-true}}"
    if [[ $gate == true ]] && ! scheduled_run; then
        $VERBOSE && log "alert mail skipped: manual run (notify.email.only_scheduled: true)"
        return 1
    fi
    alert_wanted "$1"
}

mail_alert() {  # mail_alert <subject> <body> — never fails the run
    [[ ${NOTIFY_EMAIL_ENABLED:-false} == true ]] || return 0
    if $DRY_RUN; then return 0; fi
    have python3 || return 0
    local subject="$1" body="$2" payload out
    payload="$(mktemp "${TMPDIR:-/tmp}/bucketool-mail.XXXXXX")" || { warn "alert mail: cannot build the request"; return 0; }
    chmod 600 "$payload" 2>/dev/null || true
    python3 -c 'import json,sys
json.dump({"subject": sys.argv[1], "body": sys.argv[2], "version": sys.argv[3]},
          open(sys.argv[4], "w", encoding="utf-8"))' "$subject" "$body" "$BUCKETOOL_VERSION" "$payload" \
        || warn "alert mail: cannot write the request"
    if out="$(cfgpy send-mail "$CONFIG" "$payload" 2>&1)"; then
        [[ -n $out ]] && log "${out#bucketool: }"
    else
        warn "alert ${out#bucketool: }"
    fi
    rm -f "$payload"
    return 0
}

notify() {  # notify <status> <summary>
    local status="$1" summary="$2" word=ok
    (( status == 1 )) && word=failed
    (( status == 3 )) && word=warning
    # A healthcheck beacon only says "the job ran, and here is how it went"; it is
    # not a message to a person, so it follows every real run, manual ones included.
    if ! $DRY_RUN && have curl && [[ -n $NOTIFY_HEALTHCHECK_URL ]]; then
        local u="$NOTIFY_HEALTHCHECK_URL"
        (( status == 1 )) && u="${u%/}/fail"
        printf 'url = "%s"\n' "$u" | curl -K - -fsS -m 15 --retry 3 -o /dev/null --data-raw "$summary" 2>/dev/null \
            || warn "healthcheck ping failed"
    fi
    if [[ -n $NOTIFY_WEBHOOK ]] && have curl && alert_allowed "$word"; then
        curl -fsS -m 15 --retry 2 -o /dev/null -X POST -H 'Content-Type: application/json' \
            -d "{\"tool\":\"bucketool\",\"host\":$(json_str "$(hostname)"),\"status\":\"$word\",\"summary\":$(json_str "$summary")}" \
            -K <(printf 'url = "%s"\n' "$NOTIFY_WEBHOOK") 2>/dev/null || warn "webhook notification failed"
    fi
    if [[ ${NOTIFY_EMAIL_ENABLED:-false} == true ]] && mail_alert_allowed "$word"; then
        local host mode
        host="$(hostname 2>/dev/null || echo unknown)"
        if scheduled_run; then mode=scheduled; else mode=manual; fi
        mail_alert "[$word] $summary" "$(printf '%s\n\nhost:     %s\nconfig:   %s\nfinished: %s\nrun type: %s\n' \
            "$summary" "$host" "$CONFIG" "$(_ts)" "$mode")"
    fi
    return 0
}

hc_start() {
    [[ -n $NOTIFY_HEALTHCHECK_URL ]] && have curl && ! $DRY_RUN || return 0
    printf 'url = "%s"\n' "${NOTIFY_HEALTHCHECK_URL%/}/start" | curl -K - -fsS -m 10 --retry 2 -o /dev/null 2>/dev/null || true
}

write_metrics() {
    catalog_push
    [[ -n $METRICS_TEXTFILE_DIR ]] && ! $DRY_RUN || return 0
    local prom="$METRICS_TEXTFILE_DIR/bucketool.prom"
    { cfgpy metrics "$CFG_BACKUP_DIR" >"$prom.$$" && mv -f "$prom.$$" "$prom"; } 2>/dev/null \
        || warn "cannot write metrics to $METRICS_TEXTFILE_DIR"
}

# ===========================================================================
#  Compression / archives
# ===========================================================================
zstd_level() { local l=${1:-6}; (( l < 1 )) && l=1; (( l > 19 )) && l=19; echo "$l"; }
gzip_level() { local l=${1:-6}; (( l < 1 )) && l=1; (( l > 9 )) && l=9; echo "$l"; }

decomp_cmd() {  # archive name -> decompressor reading stdin
    case "${1%.age}" in
        *.tar.zst) zstd -dcq --long=27 ;;
        *.tar.gz)  if have pigz; then pigz -dc; else gzip -dc; fi ;;
        *) die "not a tar archive: $1" ;;
    esac
}

check_identity() {
    [[ -n $CFG_AGE_IDENTITY_FILE ]] || die "this archive is encrypted: set defaults.age_identity_file to restore or fully verify it"
    [[ -r $CFG_AGE_IDENTITY_FILE ]] || die "cannot read age identity file $CFG_AGE_IDENTITY_FILE"
    local perm; perm="$(stat -c %a "$CFG_AGE_IDENTITY_FILE")"
    [[ $perm =~ [0-7]00$ ]] || die "age identity file $CFG_AGE_IDENTITY_FILE is readable by others (mode $perm) — chmod 600 it"
    have age || die "age is not installed"
}

archive_stream() {  # archive_stream <archive> -> uncompressed tar on stdout
    local a="$1"
    if [[ $a == *.age ]]; then
        check_identity
        age -d -i "$CFG_AGE_IDENTITY_FILE" "$a" | decomp_cmd "$a"
    else
        decomp_cmd "$a" <"$a"
    fi
}

find_archive() {  # find_archive <backup-dir> -> path of its archive (if any)
    local f
    for f in "$1"/*.tar.zst "$1"/*.tar.gz "$1"/*.tar.zst.age "$1"/*.tar.gz.age "$1"/*.zip; do
        [[ -f $f ]] && { printf '%s' "$f"; return 0; }
    done
    return 1
}

pack_archive() {  # pack_archive <data-dir> <part-dir> <label>   (SRC_* loaded)
    local data="$1" part="$2" label="$3" fmt="$SRC_FORMAT" out members
    members="$RUNDIR/$label/members"
    if [[ $fmt == zip ]]; then
        out="$part/$label.zip"
        cfgpy zip-pack "$data" "$part/manifest.jsonl.gz" "$out.tmp" "$(gzip_level "$SRC_COMPRESSION_LEVEL")" || return 1
        mv "$out.tmp" "$out"; return 0
    fi
    cfgpy members "$part/manifest.jsonl.gz" "$members" || return 1
    local -a comp age_args=()
    case "$fmt" in
        tar.zst) have zstd || die "zstd is not installed (format tar.zst)"
                 out="$part/$label.tar.zst"
                 comp=(zstd -q -T0 "-$(zstd_level "$SRC_COMPRESSION_LEVEL")" -c)
                 [[ $SRC_ZSTD_LONG == true ]] && comp+=(--long=27) ;;
        tar.gz)  out="$part/$label.tar.gz"
                 if have pigz; then comp=(pigz "-$(gzip_level "$SRC_COMPRESSION_LEVEL")" -c)
                 else comp=(gzip "-$(gzip_level "$SRC_COMPRESSION_LEVEL")" -c); fi ;;
    esac
    if [[ $SRC_ENCRYPT == age ]]; then
        have age || die "age is not installed (encrypt: age)"
        local r
        for r in ${SRC_AGE_RECIPIENTS[@]+"${SRC_AGE_RECIPIENTS[@]}"}; do age_args+=(-r "$r"); done
        [[ -n $SRC_AGE_RECIPIENTS_FILE ]] && age_args+=(-R "$SRC_AGE_RECIPIENTS_FILE")
        out+=".age"
        tar -C "$data" --format=pax --owner=0 --group=0 --numeric-owner --xattrs --xattrs-include='user.*' \
            --null --verbatim-files-from -T "$members" -cf - | "${comp[@]}" | age "${age_args[@]}" >"$out.tmp" || return 1
    else
        tar -C "$data" --format=pax --owner=0 --group=0 --numeric-owner --xattrs --xattrs-include='user.*' \
            --null --verbatim-files-from -T "$members" -cf - | "${comp[@]}" >"$out.tmp" || return 1
    fi
    mv "$out.tmp" "$out"
}

# ===========================================================================
#  Verify a backup directory
# ===========================================================================
verify_backup() {  # verify_backup <backup-dir> <none|quick|full> [report-file] -> 0 ok / 1 problems
    local b="$1" level="$2" rep="${3:-}" fmt archive rc=0 full=0
    if [[ $level == none ]]; then cfgpy meta-set "$b/meta.json" verify=none; return 0; fi
    [[ $level == full ]] && full=1
    fmt="$(cfgpy meta-get "$b" format)"
    if ! (cd "$b" && sha256sum --quiet --strict -c SHA256SUMS); then
        err "$(basename "$b"): SHA256SUMS check failed"; rc=1
    fi
    case "$fmt" in
        snapshot)
            cfgpy verify-tree "$b" "$b/data" "$full" "$CFG_HASH_WORKERS" "$(dirname "$b")" "" "$rep" || rc=1
            if [[ -f $b/versions.jsonl.gz ]]; then
                cfgpy verify-versions "$b" "$full" "$CFG_HASH_WORKERS" || rc=1
            fi ;;
        zip)
            archive="$(find_archive "$b")" || { err "no archive in $b"; return 1; }
            cfgpy verify-zip "$archive" "$b/manifest.jsonl.gz" "$full" "$rep" || rc=1 ;;
        tar.*)
            archive="$(find_archive "$b")" || { err "no archive in $b"; return 1; }
            if (( full )) || [[ $archive != *.age ]]; then
                if [[ $archive == *.age && -z $CFG_AGE_IDENTITY_FILE ]]; then
                    err "full verify of an encrypted archive needs defaults.age_identity_file"; rc=1
                elif (( full )); then
                    archive_stream "$archive" | cfgpy verify-tar "$b/manifest.jsonl.gz" 1 "$rep" || rc=1
                else
                    # quick: the compressor's own checksums catch truncation and bit rot
                    case "$archive" in
                        *.zst) zstd -tq --long=27 "$archive" || { err "zstd integrity test failed: $archive"; rc=1; } ;;
                        *.gz)  gzip -t "$archive" || { err "gzip integrity test failed: $archive"; rc=1; } ;;
                    esac
                fi
            fi ;;
        *) err "$b: unknown format '$fmt'"; rc=1 ;;
    esac
    local res="${level}-ok"
    (( rc == 0 )) || res=failed
    cfgpy meta-set "$b/meta.json" "verify=$res" "verified_at=$(now_utc)"
    return $rc
}

# ===========================================================================
#  BACKUP
# ===========================================================================
src_path() { printf '%s/%s%s' "$SEP_URL" "$1" "${SRC_PREFIX:+/$SRC_PREFIX}"; }   # for messages

filter_flags() {  # rclone filter flags from the source's include/exclude
    FILT=()
    local p
    for p in ${SRC_EXCLUDE[@]+"${SRC_EXCLUDE[@]}"}; do FILT+=(--filter "- $p"); done
    for p in ${SRC_INCLUDE[@]+"${SRC_INCLUDE[@]}"}; do FILT+=(--filter "+ $p"); done
    (( ${#SRC_INCLUDE[@]} )) && FILT+=(--filter "- **")
    [[ ${SPLIT_ROOT:-0} == 1 ]] && FILT=(--filter "- */**" ${FILT[@]+"${FILT[@]}"})
    [[ -n $SRC_MAX_SIZE ]] && FILT+=(--max-size "$SRC_MAX_SIZE")
    return 0
}

prepare_snapshot_part() {  # sets PART; reuses an interrupted run when that is safe
    local ldir="$1" prev="$2" ts="$3" p newest="" pts
    for p in "$ldir"/*.part; do [[ -d $p ]] && newest="$p"; done
    for p in "$ldir"/*.part; do [[ -d $p && $p != "$newest" ]] && rm -rf "$p"; done
    PART="$ldir/$ts.part"
    if [[ -n $newest ]]; then
        pts="$(basename "$newest" .part)"
        if [[ -n $prev && $pts < $(basename "$prev") ]] || [[ -n $(find "$newest" -maxdepth 0 -mtime +"$CFG_PART_MAX_AGE_DAYS") ]]; then
            log "discarding stale interrupted run $pts"; rm -rf "$newest"
        else
            log "resuming interrupted run $pts"; mv "$newest" "$PART"
        fi
    fi
    mkdir -p "$PART"
    if [[ ! -d $PART/data ]]; then
        if [[ -n $prev && -d $prev/data ]]; then
            log "linking unchanged objects from $(basename "$prev")"
            cp -al "$prev/data" "$PART/data.tmp" || die "cp -al failed (backups must stay on one filesystem)"
            mv "$PART/data.tmp" "$PART/data"
        else
            mkdir -p "$PART/data"
        fi
    fi
    if [[ ! -d $PART/versions && -n $prev && -d $prev/versions ]]; then
        cp -al "$prev/versions" "$PART/versions.tmp" && mv "$PART/versions.tmp" "$PART/versions" \
            || die "cp -al of versions failed"
    fi
}

backup_label() {  # backup_label <source-name> <bucket> <label>   (SRC_* loaded; run in a subshell)
    local name="$1" bucket="$2" label="$3" t0=$SECONDS
    local ldir="$CFG_BACKUP_DIR/$label" work="$RUNDIR/$label" ts prev prevman="" prevdata="" data mode
    local srcpath; srcpath="$(src_path "$bucket")"
    local engine; engine="$(eng SRC)"
    X_TRANSFERS="$SRC_TRANSFERS"; X_CHECKERS="$SRC_CHECKERS"; X_BWLIMIT="$SRC_BWLIMIT"; X_METADATA="$SRC_METADATA"
    lock "label-$label" exclusive
    mkdir -p "$ldir" "$work"
    ts="$(date -u +%Y%m%dT%H%M%SZ)"
    while [[ -e $ldir/$ts ]]; do sleep 1; ts="$(date -u +%Y%m%dT%H%M%SZ)"; done
    local started; started="$(now_utc)"

    # 1. list once — no per-object HEAD requests
    filter_flags
    log "$label: listing $srcpath ($engine)"
    s3_list SRC "$bucket" "$SRC_PREFIX" "$work/listing.json" filtered \
        || die "$label: listing $srcpath failed: $(rclone_err)"

    # 2. what changed since the last good backup
    prev="$(cfgpy pick "$ldir" good)"
    [[ -n $prev ]] && prevman="$prev/manifest.jsonl.gz"
    cfg_eval estimate "$work/listing.json" "$prevman"
    log "$label: $E_FILES objects ($(human "$E_BYTES")) — new $E_NEW, changed $E_CHANGED, deleted $E_DELETED, unchanged $E_UNCHANGED"
    (( E_SKIPPED > 0 )) && warn "$label: $E_SKIPPED object(s) cannot be stored as files and will be skipped (see skipped.jsonl)"
    # A short or empty listing must not become the newest backup (and empty the off-site copy).
    if [[ -n $prev ]] && ! $ALLOW_SHRINK; then
        local prev_n; prev_n="$(cfgpy meta-get "$prev" objects)"; prev_n="${prev_n:-0}"
        if (( prev_n > 0 && E_FILES == 0 )); then
            die "$label: the listing is empty but $(basename "$prev") holds $prev_n objects — refusing (pass --allow-shrink if the bucket really was emptied)"
        fi
        if (( prev_n > 0 && E_DELETED * 100 > prev_n * CFG_MAX_DELETE_PERCENT )); then
            die "$label: $E_DELETED of $prev_n objects disappeared since $(basename "$prev") (> max_delete_percent ${CFG_MAX_DELETE_PERCENT}%) — refusing (pass --allow-shrink if that is expected)"
        fi
    fi
    if $DRY_RUN; then
        ok "$label: dry run — would download $E_DL_COUNT object(s), $(human "$E_DL_BYTES"), format $SRC_FORMAT"
        return 0
    fi

    # 3. room on disk
    local need=$(( E_DL_BYTES + E_LARGEST )) inodes=$(( E_DL_COUNT + E_DIRS ))
    [[ $SRC_FORMAT != snapshot ]] && need=$(( need + E_BYTES ))
    disk_guard "$ldir" "$need" "$inodes" "$label" || exit 1

    # 4. working tree: hardlinked copy of the previous snapshot, or the archive staging mirror
    if [[ $SRC_FORMAT == snapshot ]]; then
        prepare_snapshot_part "$ldir" "$prev" "$ts"
        data="$PART/data"; mode=snapshot
        [[ -n $prev ]] && prevdata="$prev/data"
    else
        rm -rf "$ldir"/*.part
        PART="$ldir/$ts.part"; mkdir -p "$PART"
        data="$CFG_BACKUP_DIR/.cache/$label/data"; mkdir -p "$data"; mode=cache
    fi
    cfg_eval reconcile "$mode" "$work/listing.json" "$prevman" "$prevdata" "$data" "$work" "$ldir/.redownload"

    # 5. download exactly what is missing (unlinked first, so older snapshots are never written)
    if (( R_DL_COUNT > 0 )); then
        log "$label: downloading $R_DL_COUNT object(s), $(human "$R_DL_BYTES")"
        s3_download SRC "$bucket" "$SRC_PREFIX" "$data" "$work/delta.txt" "$work" \
            || warn "$label: some transfers failed ($(rclone_err)) — checking what arrived"
    fi

    # 6. completeness gate: exactly the expected (key, size) set
    cfg_eval gate "$work" "$data" ""
    if (( G_MISMATCH > 0 )); then
        log "$label: $G_MISMATCH object(s) incomplete — retrying"
        s3_download SRC "$bucket" "$SRC_PREFIX" "$data" "$work/mismatch.txt" "$work" || true
        cfg_eval gate "$work" "$data" ""
    fi
    if (( G_MISMATCH > 0 )); then
        s3_list SRC "$bucket" "$SRC_PREFIX" "$work/relist.json" filtered \
            || die "$label: cannot re-list incomplete objects: $(rclone_err)"
        cfg_eval gate "$work" "$data" "$work/relist.json"
        (( G_DROPPED > 0 )) && warn "$label: $G_DROPPED object(s) changed or vanished on the source during the backup (see skipped.jsonl)"
        (( G_FAILED > 0 )) && die "$label: $G_FAILED object(s) could not be downloaded ($(head -3 "$work/failed.txt" | tr '\n' ' ')) — run kept and resumed next time"
    fi

    # 7. hashes + manifest
    cfg_eval finalize "$work" "$data" "$PART" "$CFG_HASH_WORKERS" "$mode"
    local prop_warn=0 v_count=0 n_tags=0
    if [[ $SRC_TAGS == true || $SRC_ACLS == true ]]; then
        log "$label: reading $( [[ $SRC_TAGS == true ]] && echo tags)$( [[ $SRC_TAGS == true && $SRC_ACLS == true ]] && echo ' and ')$( [[ $SRC_ACLS == true ]] && echo ACLs) of new and changed objects"
        cfg_eval fetch-props "$CONFIG" "$SRC_ENDPOINT" "$bucket" "$SRC_PREFIX" "$work" "$prev" "$PART" "$SRC_META_WORKERS" \
            "$([[ $SRC_TAGS == true ]] && echo 1 || echo 0)" "$([[ $SRC_ACLS == true ]] && echo 1 || echo 0)"
        (( P_FAILED > 0 )) && prop_warn=1
        n_tags="${P_TAGS:-0}"
    fi
    if [[ $SRC_VERSIONS == true ]]; then
        cfg_eval versions-plan "$CONFIG" "$SRC_ENDPOINT" "$bucket" "$SRC_PREFIX" "$work" "$SRC_VERSIONS_KEEP" \
            "$SRC_VERSIONS_MAX_AGE_DAYS" "$(aws_spec)" "$prev"
        log "$label: $V_COUNT older version(s) and $V_MARKERS delete marker(s) to keep, $(human "$V_NEW_BYTES") new"
        disk_guard "$ldir" "$V_NEW_BYTES" 0 "$label versions" || exit 1
        cfg_eval versions-fetch "$CONFIG" "$SRC_ENDPOINT" "$bucket" "$SRC_PREFIX" "$work" "$PART" "$prev" "$SRC_META_WORKERS"
        (( VF_FAILED > 0 )) && prop_warn=1
        v_count="$VF_COUNT"
    fi
    local archive_bytes=0 archive=""
    if [[ $mode == cache ]]; then
        log "$label: packing $SRC_FORMAT${SRC_ENCRYPT/none/} archive"
        pack_archive "$data" "$PART" "$label" || die "$label: packing the archive failed"
        archive="$(find_archive "$PART")"
        archive_bytes="$(stat -c %s "$archive")"
    fi
    (
        cd "$PART"
        local -a f=(manifest.jsonl.gz)
        [[ -f skipped.jsonl ]] && f+=(skipped.jsonl)
        local side
        for side in tags.jsonl.gz acls.jsonl.gz versions.jsonl.gz; do [[ -f $side ]] && f+=("$side"); done
        [[ -n $archive ]] && f+=("$(basename "$archive")")
        sha256sum -- "${f[@]}" >SHA256SUMS
    )

    # 8. commit: durable before the rename, meta.json last
    sync -f "$PART" 2>/dev/null || sync
    mv "$PART" "$ldir/$ts"
    local b="$ldir/$ts"
    cfgpy meta-set "$b/meta.json" "tool=bucketool" "version=$BUCKETOOL_VERSION" "label=$label" "source=$name" \
        "endpoint=$SEP_URL" "endpoint_id=$SEP_ID" "bucket=$bucket" "prefix=$SRC_PREFIX" "format=$SRC_FORMAT" \
        "split_prefix=${SPLIT_REL:-}" "tags=$n_tags" "versions=$v_count" \
        "encrypted=$([[ $SRC_ENCRYPT == age ]] && echo true || echo false)" "created=$ts" "started=$started" \
        "finished=$(now_utc)" "finished_epoch=$(date +%s)" "duration_s=$(( SECONDS - t0 ))" \
        "objects=$F_OBJECTS" "bytes=$F_BYTES" "markers=$F_MARKERS" "new=$F_NEW" "changed=$F_CHANGED" \
        "deleted=$F_DELETED" "unchanged=$F_UNCHANGED" "skipped=$F_SKIPPED" "unique_bytes=$F_UNIQUE" \
        "archive_bytes=$archive_bytes" "engine=$(engine_version SRC)" "verify=pending" "offsite="
    sync -f "$b" 2>/dev/null || true
    rm -f "$ldir/.redownload"
    [[ $mode == cache && $SRC_CACHE == drop ]] && rm -rf "$CFG_BACKUP_DIR/.cache/$label"

    # 9. verify what was written
    if ! verify_backup "$b" "$SRC_VERIFY" "$CFG_BACKUP_DIR/reports/verify_${label}_$ts.txt"; then
        err "$label: verification of $ts FAILED"; exit 1
    fi

    # 10. off-site copy
    local st=0
    if [[ $OFFSITE_ENABLED == true ]] && ! $NO_OFFSITE; then
        local ost=0
        offsite_push "$label" "$b" "$prev" || ost=$?
        if (( ost == 2 )); then st=1          # immutability policy not met: an alert, not a footnote
        elif (( ost != 0 )); then warn "$label: off-site copy failed: $(rclone_err)"; st=3; fi
    fi
    (( F_SKIPPED > 0 || F_WARNINGS > 0 || prop_warn > 0 )) && (( st == 0 )) && st=3
    event type=backup "label=$label" "backup=$ts" "source=$name" "bucket=$bucket" "objects=$F_OBJECTS" \
        "bytes=$F_BYTES" "skipped=$F_SKIPPED" "verify=$SRC_VERIFY-ok" "status=$st"
    local extra=""
    [[ $mode == snapshot ]] && extra=", $(human "$F_UNIQUE") new on disk"
    [[ $mode == cache ]] && extra=", archive $(human "$archive_bytes")"
    ok "$label: backup $ts — $F_OBJECTS objects, $(human "$F_BYTES")$extra, $(( SECONDS - t0 ))s"
    exit $st
}

backup_source() {  # backup_source <source-name>   (one subshell per label)
    local name="$1" st b
    cfg_eval source "$CONFIG" "$name" SRC_
    use_endpoint "$SRC_ENDPOINT" SRC SEP_
    local -a buckets=()
    if [[ $SRC_ALL_BUCKETS == true ]]; then
        s3_buckets SRC "$RUNDIR/buckets.json" \
            || { err "$name: cannot list buckets: $(rclone_err)"; printf '%s\t1\n' "$name" >>"$RUNDIR/results.tsv"; return 0; }
        mapfile -t buckets < <(cfgpy buckets "$RUNDIR/buckets.json" \
            "$(python3 -c 'import json,sys;print(json.dumps({"include":sys.argv[1:sys.argv.index("--")],"exclude":sys.argv[sys.argv.index("--")+1:]}))' \
               ${SRC_INCLUDE_BUCKETS[@]+"${SRC_INCLUDE_BUCKETS[@]}"} -- ${SRC_EXCLUDE_BUCKETS[@]+"${SRC_EXCLUDE_BUCKETS[@]}"})")
        (( ${#buckets[@]} )) || { warn "$name: no buckets matched"; printf '%s\t3\n' "$name" >>"$RUNDIR/results.tsv"; return 0; }
    else
        buckets=("$SRC_BUCKET")
    fi
    # one job per label, fields split by \x1f (not a tab: read collapses empty whitespace-separated fields):
    # label, bucket, prefix, root-only, prefix relative to the source's
    local -a jobs=()
    for b in "${buckets[@]}"; do
        local label="$name"
        [[ $SRC_ALL_BUCKETS == true ]] && label="${name}_$b"
        if [[ $SRC_SPLIT == prefix ]]; then
            local -a dirs=()
            mapfile -t dirs < <(s3_subdirs SRC "$b" "$SRC_PREFIX")
            local l p r
            while IFS=$'\x1f' read -r l p r; do
                [[ -n $l ]] && jobs+=("$l"$'\x1f'"$b"$'\x1f'"$p"$'\x1f'"$r"$'\x1f'"${p#"${SRC_PREFIX:+$SRC_PREFIX/}"}")
            done < <(printf '%s\n' ${dirs[@]+"${dirs[@]}"} | cfgpy shard-plan "$label" "$SRC_PREFIX" "$SRC_SHARD")
            log "$name: split $b${SRC_PREFIX:+/$SRC_PREFIX} into ${#dirs[@]} folder(s)${SRC_SHARD:+, this host takes shard $SRC_SHARD}"
        else
            jobs+=("$label"$'\x1f'"$b"$'\x1f'"$SRC_PREFIX"$'\x1f'"0"$'\x1f'"")
        fi
    done
    local j jl jb jp jr js
    for j in ${jobs[@]+"${jobs[@]}"}; do
        IFS=$'\x1f' read -r jl jb jp jr js <<<"$j"
        [[ $jr == 1 ]] && js=""
        if (( SRC_PARALLEL > 1 )); then
            while (( $(jobs -rp | wc -l) >= SRC_PARALLEL )); do wait -n || true; done
            run_label "$name" "$jb" "$jl" "$jp" "$jr" "$js" &
        else
            run_label "$name" "$jb" "$jl" "$jp" "$jr" "$js"
        fi
    done
    wait || true
}

run_label() {  # run_label <source> <bucket> <label> <prefix> <root-only 0|1> <split-relative-prefix>
    local name="$1" b="$2" label="$3" st
    set +e
    (
        trap kill_container EXIT; set -e
        SRC_PREFIX="$4"; SPLIT_ROOT="$5"; SPLIT_REL="$6"; ERR_FILE="$RUNDIR/$label.err"
        backup_label "$name" "$b" "$label"
    )
    st=$?
    set -e
    (( st == 0 || st == 3 )) || { err "$label: backup FAILED"; event type=backup "label=$label" status=1; }
    printf '%s\t%s\n' "$label" "$st" >>"$RUNDIR/results.tsv"
    return 0
}

cmd_backup() {
    local sel="${1:-all}" n
    local -a names=()
    if [[ $sel == all ]]; then mapfile -t names < <(cfgpy names "$CONFIG" sources)
    else IFS=',' read -r -a names <<<"$sel"; fi
    (( ${#names[@]} )) || die "no enabled sources in $CONFIG"
    lock global shared
    resolve_engines
    hc_start
    : >"$RUNDIR/results.tsv"
    for n in "${names[@]}"; do
        set +e
        ( set -e; backup_source "$n" )
        local st=$?
        set -e
        if (( st != 0 )) && ! awk -F"\t" -v n="$n" '$1 == n || index($1, n "_") == 1 {f=1} END {exit !f}' "$RUNDIR/results.tsv"; then
            err "$n: source could not be set up"
            printf '%s\t1\n' "$n" >>"$RUNDIR/results.tsv"
        fi
    done
    # the run status is the worst per-label status (subshells cannot set WORST)
    local lst
    while IFS=$'\t' read -r _ lst; do worst "$lst"; done <"$RUNDIR/results.tsv"
    if ! $DRY_RUN && ! $NO_PRUNE; then
        if lock global exclusive try; then
            set +e; ( set -e; prune_all ); local pst=$?; set -e
            (( pst == 0 )) || { warn "prune failed"; worst 3; }
        else warn "prune skipped: another bucketool run is active"; fi
    fi
    write_metrics
    local summary
    summary="$(awk -F'\t' '{s=($2==0?"ok":($2==3?"warning":"FAILED")); printf "%s%s=%s", (NR>1?", ":""), $1, s}' "$RUNDIR/results.tsv")"
    $JSON_OUT && python3 -c 'import json,sys
rows=[l.rstrip("\n").split("\t") for l in open(sys.argv[1]) if l.strip()]
print(json.dumps({"status":int(sys.argv[2]),"results":[{"label":a,"status":int(b)} for a,b in rows]}))' "$RUNDIR/results.tsv" "$WORST"
    $DRY_RUN || notify "$WORST" "backup: ${summary:-nothing to do}"
    return "$WORST"
}

# ===========================================================================
#  OFFSITE
# ===========================================================================
offsite_base() { printf '%s%s' "${OFFSITE_PREFIX:+$OFFSITE_PREFIX/}" "$1"; }   # key prefix inside OFFSITE_BUCKET

# Immutability policy of the off-site bucket: checked before every upload when required.
offsite_policy() {  # offsite_policy <label>  -> 0 ok, 1 not met
    [[ $OFFSITE_REQUIRE_OBJECT_LOCK == true || $OFFSITE_REQUIRE_VERSIONING == true ]] || return 0
    cfg_eval bucket-status "$CONFIG" "$OFFSITE_ENDPOINT" "$OFFSITE_BUCKET" BS_
    if [[ $OFFSITE_REQUIRE_OBJECT_LOCK == true && $BS_OBJECT_LOCK == unknown ]] \
       || [[ $OFFSITE_REQUIRE_VERSIONING == true && $BS_VERSIONING == unknown ]]; then
        err "$1: cannot read the off-site bucket's protection settings ($BS_ERROR) — refusing to rely on it"; return 1
    fi
    if [[ $OFFSITE_REQUIRE_OBJECT_LOCK == true ]]; then
        if [[ $BS_OBJECT_LOCK != Enabled || -z $BS_LOCK_MODE || -z $BS_LOCK_DAYS ]]; then
            err "$1: off-site bucket $OFFSITE_BUCKET has no Object Lock default retention (lock=$BS_OBJECT_LOCK mode=${BS_LOCK_MODE:-none}) — copies would be deletable"
            return 1
        fi
    fi
    if [[ $OFFSITE_REQUIRE_VERSIONING == true && $BS_VERSIONING != Enabled ]]; then
        err "$1: off-site bucket $OFFSITE_BUCKET has versioning ${BS_VERSIONING} — required by require_versioning"
        return 1
    fi
    return 0
}

offsite_push() {  # offsite_push <label> <backup-dir> <previous-backup-dir>   (2 = protection policy not met)
    local label="$1" b="$2" prev="$3" ts fmt base state last=""
    use_endpoint "$OFFSITE_ENDPOINT" OFF OEP_
    ts="$(basename "$b")"; fmt="$(cfgpy meta-get "$b" format)"; base="$(offsite_base "$label")"
    state="$CFG_BACKUP_DIR/$label/.offsite"
    [[ -f $state ]] && last="$(<"$state")"
    if ! s3_bucket_exists OFF "$OFFSITE_BUCKET"; then
        if [[ $OFFSITE_REQUIRE_OBJECT_LOCK == true ]]; then
            err "$label: off-site bucket $OFFSITE_BUCKET does not exist — create it with Object Lock enabled (require_object_lock: true)"
            return 2
        fi
        s3_mkbucket OFF "$OFFSITE_BUCKET" || return 1
        log "created off-site bucket $OFFSITE_BUCKET"
    fi
    offsite_policy "$label" || return 2
    if [[ $fmt == snapshot ]]; then
        local work="$RUNDIR/$label" cur
        cur="$(rpath OFF "$OFFSITE_BUCKET" "$base/current")"
        meta_flags "${X_METADATA:-$CFG_METADATA}"
        if [[ $(eng OFF) == aws ]]; then
            log "$label: off-site: syncing current/ (aws)"
            aws_s3 OFF sync "$b/data" "$(s3url "$OFFSITE_BUCKET" "$base/current")" --delete || return 1
        elif [[ -n $prev && $last == "$(basename "$prev")" && -f $work/changed.txt ]]; then
            log "$label: off-site: $(wc -l <"$work/changed.txt") changed, $(wc -l <"$work/deleted.txt") deleted"
            if [[ -s $work/changed.txt ]]; then
                rclone_run copy --files-from-raw "$work/changed.txt" --no-check-dest ${META[@]+"${META[@]}"} "$b/data" "$cur" || return 1
            fi
            if [[ -s $work/deleted.txt ]]; then
                rclone_run delete --files-from-raw "$work/deleted.txt" "$cur" || return 1
            fi
        else
            log "$label: off-site: full sync of current/ (first run, or off-site out of step)"
            rclone_run sync ${META[@]+"${META[@]}"} "$b/data" "$cur" || return 1
        fi
        s3_put_dir OFF "$b" "$OFFSITE_BUCKET" "$base/manifests/$ts" exclude-data || return 1
        printf '%s\n' "$ts" >"$state"
    else
        s3_put_dir OFF "$b" "$OFFSITE_BUCKET" "$base/$ts" || return 1
    fi
    cfgpy meta-set "$b/meta.json" "offsite=$(now_utc)"
    ok "$label: off-site copy done"
}

offsite_prune() {  # offsite_prune <label>   (archives and manifests older than offsite.retention_days)
    local label="$1" base d cutoff
    (( OFFSITE_RETENTION_DAYS > 0 )) || return 0
    use_endpoint "$OFFSITE_ENDPOINT" OFF OEP_
    base="$(offsite_base "$label")"
    cutoff="$(date -u -d "-${OFFSITE_RETENTION_DAYS} days" +%Y%m%dT%H%M%SZ)"
    local sub
    for sub in "" "manifests/"; do
        local -a dirs=()
        mapfile -t dirs < <(s3_subdirs OFF "$OFFSITE_BUCKET" "$base${sub:+/${sub%/}}" 2>/dev/null | grep -E '^[0-9]{8}T[0-9]{6}Z$' | sort)
        local n=${#dirs[@]} i
        for (( i = 0; i < n - 1; i++ )); do       # never the newest
            d="${dirs[$i]}"
            [[ $d < $cutoff ]] || continue
            if $DRY_RUN; then log "would delete off-site $OFFSITE_BUCKET/$base/$sub$d"; continue; fi
            if s3_purge OFF "$OFFSITE_BUCKET" "$base/$sub$d"; then log "$label: off-site: removed $sub$d"
            else warn "$label: off-site: cannot remove $sub$d"; fi
        done
    done
}

# ===========================================================================
#  PRUNE
# ===========================================================================
prune_all() {
    local lab ldir ts why freed total=0 removed=0 now="${BUCKETOOL_NOW:-$(date +%s)}"
    local -a labs=()
    mapfile -t labs < <(find "$CFG_BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d ! -name '.*' ! -name reports -printf '%f\n' | sort)
    for lab in ${labs[@]+"${labs[@]}"}; do
        ldir="$CFG_BACKUP_DIR/$lab"
        cfg_eval label-policy "$CONFIG" "$lab" P_
        if [[ $P_KNOWN != true ]]; then
            warn "$lab: no source in the config owns these backups — retention skipped (delete $ldir by hand when done)"
            continue
        fi
        while IFS=$'\t' read -r ts why; do
            [[ -n $ts ]] || continue
            if [[ $OFFSITE_ENABLED == true && -z $(cfgpy meta-get "$ldir/$ts" offsite) ]]; then
                warn "$lab: pruning $ts, which was never copied off-site"
            fi
            if $DRY_RUN; then log "would prune $lab/$ts ($why)"; continue; fi
            freed="$(cfgpy freeable "$ldir/$ts")"
            rm -rf "${ldir:?}/$ts"
            total=$(( total + freed )); removed=$(( removed + 1 ))
            log "pruned $lab/$ts ($why) — freed $(human "$freed")"
            event type=prune "label=$lab" "backup=$ts" "reason=$why" "freed_bytes=$freed"
        done < <(cfgpy retention "$ldir" "$P_RETENTION_DAYS" "$P_RETENTION_MIN_KEEP" "$P_KEEP_DAILY" \
                     "$P_KEEP_WEEKLY" "$P_KEEP_MONTHLY" "$P_KEEP_YEARLY" "$now")
        # interrupted runs nobody will resume
        local p
        for p in "$ldir"/*.part; do
            [[ -d $p && -n $(find "$p" -maxdepth 0 -mtime +"$CFG_PART_MAX_AGE_DAYS") ]] || continue
            if $DRY_RUN; then log "would remove stale $(basename "$p")"; else rm -rf "$p"; log "removed stale $lab/$(basename "$p")"; fi
        done
        if [[ $OFFSITE_ENABLED == true ]] && ! $NO_OFFSITE; then
            offsite_prune "$lab" || warn "$lab: off-site prune failed"
        fi
    done
    # leftovers of killed runs; safe because the exclusive lock is held
    for p in "$CFG_BACKUP_DIR"/.tmp/run.*; do
        [[ -d $p && $p != "$RUNDIR" ]] && rm -rf "$p"
    done
    (( removed > 0 )) && ok "pruned $removed backup(s), freed $(human "$total")"
    return 0
}

cmd_prune() {
    lock global exclusive
    prune_all
    write_metrics
}

# ===========================================================================
#  VERIFY
# ===========================================================================
resolve_labels() {  # NAME|all -> labels on disk
    if [[ $1 == all ]]; then
        find "$CFG_BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d ! -name '.*' ! -name reports -printf '%f\n' | sort
    else
        cfgpy resolve "$CFG_BACKUP_DIR" "$1"
    fi
}

cmd_verify() {
    local latest="" level=quick target="" path="" rc=0 lab b
    while (( $# )); do
        case "$1" in
            --latest) latest="$2"; shift 2 ;;
            --full)   level=full; shift ;;
            --quick)  level=quick; shift ;;
            --target|-t) target="$2"; shift 2 ;;
            -f)       path="$2"; shift 2 ;;
            -*)       die "verify: unknown option $1" ;;
            *)        path="$1"; shift ;;
        esac
    done
    lock global shared
    local -a dirs=()
    if [[ -n $path ]]; then
        [[ -f $path/meta.json ]] || die "$path is not an bucketool backup (no meta.json)"
        dirs=("$(cd "$path" && pwd)")
    else
        [[ -n $latest ]] || die "verify: give --latest NAME|all or a backup directory"
        local -a labs=()
        mapfile -t labs < <(resolve_labels "$latest")
        (( ${#labs[@]} )) || die "no backups found for '$latest'"
        for lab in "${labs[@]}"; do
            b="$(cfgpy pick "$CFG_BACKUP_DIR/$lab" any)"
            if [[ -n $b ]]; then dirs+=("$b"); else err "$lab: no completed backup"; rc=1; fi
        done
    fi
    for b in ${dirs[@]+"${dirs[@]}"}; do
        local lab; lab="$(basename "$(dirname "$b")")"
        lock "label-$lab" exclusive
        local rep; rep="$CFG_BACKUP_DIR/reports/verify_${lab}_$(basename "$b")_$(date -u +%Y%m%dT%H%M%SZ).txt"
        log "verifying $lab/$(basename "$b") ($level)"
        local vres=ok
        verify_backup "$b" "$level" "$rep" || vres=failed
        event type=verify "label=$lab" "backup=$(basename "$b")" "level=$level" "result=$vres"
        if [[ $vres == ok ]]; then ok "$lab/$(basename "$b"): $level verification passed"
        else err "$lab/$(basename "$b"): verification FAILED (report: $rep)"; rc=1; fi
        if [[ -n $target ]]; then
            local sel="$RUNDIR/sel.txt"
            cfg_eval select "$b/manifest.jsonl.gz" "" "$sel"
            verify_target "$b" "$target" "$sel" "$level" "$b/data" || rc=1
        fi
    done
    write_metrics
    return $rc
}

# ===========================================================================
#  RESTORE / DRILL
# ===========================================================================
target_root() { printf '%s/%s%s' "$DEP_URL" "$TGT_BUCKET" "${TGT_PREFIX:+/$TGT_PREFIX}"; }   # for messages

load_target() {  # load_target <name> -> TGT_*, DST remote, DEP_*
    cfg_eval target "$CONFIG" "$1" TGT_
    use_endpoint "$TGT_ENDPOINT" DST DEP_
}

# split backups hold keys relative to their folder: put them back under it
apply_split_prefix() {  # apply_split_prefix <backup-dir>   (after load_target)
    [[ ${R_PREFIX_SET:-0} == 1 ]] && return 0
    local sp; sp="$(cfgpy meta-get "$1" split_prefix)"
    [[ -n $sp ]] && TGT_PREFIX="$(joinp "$TGT_PREFIX" "$sp")"
    return 0
}

verify_target() {  # verify_target <backup-dir> <target> <sel-file> <quick|full> <local-copy-dir>
    local b="$1" sel="$3" level="$4" local_dir="$5" rep
    local keep_prefix="$TGT_PREFIX"
    load_target "$2"
    if [[ ${R_PREFIX_SET:-0} == 1 ]]; then TGT_PREFIX="$keep_prefix"; else apply_split_prefix "$b"; fi
    rep="$CFG_BACKUP_DIR/reports/target_${2}_$(date -u +%Y%m%dT%H%M%SZ).txt"
    s3_list DST "$TGT_BUCKET" "$TGT_PREFIX" "$RUNDIR/target.json" \
        || { err "cannot list target $2: $(rclone_err)"; return 1; }
    cfgpy verify-target "$sel" "$b/manifest.jsonl.gz" "$RUNDIR/target.json" "$rep" || return 1
    if [[ $level == full ]]; then
        [[ -d $local_dir || $(eng DST) == aws ]] || { err "full target check needs the backup's files on disk"; return 1; }
        log "comparing every restored object byte for byte"
        s3_check_full DST "$TGT_BUCKET" "$TGT_PREFIX" "$local_dir" "$sel" "$b" \
            || { err "target $2 differs from the backup: $(rclone_err)"; return 1; }
        ok "target $2: every restored object matches byte for byte"
    fi
}

is_source_bucket() {  # endpoint-id bucket -> name of a source that reads it (status 1 if none)
    local out rc=0
    out="$(cfgpy bucket-owner "$CONFIG" "$1" "$2")" || rc=$?
    case $rc in
        0) printf '%s' "$out"; return 0 ;;
        3) return 1 ;;
        *) die "cannot decide whether bucket '$2' is backed up by a source — refusing to write to it" ;;
    esac
}

pick_backup() {  # pick_backup <latest-name> <at> <file> -> R_BACKUP
    local latest="$1" at="$2" file="$3"
    if [[ -n $file ]]; then
        [[ -f $file/meta.json ]] || die "$file is not an bucketool backup (no meta.json)"
        R_BACKUP="$(cd "$file" && pwd)"; return
    fi
    [[ -n $latest ]] || die "give --latest NAME (optionally with --at DATE) or -f BACKUP_DIR"
    local -a labs=()
    mapfile -t labs < <(resolve_labels "$latest")
    (( ${#labs[@]} == 1 )) || die "'$latest' matches ${#labs[@]} label(s): ${labs[*]:-none} — name one label"
    if [[ -n $at ]]; then R_BACKUP="$(cfgpy pick "$CFG_BACKUP_DIR/${labs[0]}" at "$at")"
    else R_BACKUP="$(cfgpy pick "$CFG_BACKUP_DIR/${labs[0]}" good)"; fi
    [[ -n $R_BACKUP ]] || die "no good backup of ${labs[0]}${at:+ at or before $at}"
}

# restore_core: R_BACKUP + options -> objects in a target bucket or a directory.
# Sets R_SEL (selected keys) and R_SRCDIR (local copy of the selection).
restore_core() {
    local target="$1" todir="$2" prefix="$3" mode="$4" create="$5" vlevel="$6" force_src="$7"; shift 7
    local -a globs=("$@")
    local b="$R_BACKUP" fmt label
    fmt="$(cfgpy meta-get "$b" format)"; label="$(basename "$(dirname "$b")")"
    R_SEL="$RUNDIR/restore.sel"
    cfg_eval select "$b/manifest.jsonl.gz" "$prefix" "$R_SEL" ${globs[@]+"${globs[@]}"}
    (( S_COUNT + S_MARKERS > 0 )) || die "nothing in $label/$(basename "$b") matches the selection"
    log "restoring $label/$(basename "$b") ($fmt): $S_COUNT object(s), $(human "$S_BYTES")${prefix:+, prefix $prefix}"
    local vstate; vstate="$(cfgpy meta-get "$b" verify)"
    if [[ $vstate == failed || $vstate == pending ]] && ! $FORCE; then
        die "$label/$(basename "$b") is marked verify=$vstate — pick another backup, or pass --force"
    fi

    local dest=""
    if [[ -n $target ]]; then
        load_target "$target"
        dest="$(target_root)"
        local owner
        if owner="$(is_source_bucket "$DEP_ID" "$TGT_BUCKET")"; then
            [[ $force_src == true ]] \
                || die "target $target writes into bucket '$TGT_BUCKET' that source '$owner' backs up — pass --force-source if that is really intended"
            # back into a source bucket: put the objects back under the prefix they came from
            local mpre; mpre="$(cfgpy meta-get "$b" prefix)"
            if [[ -z $TGT_PREFIX && -n $mpre ]]; then TGT_PREFIX="$mpre"; dest="$(target_root)"; R_PREFIX_SET=1; fi
        fi
        apply_split_prefix "$b"; dest="$(target_root)"
        if [[ $mode == mirror && -n $(cfgpy meta-get "$b" split_prefix)$( [[ $label == *__root ]] && echo r) ]]; then
            die "--mode mirror is not available for split (per-folder) backups: it would delete the other folders"
        fi
        if $DRY_RUN; then
            ok "dry run: would $mode-restore $S_COUNT object(s) ($(human "$S_BYTES")) into $DEP_URL $dest"
            return 0
        fi
        if ! s3_bucket_exists DST "$TGT_BUCKET"; then
            if [[ $create == true || $TGT_CREATE == true ]]; then
                s3_mkbucket DST "$TGT_BUCKET" || die "cannot create bucket $TGT_BUCKET: $(rclone_err)"
                log "created bucket $TGT_BUCKET"
            else
                die "bucket $TGT_BUCKET does not exist on $DEP_URL (use --create or create: true)"
            fi
        fi
        if [[ $mode == mirror ]]; then
            (( ${#globs[@]} == 0 )) || die "--mode mirror cannot be combined with --include"
            confirm "mirror mode DELETES every object under $dest${prefix:+/$prefix} that is not in the backup. Continue?" \
                || die "aborted"
        fi
    else
        if $DRY_RUN; then ok "dry run: would restore $S_COUNT object(s) ($(human "$S_BYTES")) into $todir"; return 0; fi
        mkdir -p "$todir"; todir="$(cd "$todir" && pwd)"
        [[ -z $(find "$todir" -mindepth 1 -maxdepth 1 -print -quit) ]] || die "$todir is not empty"
    fi

    # the selection as plain files
    if [[ $fmt == snapshot ]]; then
        R_SRCDIR="$b/data"
    else
        if [[ -n $todir ]]; then R_SRCDIR="$todir"
        else
            R_SRCDIR="$RUNDIR/restore/data"; mkdir -p "$R_SRCDIR"
            disk_guard "$CFG_BACKUP_DIR" "$S_BYTES" "$S_COUNT" "extracting the archive" || exit 1
        fi
        local archive; archive="$(find_archive "$b")" || die "no archive in $b"
        log "extracting from $(basename "$archive")"
        if [[ $fmt == zip ]]; then cfg_eval zip-extract "$archive" "$R_SRCDIR" "$R_SEL"
        else
            local out; out="$(archive_stream "$archive" | cfgpy tar-extract "$R_SRCDIR" "$R_SEL")" || die "extracting $archive failed"
            eval "$out"
        fi
        (( X_COUNT == S_COUNT )) || die "archive gave $X_COUNT object(s), expected $S_COUNT"
    fi

    if [[ $fmt == snapshot ]]; then
        # the files must be intact before anything is written (mirror deletes on the target)
        cfgpy verify-tree "$b" "$R_SRCDIR" 0 "$CFG_HASH_WORKERS" "" "$R_SEL" "" >/dev/null \
            || die "$label/$(basename "$b"): files on disk do not match the manifest — run: bucketool verify $b"
    fi
    : >"$RUNDIR/restore.started"
    if [[ -n $todir ]]; then
        if [[ $fmt == snapshot ]]; then
            cfg_eval stage-sel "$R_SRCDIR" "$R_SEL" "$todir" copy   # real copies: the backup must stay untouched
        fi
        cfgpy verify-tree "$b" "$todir" "$([[ $vlevel == full ]] && echo 1 || echo 0)" "$CFG_HASH_WORKERS" "" "$R_SEL" "" \
            || die "restored files do not match the backup"
        ok "restored $S_COUNT object(s) into $todir"
        event type=restore "label=$label" "backup=$(basename "$b")" "to_dir=$todir" "objects=$S_COUNT" "bytes=$S_BYTES"
        return 0
    fi

    if $R_VERSIONS; then
        [[ -f $b/versions.jsonl.gz ]] || die "$label/$(basename "$b") holds no object versions (source without versions: true)"
        [[ "$(cfgpy versioning "$CONFIG" "$TGT_ENDPOINT" "$TGT_BUCKET")" == Enabled ]] \
            || die "--versions needs versioning enabled on the target bucket $TGT_BUCKET"
        log "replaying object history (older versions and delete markers, oldest first)"
        cfg_eval put-versions "$CONFIG" "$TGT_ENDPOINT" "$TGT_BUCKET" "$TGT_PREFIX" "$b" "$prefix" \
            "$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' ${globs[@]+"${globs[@]}"})"
        ok "replayed $PV_DONE version event(s)"
        (( PV_FAILED == 0 )) || warn "$PV_FAILED version event(s) could not be replayed"
    fi
    s3_upload DST "$R_SRCDIR" "$R_SEL" "$TGT_BUCKET" "$TGT_PREFIX" "$mode" "$prefix" \
        || die "restore failed: $(rclone_err)"
    local m
    while IFS= read -r m; do
        [[ -n $m ]] && { s3_marker DST "$TGT_BUCKET" "$TGT_PREFIX" "$m" || warn "cannot recreate folder marker $m"; }
    done <"$R_SEL.markers"
    if ! $R_NO_TAGS && [[ -f $b/tags.jsonl.gz || -f $b/acls.jsonl.gz ]]; then
        local same=0
        [[ -f $b/acls.jsonl.gz && "$(cfgpy meta-get "$b" endpoint_id)" == "$DEP_ID" ]] && same=1
        [[ -f $b/acls.jsonl.gz && $same == 0 ]] && warn "ACLs are not restored onto another server (their grantees belong to the source)"
        cfg_eval put-props "$CONFIG" "$TGT_ENDPOINT" "$TGT_BUCKET" "$TGT_PREFIX" "$b" "$R_SEL" "$CFG_META_WORKERS" "$same"
        log "restored tags/ACLs on $PP_DONE object(s)"
    fi
    ok "restored $S_COUNT object(s) into $DEP_URL $dest"
    event type=restore "label=$label" "backup=$(basename "$b")" "target=$target" "bucket=$TGT_BUCKET" \
        "prefix=$TGT_PREFIX" "mode=$mode" "objects=$S_COUNT" "bytes=$S_BYTES"
    [[ $vlevel == none ]] && return 0
    verify_target "$b" "$target" "$R_SEL" "$vlevel" "$R_SRCDIR" || die "restored objects do not match the backup"
    ok "target $target verified ($vlevel)"
}

cmd_restore() {
    local latest="" at="" file="" target="" todir="" prefix="" mode=merge create=false vlevel="" force=false
    local -a globs=()
    R_VERSIONS=false; R_NO_TAGS=false
    while (( $# )); do
        case "$1" in
            --latest)  latest="$2"; shift 2 ;;
            --at)      at="$2"; shift 2 ;;
            -f|--from) file="$2"; shift 2 ;;
            -t|--target) target="$2"; shift 2 ;;
            --to-dir)  todir="$2"; shift 2 ;;
            --prefix)  prefix="$2"; shift 2 ;;
            --include) globs+=("$2"); shift 2 ;;
            --mode)    mode="$2"; shift 2 ;;
            --create)  create=true; shift ;;
            --verify)  vlevel="$2"; shift 2 ;;
            --force-source) force=true; shift ;;
            --versions) R_VERSIONS=true; shift ;;
            --no-tags) R_NO_TAGS=true; shift ;;
            *) die "restore: unknown option $1" ;;
        esac
    done
    [[ -n $target || -n $todir ]] || die "restore: give -t TARGET or --to-dir DIR"
    [[ -n $target && -n $todir ]] && die "restore: -t and --to-dir are exclusive"
    [[ $mode =~ ^(merge|mirror|skip-existing)$ ]] || die "restore: --mode must be merge, mirror or skip-existing"
    [[ -n $at && -z $latest ]] && die "restore: --at needs --latest NAME"
    lock global shared
    resolve_engines
    if [[ -n $todir ]] && $R_VERSIONS; then die "--versions restores into a bucket, not --to-dir"; fi
    # a split source: restore every folder label of it, each back under its own folder
    if [[ -n $latest && -z $file ]]; then
        local -a labs=()
        mapfile -t labs < <(resolve_labels "$latest")
        if (( ${#labs[@]} > 1 )) && [[ $(printf '%s\n' "${labs[@]}" | grep -c -- '__') == "${#labs[@]}" ]]; then
            [[ -n $target ]] || die "restore of a split source into a directory: restore its labels one by one"
            local lab rc=0
            for lab in "${labs[@]}"; do
                if [[ -n $at ]]; then R_BACKUP="$(cfgpy pick "$CFG_BACKUP_DIR/$lab" at "$at")"
                else R_BACKUP="$(cfgpy pick "$CFG_BACKUP_DIR/$lab" good)"; fi
                [[ -n $R_BACKUP ]] || { warn "$lab: no good backup${at:+ at or before $at}"; rc=3; continue; }
                if [[ "$(cfgpy meta-get "$R_BACKUP" objects)" == 0 && "$(cfgpy meta-get "$R_BACKUP" markers)" == 0 ]]; then
                    log "$lab: empty folder, nothing to restore"; continue
                fi
                [[ -n $vlevel ]] || vlevel=quick
                restore_core "$target" "" "$prefix" "$mode" "$create" "$vlevel" "$force" ${globs[@]+"${globs[@]}"}
            done
            return $rc
        fi
    fi
    pick_backup "$latest" "$at" "$file"
    if [[ -z $vlevel ]]; then
        vlevel=quick
        if [[ -n $target ]]; then cfg_eval target "$CONFIG" "$target" TGT_; [[ -n $TGT_VERIFY ]] && vlevel="$TGT_VERIFY"; fi
    fi
    [[ $vlevel =~ ^(none|quick|full)$ ]] || die "restore: --verify must be none, quick or full"
    local t0=$SECONDS
    restore_core "$target" "$todir" "$prefix" "$mode" "$create" "$vlevel" "$force" ${globs[@]+"${globs[@]}"}
    $DRY_RUN || log "restore took $(( SECONDS - t0 ))s"
}

cmd_drill() {
    local name="" target="" rc=0
    while (( $# )); do
        case "$1" in
            -t|--target) target="$2"; shift 2 ;;
            -*) die "drill: unknown option $1" ;;
            *) name="$1"; shift ;;
        esac
    done
    [[ -n $target ]] || target="$DRILL_TARGET"
    if [[ -z $target && -z $name ]]; then
        log "drill: no drill.target configured — nothing to do"; return 0
    fi
    [[ -n $target ]] || die "drill: give -t SCRATCH_TARGET (or drill.target in the config)"
    local -a names=()
    if [[ -n $name ]]; then names=("$name")
    else names=(${DRILL_SOURCES[@]+"${DRILL_SOURCES[@]}"}); fi
    (( ${#names[@]} )) || die "drill: name a source (or set drill.sources)"
    lock global shared
    resolve_engines
    load_target "$target"
    [[ $TGT_SCRATCH == true ]] || die "drill target '$target' must be marked scratch: true — a drill deletes what it restores"
    if $DRY_RUN; then ok "dry run: would restore ${names[*]} into $target, verify fully, and clean up"; return 0; fi
    local n
    for n in "${names[@]}"; do
        local -a labs=()
        mapfile -t labs < <(resolve_labels "$n")
        (( ${#labs[@]} )) || { err "drill: no backups for $n"; rc=1; continue; }
        local lab
        for lab in "${labs[@]}"; do
            load_target "$target"
            if ! s3_is_empty DST "$TGT_BUCKET" "$TGT_PREFIX"; then
                err "drill: scratch target $target ($(target_root)) is not empty — refusing"; rc=1; continue
            fi
            R_BACKUP="$(cfgpy pick "$CFG_BACKUP_DIR/$lab" good)"
            [[ -n $R_BACKUP ]] || { err "drill: no good backup of $lab"; rc=1; continue; }
            local created t0=$SECONDS now drc=0 rep
            created="$(cfgpy meta-get "$R_BACKUP" finished_epoch)"
            rep="$CFG_BACKUP_DIR/reports/drill_${lab}_$(date -u +%Y%m%dT%H%M%SZ).txt"
            log "drill: $lab/$(basename "$R_BACKUP") -> $target"
            rm -f "$RUNDIR/restore.started"
            set +e
            ( set -e; trap kill_container EXIT; restore_core "$target" "" "" merge false full false )
            drc=$?
            set -e
            local rto=$(( SECONDS - t0 )); now=$(date +%s)
            # clean the scratch bucket: only the keys this drill wrote, only if it wrote any
            if [[ -f $RUNDIR/restore.started ]]; then
                cfg_eval select "$R_BACKUP/manifest.jsonl.gz" "" "$RUNDIR/drill.sel"
                load_target "$target"
                s3_delete_sel DST "$TGT_BUCKET" "$TGT_PREFIX" "$RUNDIR/drill.sel" "$RUNDIR/drill.sel.markers" \
                    || warn "drill: cleanup of $target failed: $(rclone_err)"
            fi
            {
                echo "bucketool drill report"
                echo "label:   $lab"
                echo "backup:  $(basename "$R_BACKUP")"
                echo "target:  $target ($DEP_URL $(target_root))"
                echo "objects: $(cfgpy meta-get "$R_BACKUP" objects)  bytes: $(cfgpy meta-get "$R_BACKUP" bytes)"
                echo "RPO:     $(( (now - ${created:-$now}) / 60 )) min (age of the backup)"
                echo "RTO:     ${rto}s (restore + full verification)"
                echo "result:  $([[ $drc == 0 ]] && echo PASS || echo FAIL)"
            } | tee "$rep"
            event type=drill "label=$lab" "backup=$(basename "$R_BACKUP")" "target=$target" "rto_s=$rto" \
                "result=$([[ $drc == 0 ]] && echo PASS || echo FAIL)"
            if (( drc == 0 )); then ok "drill $lab passed (RTO ${rto}s)"; else err "drill $lab FAILED"; rc=1; fi
        done
    done
    notify "$rc" "drill: $([[ $rc == 0 ]] && echo passed || echo FAILED) (${names[*]})"
    return $rc
}

# ===========================================================================
#  TEST / DISCOVER / LIST
# ===========================================================================
cmd_test() {
    local deep=false rc=0 n
    [[ ${1:-} == --deep ]] && deep=true
    # a preflight must answer in seconds, not retry for an hour
    RC_RETRIES=1; RC_LL_RETRIES=2
    resolve_engines
    [[ -n $RCLONE_MODE ]] && ok "rclone v$RCLONE_VER ($RCLONE_MODE${RCLONE_BIN:+: $RCLONE_BIN})"
    [[ -n $AWS_MODE ]] && ok "aws-cli v$AWS_VER ($AWS_MODE${AWS_BIN:+: $AWS_BIN})"
    local fstype; fstype="$(stat -f -c %T "$CFG_BACKUP_DIR")"
    case "$fstype" in nfs*|cifs|smb*|fuse*) warn "backup_dir is on $fstype: locks and hardlinks may be unreliable" ;; esac
    local probe="$CFG_BACKUP_DIR/.tmp/probe.$$"
    if echo x >"$probe" && ln "$probe" "$probe.l" 2>/dev/null; then ok "backup_dir $CFG_BACKUP_DIR: writable, hardlinks work ($fstype)"
    else err "backup_dir $CFG_BACKUP_DIR: cannot write or hardlink"; rc=1; fi
    rm -f "$probe" "$probe.l"
    log "    free: $(human "$(df -B1 --output=avail "$CFG_BACKUP_DIR" | tail -1)"), inodes free: $(df --output=iavail "$CFG_BACKUP_DIR" | tail -1 | tr -d ' ')"
    for n in flock sha256sum tar; do have "$n" || { err "$n is missing"; rc=1; }; done
    if [[ $CFG_METADATA == true ]]; then
        if python3 -c 'import os,sys; p=sys.argv[1]; open(p,"w").close(); os.setxattr(p,"user.bucketool","1"); os.unlink(p)' \
               "$CFG_BACKUP_DIR/.tmp/xattr.$$" 2>/dev/null; then
            ok "backup_dir keeps user xattrs: object metadata is backed up"
        else
            rm -f "$CFG_BACKUP_DIR/.tmp/xattr.$$"
            warn "backup_dir does not take user xattrs: object metadata (Content-Type, user metadata) will not be kept"
        fi
    fi
    [[ -n $CFG_AUDIT_LOG ]] && ok "audit log: $CFG_AUDIT_LOG"

    while read -r n; do
        [[ -n $n ]] || continue
        cfg_eval source "$CONFIG" "$n" SRC_
        use_endpoint "$SRC_ENDPOINT" SRC SEP_
        [[ $SRC_FORMAT == tar.zst ]] && ! have zstd && { err "$n: format tar.zst but zstd is not installed"; rc=1; }
        if [[ $SRC_ENCRYPT == age ]]; then
            if ! have age; then err "$n: encrypt: age but age is not installed"; rc=1
            elif [[ -n $CFG_AGE_IDENTITY_FILE ]]; then
                local -a ra=() r
                for r in ${SRC_AGE_RECIPIENTS[@]+"${SRC_AGE_RECIPIENTS[@]}"}; do ra+=(-r "$r"); done
                [[ -n $SRC_AGE_RECIPIENTS_FILE ]] && ra+=(-R "$SRC_AGE_RECIPIENTS_FILE")
                if [[ "$(echo bucketool | age "${ra[@]}" | age -d -i "$CFG_AGE_IDENTITY_FILE" 2>/dev/null)" == bucketool ]]; then
                    ok "$n: age recipients and identity file match"
                else err "$n: age_identity_file cannot decrypt for the configured recipients"; rc=1; fi
            else warn "$n: no age_identity_file — restores and full verifies of encrypted archives will need one"; fi
        fi
        if [[ $SRC_ALL_BUCKETS == true ]]; then
            if s3_buckets SRC "$RUNDIR/t-buckets.json"; then ok "$n: $SEP_URL reachable ($(eng SRC)), $(cfgpy count "$RUNDIR/t-buckets.json") bucket(s) visible"
            else err "$n: cannot list buckets on $SEP_URL: $(rclone_err)"; rc=1; fi
            continue
        fi
        if ! s3_peek SRC "$SRC_BUCKET" "$SRC_PREFIX"; then
            err "$n: cannot list $(src_path "$SRC_BUCKET"): $(rclone_err)"; rc=1; continue
        fi
        ok "$n: $(src_path "$SRC_BUCKET") readable ($(eng SRC))"
        if [[ $SRC_METADATA == true && ( $(eng SRC) == aws || $SRC_FORMAT == zip ) ]]; then
            warn "    object metadata is not kept with $([[ $(eng SRC) == aws ]] && echo 'engine aws' || echo 'format zip') — use engine rclone with snapshot or tar formats"
        fi
        if $deep; then
            filter_flags
            s3_list SRC "$SRC_BUCKET" "$SRC_PREFIX" "$RUNDIR/t.json" filtered || { err "$n: full listing failed: $(rclone_err)"; rc=1; continue; }
            cfg_eval estimate "$RUNDIR/t.json" ""
            log "    $E_FILES objects, $(human "$E_BYTES"), $E_MARKERS folder marker(s)"
            (( E_SKIPPED > 0 )) && warn "    $E_SKIPPED object(s) cannot be backed up (unrepresentable names or archive storage class)"
            local first; first="$(cfgpy first-key "$RUNDIR/t.json")"
            if [[ -n $first ]]; then
                if s3_read_one SRC "$SRC_BUCKET" "$SRC_PREFIX" "$first"; then ok "    read access OK ($first)"
                else err "    cannot read $first: $(rclone_err)"; rc=1; fi
            fi
        fi
    done < <(cfgpy names "$CONFIG" sources)

    while read -r n; do
        [[ -n $n ]] || continue
        load_target "$n"
        local exists=false owner=""
        if s3_bucket_exists DST "$TGT_BUCKET"; then
            exists=true; ok "target $n: $(target_root) exists ($(eng DST))${TGT_SCRATCH/false/}"
        elif [[ $TGT_CREATE == true ]]; then log "target $n: bucket $TGT_BUCKET missing (created on first restore)"
        else err "target $n: bucket $TGT_BUCKET not reachable on $DEP_URL: $(rclone_err)"; rc=1; continue; fi
        owner="$(is_source_bucket "$DEP_ID" "$TGT_BUCKET")" || owner=""
        if $deep && [[ -n $owner ]]; then
            warn "    target $n is bucket '$TGT_BUCKET' that source '$owner' backs up — write probe skipped"
        elif $deep && $exists; then
            if s3_write_probe DST "$TGT_BUCKET" "$TGT_PREFIX"; then ok "    write + delete probe OK"
            else err "    write probe failed: $(rclone_err)"; rc=1; fi
        fi
    done < <(cfgpy names "$CONFIG" targets)

    if [[ $OFFSITE_ENABLED == true ]]; then
        use_endpoint "$OFFSITE_ENDPOINT" OFF OEP_
        local off_ok=false
        if s3_bucket_exists OFF "$OFFSITE_BUCKET"; then
            ok "offsite: $OEP_URL bucket $OFFSITE_BUCKET reachable ($(eng OFF))"; off_ok=true
        elif s3_buckets OFF "$RUNDIR/t-off.json"; then
            warn "offsite: bucket $OFFSITE_BUCKET does not exist yet — the first copy creates it (needs CreateBucket permission)"
        else err "offsite: $OEP_URL not reachable: $(rclone_err)"; rc=1; fi
        if $off_ok; then
            cfg_eval bucket-status "$CONFIG" "$OFFSITE_ENDPOINT" "$OFFSITE_BUCKET" BS_
            [[ -n $BS_ERROR ]] && warn "    cannot read bucket settings: $BS_ERROR"
            if [[ $BS_VERSIONING == Enabled ]]; then ok "    versioning enabled (point-in-time history for snapshots)"
            else warn "    versioning is $BS_VERSIONING: off-site snapshots keep only the newest state"; fi
            if [[ $BS_OBJECT_LOCK == Enabled && -n $BS_LOCK_MODE ]]; then
                ok "    Object Lock: $BS_LOCK_MODE, ${BS_LOCK_DAYS} days default retention — copies cannot be deleted early"
            else
                warn "    no Object Lock default retention: anyone with these keys can delete the off-site copies"
            fi
            if ! offsite_policy offsite; then rc=1; fi
        fi
    fi
    # Alerts: what is switched on, and would it have fired for this run? `test`
    # itself never sends, so the checks below are config-level only.
    local runtype=manual; scheduled_run && runtype=scheduled
    log "alerts on: ${NOTIFY_STATUS[*]}"
    if $DRY_RUN; then
        log "alerts: dry run, nothing would be sent"
    elif [[ ${NOTIFY_ONLY_SCHEDULED:-true} == true ]]; then
        if [[ $runtype == scheduled ]]; then
            ok "alerts: this run counts as scheduled, so it would send"
        else
            ok "alerts: only_scheduled is on and this run is manual, so nothing is sent (BUCKETOOL_SCHEDULED=1 forces it)"
        fi
    else
        log "alerts: only_scheduled is off, so manual runs send too"
    fi
    if [[ -n $NOTIFY_WEBHOOK ]]; then
        have curl && ok "webhook: $NOTIFY_WEBHOOK" || { err "webhook is set but curl is not installed"; rc=1; }
    fi
    [[ -n $NOTIFY_HEALTHCHECK_URL ]] && log "healthcheck beacon: $NOTIFY_HEALTHCHECK_URL (sent on manual runs too)"
    if [[ ${NOTIFY_EMAIL_ENABLED:-false} == true ]]; then
        ok "email: ${NOTIFY_EMAIL_TO[*]}${NOTIFY_EMAIL_CC:+ (cc: ${NOTIFY_EMAIL_CC[*]})}${NOTIFY_EMAIL_BCC:+ (bcc: ${NOTIFY_EMAIL_BCC[*]})} via $NOTIFY_EMAIL_SMTPLIB"
        log "    from: ${NOTIFY_EMAIL_FROM:-$NOTIFY_EMAIL_TO}${NOTIFY_EMAIL_FROM_NAME:+ <$NOTIFY_EMAIL_FROM_NAME>}  tls: $NOTIFY_EMAIL_SMTP_TLS  starttls: $NOTIFY_EMAIL_STARTTLS"
        if [[ -n ${NOTIFY_EMAIL_PASSWORD_ENV:-} && -z ${!NOTIFY_EMAIL_PASSWORD_ENV:-} ]]; then
            warn "email: \$$NOTIFY_EMAIL_PASSWORD_ENV is empty — the SMTP login will fail (is env_file readable by this user?)"
        fi
        if $deep; then
            local mgate="${NOTIFY_EMAIL_ONLY_SCHEDULED:-${NOTIFY_ONLY_SCHEDULED:-true}}"
            if ! $DRY_RUN && { [[ $mgate != true ]] || [[ $runtype == scheduled ]]; }; then
                log "    --deep: sending a test mail now"
                mail_alert "[bucketool test] configuration check" \
                    "$(printf 'This is bucketool %s reporting that notify.email works.\n\nhost:   %s\nconfig: %s\n' "$BUCKETOOL_VERSION" "$(hostname)" "$CONFIG")"
            else
                log "    --deep: test mail skipped ($([[ $DRY_RUN == true ]] && echo 'a dry run' || echo 'a manual run with only_scheduled on'))"
            fi
        fi
    else
        log "email: off"
    fi
    if (( rc == 0 )); then ok "all checks passed"; else err "some checks FAILED"; fi
    return $rc
}

cmd_discover() {
    RC_RETRIES=1; RC_LL_RETRIES=2
    local drc=0
    local url="" only="" sizes=false
    while (( $# )); do
        case "$1" in
            --url) url="$2"; shift 2 ;;
            --endpoint) only="$2"; shift 2 ;;
            --sizes) sizes=true; shift ;;
            *) die "discover: unknown option $1" ;;
        esac
    done
    local -a eps=()
    if [[ -n $url ]]; then eps=("--url")
    elif [[ -n $only ]]; then eps=("$only")
    else mapfile -t eps < <(cfgpy names "$CONFIG" endpoints); fi
    local e v
    for e in "${eps[@]}"; do
        for v in $(compgen -e); do [[ $v == RCLONE_CONFIG_SRC_* ]] && unset "$v"; done
        if [[ $e == --url ]]; then cfg_eval url-endpoint "$CONFIG" "$url" SRC SEP_
        else cfg_eval endpoint "$CONFIG" "$e" SRC SEP_; fi
        printf '\n%s%s%s  (%s, %s)\n' "$C_B" "$SEP_URL" "$C_0" "${e/--url/url}" "$(eng SRC)"
        s3_buckets SRC "$RUNDIR/d.json" || { err "cannot list buckets: $(rclone_err)"; drc=1; continue; }
        printf '  %-40s %12s  %s\n' BUCKET "$($sizes && echo SIZE)" 'BACKED UP BY'
        local b who size
        while IFS=$'\t' read -r b who; do
            size=""
            if $sizes && s3_list SRC "$b" "" "$RUNDIR/d-size.json" 2>/dev/null; then
                size="$(human "$(cfgpy listing-bytes "$RUNDIR/d-size.json")")"
            fi
            printf '  %-40s %12s  %s\n' "$b" "$size" "${who:-${C_Y}-- NOT BACKED UP${C_0}}"
        done < <(cfgpy discover "$CONFIG" "$SEP_ID" "$RUNDIR/d.json")
    done
    return $drc
}

cmd_status() {
    local fmt=text
    [[ ${1:-} == --json ]] && fmt=json
    $JSON_OUT && fmt=json
    cfgpy status "$CFG_BACKUP_DIR" "$(hostname)" "$BUCKETOOL_VERSION" "$fmt"
}

# Each host publishes its status to one central bucket: hosts/<hostname>.json.
catalog_push() {
    [[ ${CATALOG_ENABLED:-false} == true ]] && ! $DRY_RUN || return 0
    local cfile="$RUNDIR/catalog.json" key
    key="${CATALOG_PREFIX:+$CATALOG_PREFIX/}hosts/$(hostname).json"
    cfgpy status "$CFG_BACKUP_DIR" "$(hostname)" "$BUCKETOOL_VERSION" json >"$cfile" || return 0
    local crc=0
    set +e
    (
        set -e
        use_endpoint "$CATALOG_ENDPOINT" CAT CEP_
        if [[ $(eng CAT) == aws ]]; then aws_s3 CAT cp "$cfile" "s3://$CATALOG_BUCKET/$key" >/dev/null
        else rclone_run copyto "$cfile" "CAT:$CATALOG_BUCKET/$key"; fi
    )
    crc=$?
    set -e
    if (( crc != 0 )); then warn "catalog: cannot publish status to $CATALOG_BUCKET/$key: $(rclone_err)"; return 0; fi
    log "catalog: status published to $CATALOG_BUCKET/$key"
}

cmd_list() {
    local n
    printf '%sSources%s\n' "$C_B" "$C_0"
    while read -r n; do [[ -n $n ]] && printf '  %s\n' "$n"; done < <(cfgpy names "$CONFIG" sources)
    printf '%sTargets%s\n' "$C_B" "$C_0"
    while read -r n; do [[ -n $n ]] && printf '  %s\n' "$n"; done < <(cfgpy names "$CONFIG" targets)
    printf '%sBackups in %s%s' "$C_B" "$CFG_BACKUP_DIR" "$C_0"
    cfgpy list "$CFG_BACKUP_DIR" "${1:-}"
}

# ===========================================================================
#  MCP (read tools always; backup and verify only with mcp.writes: true)
# ===========================================================================
cmd_mcp() {
    local listen="" port="" server key
    local allow_root=false
    while (( $# )); do
        case "$1" in
            --listen) listen="${2:?--listen needs an address}"; shift 2 ;;
            --port)   port="${2:?--port needs a number}"; shift 2 ;;
            --allow-root) allow_root=true; shift ;;
            *) die "mcp: unknown option $1 (--listen ADDRESS, --port NUMBER, --allow-root)" ;;
        esac
    done
    cfg_eval section "$CONFIG" mcp MCP_
    [[ ${MCP_ENABLED:-false} == true ]] || die "mcp is off: set mcp.enabled: true in $CONFIG (the key goes in env_file)"
    server="$(dirname "$SCRIPT_PATH")/mcp_server.py"
    [[ -f $server ]] || die "$server is missing: run 'sudo bucketool self-update' or 'sudo ./install.sh'"
    key="$(cfgpy mcp-key "$CONFIG")" || exit 1
    local -a extra=()
    if [[ ${MCP_WRITES:-false} == true ]]; then extra+=(--writes); fi
    if $allow_root; then extra+=(--allow-root); fi
    rm -rf "$RUNDIR"                       # exec below: no EXIT trap would clean the run directory
    # the key travels in the environment of the server only, never on its command line
    export BUCKETOOL_MCP_KEY="$key"
    exec python3 "$server" --name bucketool --version "$BUCKETOOL_VERSION" --script "$SCRIPT_PATH" \
        --config "$CONFIG" --key-env BUCKETOOL_MCP_KEY --listen "${listen:-$MCP_LISTEN}" \
        --port "${port:-$MCP_PORT}" ${extra[@]+"${extra[@]}"}
}

# ===========================================================================
#  SELF-UPDATE / PARSE-URL
# ===========================================================================
cmd_self_update() {
    local check_only=false force=false unverified=false
    while (( $# )); do
        case "$1" in
            --check) check_only=true; shift ;;
            --force) force=true; shift ;;
            --main)  BUCKETOOL_UPDATE_CHANNEL=main; shift ;;
            --release) BUCKETOOL_UPDATE_CHANNEL=release; shift ;;
            --unverified) unverified=true; shift ;;
            *) die "self-update: unknown option $1 (--check, --force, --main --unverified, --release)" ;;
        esac
    done
    if [[ $BUCKETOOL_UPDATE_CHANNEL == main && -z $BUCKETOOL_UPDATE_URL ]] && ! $unverified; then
        die "self-update --main installs the development branch without a checksum — add --unverified to accept that"
    fi
    have curl || die "self-update needs curl (or update with: git pull && sudo ./install.sh)"
    local tmp="$BOOT_DIR/bucketool.new" url="$BUCKETOOL_UPDATE_URL" ref=""
    if [[ -z $url ]]; then
        if [[ $BUCKETOOL_UPDATE_CHANNEL == release ]]; then
            ref="$(curl -fsSL --max-time 20 "https://api.github.com/repos/${BUCKETOOL_REPO}/releases/latest" 2>/dev/null \
                   | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
            [[ -n $ref ]] || die "no published release found for ${BUCKETOOL_REPO} (use --main to follow the development branch)"
        else
            ref=main
        fi
        url="https://raw.githubusercontent.com/${BUCKETOOL_REPO}/${ref}/bucketool.sh"
    fi
    # mcp_server.py is a second file of every release, next to the script
    local mcp_dir mcp_path mcp_url mcp_tmp="$BOOT_DIR/mcp_server.new"
    mcp_dir="$(dirname "$SCRIPT_PATH")"; mcp_path="$mcp_dir/mcp_server.py"
    if [[ -n $BUCKETOOL_UPDATE_URL ]]; then mcp_url="${BUCKETOOL_UPDATE_URL%/*}/mcp_server.py"
    elif [[ $ref == main ]]; then mcp_url="https://raw.githubusercontent.com/${BUCKETOOL_REPO}/main/mcp_server.py"
    else mcp_url="https://github.com/${BUCKETOOL_REPO}/releases/download/${ref}/mcp_server.py"; fi
    local sums="$BOOT_DIR/SHA256SUMS" checked=false
    if [[ -z $BUCKETOOL_UPDATE_URL && $ref != main ]]; then
        # releases publish SHA256SUMS next to the script and mcp_server.py
        curl -fsSL --max-time 30 "https://github.com/${BUCKETOOL_REPO}/releases/download/${ref}/SHA256SUMS" -o "$sums" \
            || die "release $ref has no SHA256SUMS — refusing an unverifiable update"
        checked=true
    fi
    log "fetching ${ref:+$ref — }$url"
    curl -fsSL --max-time 60 "$url" -o "$tmp" || die "cannot download $url"
    if $checked; then
        local want
        want="$(awk '$2 == "bucketool.sh" || $2 == "*bucketool.sh" {print $1}' "$sums")"
        [[ -n $want && "$(sha256sum "$tmp" | awk '{print $1}')" == "$want" ]] || die "checksum mismatch for $url — refusing"
        ok "checksum verified against the release's SHA256SUMS"
    fi
    [[ "$(head -1 "$tmp")" == '#!/usr/bin/env bash' ]] || die "downloaded file is not a shell script"
    local newv
    newv="$(sed -n 's/^readonly BUCKETOOL_VERSION="\([^"]*\)".*/\1/p' "$tmp" | head -1)"
    [[ -n $newv ]] || die "downloaded file carries no BUCKETOOL_VERSION — refusing"
    bash -n "$tmp" || die "downloaded file has a syntax error — refusing"
    local same=false companion_missing=false
    [[ $newv == "$BUCKETOOL_VERSION" ]] && same=true
    [[ -f $mcp_path ]] || companion_missing=true
    if ! $force; then
        # the script is current but its mcp_server.py is missing (an install from before MCP): fetch only that
        if $same && ! $companion_missing; then ok "already up to date (v$BUCKETOOL_VERSION)"; return 0; fi
        if ! $same; then
            # a remote that is behind this one is not an update (an older branch, or a rolled-back release)
            if [[ "$(printf '%s\n%s\n' "$newv" "$BUCKETOOL_VERSION" | sort -V | tail -1)" == "$BUCKETOOL_VERSION" ]]; then
                ok "installed v$BUCKETOOL_VERSION is newer than v$newv — nothing to do (--force to install it anyway)"; return 0
            fi
        fi
    fi
    if $check_only; then
        if $same; then warn "mcp_server.py is missing beside $SCRIPT_PATH: run: sudo $SCRIPT_NAME self-update"; return 10; fi
        log "installed v$BUCKETOOL_VERSION — available v$newv"
        warn "update available: v$BUCKETOOL_VERSION -> v$newv (run: $SCRIPT_NAME self-update)"; return 10
    fi
    log "installed v$BUCKETOOL_VERSION — available v$newv"
    $DRY_RUN && { ok "dry run: would replace $SCRIPT_PATH with v$newv"; return 0; }
    # fetch and check mcp_server.py before anything is swapped
    curl -fsSL --max-time 60 "$mcp_url" -o "$mcp_tmp" || die "cannot download $mcp_url (the release has no mcp_server.py) — refusing a partial update"
    if $checked; then
        local want_mcp
        want_mcp="$(awk '$2 == "mcp_server.py" || $2 == "*mcp_server.py" {print $1}' "$sums")"
        [[ -n $want_mcp && "$(sha256sum "$mcp_tmp" | awk '{print $1}')" == "$want_mcp" ]] || die "checksum mismatch for mcp_server.py — refusing"
    fi
    python3 -I -c 'import ast,sys; ast.parse(open(sys.argv[1], encoding="utf-8").read())' "$mcp_tmp" 2>/dev/null \
        || die "downloaded mcp_server.py does not parse — refusing"
    [[ -w $mcp_dir ]] || die "$mcp_dir is not writable — re-run with sudo"
    if $same && ! $force; then
        install -m 0644 "$mcp_tmp" "$mcp_path" || die "could not install $mcp_path"
        ok "installed mcp_server.py v$BUCKETOOL_VERSION beside $SCRIPT_PATH (the script was already current)"
        return 0
    fi
    [[ -w $SCRIPT_PATH ]] || die "$SCRIPT_PATH is not writable — re-run with sudo"
    local bak="${SCRIPT_PATH}.v${BUCKETOOL_VERSION}.bak"
    cp -p "$SCRIPT_PATH" "$bak" || die "cannot keep a backup at $bak"
    cp "$tmp" "${SCRIPT_PATH}.new" && chmod 0755 "${SCRIPT_PATH}.new" && mv -f "${SCRIPT_PATH}.new" "$SCRIPT_PATH" \
        || die "could not install the new version (old one untouched at $SCRIPT_PATH)"
    install -m 0644 "$mcp_tmp" "$mcp_path" || die "could not install $mcp_path (run: sudo $SCRIPT_NAME self-update)"
    ok "updated $SCRIPT_PATH: v$BUCKETOOL_VERSION -> v$newv  (previous kept at $(basename "$bak")); mcp_server.py refreshed"
}

cmd_parse_url() {
    [[ -n ${1:-} ]] || die "parse-url: give an s3:// / https:// URL"
    cfgpy url "$1"
}

usage() {
cat <<EOF
${SCRIPT_NAME} v${BUCKETOOL_VERSION} — S3 / MinIO bucket backup, restore and verify

USAGE
  ${SCRIPT_NAME} <command> [options]

COMMANDS
  backup [all|NAME[,NAME]]       Back up sources: list -> diff -> download changes -> verify
                                 -> off-site copy -> prune -> notify
  verify --latest NAME|all       Check the newest backup (quick: presence, sizes, checksums)
         [--full] [-t TARGET]    --full re-hashes every object; -t also checks a restored bucket
  verify DIR                     Check one backup directory
  restore --latest NAME | -f DIR Restore into a target bucket or a local directory
          -t TARGET | --to-dir DIR
          [--at DATE] [--prefix P] [--include GLOB]... [--mode merge|mirror|skip-existing]
          [--create] [--verify none|quick|full] [--force-source]
          [--versions] [--no-tags]   replay object history / skip restoring tags
  drill [NAME] [-t SCRATCH]      Restore the newest backup into a scratch target, verify it fully,
                                 clean up, report RPO/RTO
  status [--json]                Newest good backup, age, verify, off-site and drill result per label
  list [LABEL]                   Sources, targets, backups and what hardlinks save on disk
  prune                          Apply retention now (local and off-site)
  test [--deep]                  Check rclone, disk, endpoints, buckets, targets, keys
  discover [--endpoint E | --url URL] [--sizes]
                                 Buckets on a server and which the config does not cover
  parse-url URL                  Show how an s3:// endpoint URL is read (secret masked)
  mcp [--listen A] [--port N]    Serve read tools (and, with mcp.writes, backup/verify) over HTTP
                                 with an API key; see README "MCP"
  self-update [--check]          Install the newest release of bucketool

GLOBAL OPTIONS
  -c, --config FILE   config file (default: ./bucketool.yml, then /etc/bucketool/bucketool.yml)
  -n, --dry-run       show what would happen, change nothing
  -y, --yes           no prompts (needed for cron/systemd and --mode mirror)
  -q, --quiet         only warnings and errors
  -v, --verbose       show rclone's own output
  --json              machine-readable summary (backup)
  --no-offsite        skip the off-site copy
  --no-prune          skip retention after a backup
  --allow-shrink      accept a backup where most objects vanished (see max_delete_percent)
  --force             restore from a backup that failed verification
  -V, --version       print the version

EXIT STATUS
  0 ok   1 failure   2 usage error   3 finished with warnings   10 update available

Config: ${SCRIPT_NAME%.sh}.example.yml.  Docs: README.md, SOP.md, TROUBLESHOOTING.md.
EOF
}

main() {
    ORIG_ARGS=("$@")
    local -a rest=()
    local cmd=""
    while (( $# )); do
        case "$1" in
            -c|--config)  CONFIG="$2"; shift 2 ;;
            -n|--dry-run) DRY_RUN=true; shift ;;
            -y|--yes)     ASSUME_YES=true; shift ;;
            -q|--quiet)   QUIET=true; shift ;;
            -v|--verbose) VERBOSE=true; shift ;;
            --json)       JSON_OUT=true; QUIET=true; shift ;;
            --no-offsite) NO_OFFSITE=true; shift ;;
            --no-prune)   NO_PRUNE=true; shift ;;
            --allow-shrink) ALLOW_SHRINK=true; shift ;;
            --force)      FORCE=true; shift ;;
            -h|--help)    usage; exit 0 ;;
            -V|--version) echo "$BUCKETOOL_VERSION"; exit 0 ;;
            -*)           if [[ -n $cmd ]]; then rest+=("$1"); shift
                          else echo "unknown option: $1 (see -h)" >&2; exit 2; fi ;;
            *)            if [[ -z $cmd ]]; then cmd="$1"; else rest+=("$1"); fi; shift ;;
        esac
    done
    [[ -n $cmd ]] || { usage; exit 2; }
    printf '%s\n' "$BUCKETOOL_PY" >"$PY"
    CMD_NAME="$cmd"
    # recorded in the audit log: never with credentials from a URL
    CMD_ARGS="$(printf '%s ' ${rest[@]+"${rest[@]}"} | sed -E 's#(://)[^[:space:]]*@#\1****@#g; s/ $//')"
    case "$cmd" in _py|parse-url) CMD_NAME="" ;; esac
    case "$cmd" in
        parse-url) cmd_parse_url ${rest[@]+"${rest[@]}"}; exit $? ;;
        self-update|update) cmd_self_update ${rest[@]+"${rest[@]}"}; exit $? ;;
        _py) python3 "$PY" ${rest[@]+"${rest[@]}"}; exit $? ;;   # internal: tests call the helper directly
    esac
    load_config
    # Commands are called plainly, never as `cmd || rc=$?`: bash suspends set -e
    # for everything below a command in an ||/&& list, including the guarded
    # per-source subshells. A command's non-zero return ends the run with that status.
    case "$cmd" in
        backup)   cmd_backup ${rest[@]+"${rest[@]}"} ;;
        verify)   cmd_verify ${rest[@]+"${rest[@]}"} ;;
        restore)  cmd_restore ${rest[@]+"${rest[@]}"} ;;
        drill)    cmd_drill ${rest[@]+"${rest[@]}"} ;;
        status)   cmd_status ${rest[@]+"${rest[@]}"} ;;
        list)     cmd_list ${rest[@]+"${rest[@]}"} ;;
        prune)    cmd_prune ;;
        test)     cmd_test ${rest[@]+"${rest[@]}"} ;;
        discover) cmd_discover ${rest[@]+"${rest[@]}"} ;;
        mcp)      cmd_mcp ${rest[@]+"${rest[@]}"} ;;
        *) echo "unknown command: $cmd (see -h)" >&2; exit 2 ;;
    esac
    exit 0
}

main "$@"
