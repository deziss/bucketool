# bucketool — S3 / MinIO bucket backup, restore & verify

[![ci](https://github.com/deziss/bucketool/actions/workflows/ci.yml/badge.svg)](https://github.com/deziss/bucketool/actions/workflows/ci.yml)
[![release](https://img.shields.io/github/v/release/deziss/bucketool?sort=semver)](https://github.com/deziss/bucketool/releases)
[![license: AGPL v3](https://img.shields.io/badge/license-AGPL--3.0-blue.svg)](LICENSE)
![bash](https://img.shields.io/badge/bash-4.4%2B-4EAA25?logo=gnubash&logoColor=white)
![S3 compatible](https://img.shields.io/badge/S3-AWS%20%7C%20MinIO%20%7C%20Ceph%20%7C%20R2-569A31?logo=amazons3&logoColor=white)

One shell script, one config file (YAML **or** JSON). Backs up any S3-compatible bucket —
AWS S3, MinIO, Ceph RGW, Cloudflare R2, Wasabi, Garage, DigitalOcean Spaces — to local disk, proves
the backup is complete, restores it anywhere, and runs unattended from systemd.

- **Snapshots** — every backup is a full, browsable copy, but unchanged objects are hardlinks to
  the previous backup and cost no extra disk. Thirty nightly snapshots of a 500 GB bucket
  that changes 1 GB a day take about 530 GB, not 15 TB.
- **Archives** — or one `tar.zst`, `tar.gz` or `zip` file per run, optionally encrypted with
  [age](https://age-encryption.org).
- **Verified** — a manifest records size, modification time and SHA-256 of every object.
  `verify` re-checks the backup on disk, a restored bucket, or both.
- **Retention** — keep N days, or daily/weekly/monthly/yearly (GFS), with a floor of N good backups.
- **Automated** — nightly backup + weekly full verify and restore drill, email/webhook/healthchecks
  alerts (cron-only, so a manual run stays quiet), Prometheus metrics, off-site copy to a second S3.

Operating procedure: [SOP.md](SOP.md). Something failing: [TROUBLESHOOTING.md](TROUBLESHOOTING.md).

> **Your real config never belongs in git.** Copy an example to `/etc/bucketool/bucketool.yml`, put keys
> in `/etc/bucketool/bucketool.env` (mode 0600). `.gitignore` blocks real configs, env files, keys and
> backup artifacts.

## Install

```bash
git clone https://github.com/deziss/bucketool.git && cd bucketool
sudo ./install.sh --with-rclone --systemd   # rclone is optional: docker is used if it is missing

# edit /etc/bucketool/bucketool.yml and /etc/bucketool/bucketool.env, then:
bucketool test --deep
```

`install.sh` puts the script in `/opt/bucketool`, links `/usr/local/bin/bucketool`, refreshes the
examples in `/etc/bucketool`, and never touches an existing `bucketool.yml` / `bucketool.env`.
`--with-rclone` downloads a pinned rclone and checks it against the official `SHA256SUMS`.
`--systemd` enables the nightly backup timer and the weekly verify/drill timer.
Re-running it is the whole update; without a checkout use `sudo bucketool self-update`.

The timers run as an unprivileged **`bucketool`** account that install.sh creates: the config is
`root:bucketool 0640`, `backup_dir` belongs to the account, and the units may write only the paths
the config names (a drop-in in `bucketool-*.service.d/10-install.conf`, regenerated on every install).
An existing install keeps running as root until you move it: `sudo ./install.sh --systemd --user bucketool --chown`.
Give the account native rclone (`--with-rclone`) rather than `--docker-group`, which is root-equivalent.

Requirements: `bash` 4.4+, `python3` (stdlib only; PyYAML is used if present), GNU coreutils/tar,
`flock`, and one S3 client: `rclone` ≥ 1.66, `aws` CLI v2, or `docker` (then the pinned
`rclone/rclone` or `amazon/aws-cli` image is used).
Optional: `zstd` (tar.zst), `pigz`, `age` (encryption), `curl` (alerts, self-update).

## Config

```yaml
env_file: /etc/bucketool/bucketool.env

defaults:
  backup_dir: /backup/s3
  format: snapshot            # snapshot | tar.zst | tar.gz | zip
  retention_days: 30
  retention_min_keep: 3

endpoints:
  minio_prod:
    url: "https://${MINIO_ACCESS_KEY}:${MINIO_SECRET_KEY}@minio.example.com:9000?provider=Minio&path_style=true"
  aws_main:
    provider: AWS
    region: ap-south-1
    access_key_env: AWS_ACCESS_KEY_ID
    secret_key_env: AWS_SECRET_ACCESS_KEY

sources:
  - name: media
    endpoint: minio_prod
    bucket: media
    exclude: ["tmp/**"]
  - name: minio_all             # every bucket on the server, new ones included
    endpoint: minio_prod
    all_buckets: true
    exclude_buckets: ["scratch-*"]

targets:
  minio_dr: { endpoint: minio_prod, bucket: media-restore, create: true }
```

The full set of keys, with comments, is in [bucketool.example.yml](bucketool.example.yml)
([JSON twin](bucketool.example.json)). The config is found in this order: `-c FILE` →
`$BUCKETOOL_CONFIG` → `./bucketool.yml|.yaml|.json` → next to the script → `/etc/bucketool/`.

**Endpoints** take `engine: rclone | aws` (see below) and a URL (`s3://`, `https://`, `http://`; `?tls=false` for plain HTTP on `s3://`)
or fields: `provider`, `endpoint`, `region`, `access_key[_env|_file]`, `secret_key[_env|_file]`,
`session_token[_env|_file]`, `env_auth` (instance role / AWS profile), `path_style`, and
`options:` — any [rclone s3 option](https://rclone.org/s3/) passed through (e.g. `storage_class`,
`server_side_encryption`). Credentials reach rclone through environment variables only — never
the command line, never a config file on disk. Check how a URL is read with
`bucketool parse-url URL`.

**Sources** need `endpoint` and `bucket` (or `all_buckets: true` with optional `include_buckets` /
`exclude_buckets` globs; each bucket becomes the label `<name>_<bucket>`). Optional: `prefix`,
`include` / `exclude` ([rclone filter patterns](https://rclone.org/filtering/)), `max_size`,
`enabled`, and per-source overrides of `format`, `compression_level`, `zstd_long`, `cache`,
`verify`, retention keys, `transfers`, `checkers`, `bwlimit`, `encrypt`, `age_recipients`.

**Targets** are where `restore` and `drill` write: `endpoint`, `bucket`, optional `prefix`,
`create` (create the bucket), `verify` (default check after a restore), `scratch` (allowed as a
drill target).

### Engine: rclone or aws-cli

Every S3 call goes through one of two engines, chosen with `engine:` in `defaults` or per endpoint:

| | `engine: rclone` (default) | `engine: aws` |
|---|---|---|
| Client | rclone ≥ 1.66 or `rclone/rclone:1.75.2` | aws-cli v2 or `amazon/aws-cli:2.40.2` |
| Listing | `lsjson --fast-list` | `s3api list-objects-v2` (ListObjectsV2) |
| Download | exact key list (`copy --files-from-raw`) | `s3 sync` limited by the same filters |
| Filters (`include`/`exclude`) | [rclone patterns](https://rclone.org/filtering/) (`*` stops at `/`, `**` crosses it) | shell globs on the key (`*` crosses `/`) |
| `bwlimit` | rates and timetables | plain rates only (`50M`) |

Both feed the same manifest, gate, verify and retention logic, and the end-to-end suite runs
in full against each. Use `engine: aws` when rclone misbehaves against a particular server —
users report rclone runs against some MinIO deployments that finish without error yet miss
objects or see listings change between runs. bucketool's gate catches a short download either way;
switching the engine is the fix when the listing itself is the problem. aws-cli also gives you
instance-role and SSO credentials exactly as the AWS tooling resolves them (`env_auth: true`).
The aws engine sends `AWS_REQUEST_CHECKSUM_CALCULATION=when_required` so aws-cli ≥ 2.23 works
with servers that reject its default CRC checksums. Switching the engine of an existing source
re-downloads it once (the two clients report LastModified with different precision).

#### Using the aws-cli engine

```bash
# 1. aws-cli v2 on the host (optional: without it bucketool runs the pinned amazon/aws-cli image)
curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-$(uname -m).zip" -o awscliv2.zip
unzip -q awscliv2.zip && sudo ./aws/install && aws --version      # must print aws-cli/2.x
```

```yaml
# 2. switch everything, or one endpoint, to aws-cli
defaults:
  engine: aws                        # all endpoints

endpoints:
  minio_prod:                        # MinIO through aws-cli
    engine: aws
    url: "http://${MINIO_ACCESS_KEY}:${MINIO_SECRET_KEY}@minio.example.com:9000?provider=Minio&path_style=true"
  aws_main:                          # AWS with the instance role / SSO / AWS_PROFILE — no keys in bucketool
    engine: aws
    provider: AWS
    region: ap-south-1
    env_auth: true
```

```bash
# 3. same commands as with rclone
bucketool parse-url 'http://AK:SK@minio.example.com:9000?provider=Minio&engine=aws'   # engine can sit in the URL
bucketool test --deep                       # prints "aws-cli v2.x (native|docker)" and "(aws)" per source
bucketool discover --sizes                  # buckets via s3api list-buckets
bucketool backup media -n                   # dry run: listing via s3api list-objects-v2
bucketool backup all
bucketool verify --latest media --full
bucketool restore --latest media -t minio_dr --verify full
bucketool drill media -t scratch -y
```

```bash
# 4. cross-check a backup by hand with plain aws-cli (MinIO needs --endpoint-url)
export AWS_ACCESS_KEY_ID=... AWS_SECRET_ACCESS_KEY=... AWS_DEFAULT_REGION=us-east-1
aws --endpoint-url http://minio.example.com:9000 s3 ls s3://media --recursive --summarize | tail -2   # objects + bytes at the source
python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); print(m["objects"], m["bytes"])' \
    /backup/s3/media/$(ls /backup/s3/media | grep Z$ | tail -1)/meta.json                            # objects + bytes in the backup
aws --endpoint-url http://minio.example.com:9000 s3 ls s3://media-restore --recursive | wc -l        # after a restore
```

Pin a different image with `defaults.aws_image`, or force the container even when aws-cli is
installed with `defaults.rclone: docker` (that setting governs both clients). Credentials reach
aws-cli as environment variables inside a subshell only (`AWS_SHARED_CREDENTIALS_FILE=/dev/null`
unless `env_auth: true`), never on its command line or in `~/.aws`.

## Enterprise features

| Need | What bucketool does | Config |
|---|---|---|
| Faithful restores | Content-Type, Cache-Control, Content-Disposition/Encoding and user metadata (`x-amz-meta-*`) are kept as `user.*` xattrs on the backup files (and inside tar archives) and put back on restore. File attributes are never added to restored objects, and object metadata can never set modes or owners on the backup host. | `metadata: true` (default; rclone engine, snapshot and tar formats) |
| Ransomware-resistant copies | The off-site bucket's Object Lock default retention and versioning are read before every copy (built-in SigV4 client, any engine). With `require_object_lock`, a bucket whose copies could be deleted fails the run instead of quietly accepting it. | `offsite.require_object_lock`, `offsite.require_versioning` |
| Audit trail | One JSON record per run in `audit_log`: run id, user (`SUDO_USER` aware), host, command, arguments (URL credentials masked), exit code, duration, and every backup, restore, prune, verify and drill it did. install.sh makes the file append-only (`chattr +a`) where the filesystem allows. | `audit_log: /var/log/bucketool-audit/audit.jsonl` |
| Central logging | `log_format: json` writes one JSON object per line (`ts`, `level`, `run_id`, `host`, `command`, `msg`) for Loki, ELK, Splunk or journald forwarding. | `log_format: json` |
| Secrets managers | Any credential can come from a command (`*_cmd`): Vault, AWS Secrets Manager, GCP Secret Manager, sops, pass, 1Password CLI. Its output is the secret; it is never logged and never on a command line. `*_file` covers systemd `LoadCredential=` and Kubernetes secrets. | `secret_key_cmd: "vault kv get -field=secret_key secret/minio"` |
| Least privilege | Services run as the `bucketool` account; the config is root-owned and only readable by it. `sudo bucketool …` re-runs itself as that account, so manual runs never leave files the timers cannot use. | `install.sh --user` |
| Fleet view | `bucketool status` (or `--json`) shows each label's newest good backup, its age, verification, off-site copy and last drill result. With `catalog:` every host publishes that JSON to one central bucket (`hosts/<hostname>.json`) after each run — point a dashboard or a check at it. | `catalog: { enabled, endpoint, bucket, prefix }` |
| Object tags and ACLs | `tags: true` keeps each object's tags, `acls: true` its ACL (one request per new or changed object; unchanged ones reuse the last backup's). Both are put back after a restore; ACLs only onto the server they came from, since their grantees belong to it. `restore --no-tags` skips them. | `tags: true`, `acls: true` |
| Object history | `versions: true` keeps older versions and delete markers of a versioned bucket in each snapshot (`versions/`, hardlinked between snapshots: a version never changes, so it is stored once). `restore --versions` replays the history oldest first into a versioned bucket; S3 gives replayed versions new IDs and dates, so the order and contents come back, not the original version IDs. | `versions: true`, `versions_keep`, `versions_max_age_days` |
| Very large buckets | `split: prefix` turns one bucket into one label per top-level folder, so each folder lists, resumes, verifies and prunes on its own; `parallel: N` runs N of them at once; `shard: "i/n"` lets n hosts share a bucket, each taking a fixed part. `restore --latest <source>` puts every folder back where it was. | `split`, `parallel`, `shard` |
| Supply chain | `self-update` installs only releases whose `SHA256SUMS` match; following `main` needs `--main --unverified`. | — |

```bash
bucketool status                       # per-label: last good backup, age, verify, off-site, last drill
bucketool status --json | jq '.labels[] | select(.last_good_age_s > 93600)'   # anything older than 26 h
sudo tail -1 /var/log/bucketool-audit/audit.jsonl | jq '{user, command, exit, events}'
```

## Everyday use

```bash
bucketool test --deep                         # rclone, disk, every source/target/off-site, unbackupable keys
bucketool discover                            # buckets on each server, and which nobody backs up
bucketool backup all                          # what the nightly timer runs
bucketool backup media,invoices -n            # dry run: what would be downloaded
bucketool list                                # backups, sizes, what hardlinks save
bucketool verify --latest all --full          # re-hash every object of every newest backup
bucketool restore --latest media -t minio_dr  # newest good backup into a bucket, then verify it
bucketool drill media -t scratch -y           # restore drill with RPO/RTO report
bucketool prune                               # apply retention now
```

Exit status: `0` ok, `1` failure, `2` usage, `3` finished with warnings (an object could not be
backed up, or changed during the run — see `skipped.jsonl`), `10` update available.

## How a backup works

```
list bucket once ─► diff with last manifest ─► link/unlink ─► download changes ─► gate ─► hash ─► commit ─► verify ─► off-site ─► prune
```

1. **One listing, no per-object requests.** `rclone lsjson --fast-list --use-server-modtime`
   returns key, size and LastModified for the whole bucket. Nothing is read per object.
2. **bucketool decides what changed**, by comparing (size, LastModified) with the previous good
   backup's manifest — not by trusting ETags, which are not checksums for multipart uploads.
3. **Snapshots** start as `cp -al` of the previous snapshot. Every changed or deleted object is
   *unlinked* from the new tree before anything is downloaded, so rclone only ever writes new
   files. Older snapshots cannot be modified, whatever rclone does.
4. **Exactly the missing objects are downloaded** (`rclone copy --files-from-raw`).
5. **Gate**: the files on disk must equal the expected (key, size) set exactly. An object that was
   deleted or rewritten on the source during the run is dropped with a warning (exit 3) instead of
   failing every night; a genuine download failure fails the run and the next run resumes it.
6. **Hash**: SHA-256 for new files; unchanged files inherit their hash only when they are provably
   the same inode as before.
7. **Shrink guard**: an empty listing where the last backup had objects, or more than
   `max_delete_percent` (50%) of objects gone at once, stops the run before anything is
   committed or copied off-site — a broken listing must not become the newest backup.
   `--allow-shrink` accepts it when the bucket really was emptied. Objects moved to
   GLACIER/DEEP_ARCHIVE keep the copy from the previous backup.
8. **Commit**: `manifest.jsonl.gz`, `SHA256SUMS`, fsync, atomic rename, then `meta.json` last —
   a backup without `meta.json` never counts.

On disk:

```
/backup/s3/<label>/
  20261113T013000Z/            # UTC timestamp
    data/<keys...>             # snapshot format
    <label>.tar.zst[.age]      # or archive formats
    manifest.jsonl.gz          # {"k":key,"s":size,"m":last-modified,"h":sha256} per object
    SHA256SUMS                 # checksums of the manifest and archive
    skipped.jsonl              # objects that could not be backed up, and why (if any)
    meta.json                  # counts, bytes, duration, verify result, off-site status
  20261114T013000Z.part/       # an interrupted run — resumed by the next one
/backup/s3/.cache/<label>/     # archive formats: staging mirror (cache: keep)
/backup/s3/reports/            # verify and drill reports
```

## Formats and saving disk

| Option | What it saves |
|---|---|
| `format: snapshot` | Unchanged objects cost nothing per extra backup (hardlinks). `list` shows the saving. |
| `format: tar.zst` + `compression_level` (1-19) + `zstd_long` | One compressed file per run; text, logs and JSON shrink a lot. |
| `format: zip` | Opens anywhere; content only (no metadata). |
| `keep_daily/weekly/monthly/yearly` | GFS thinning: e.g. 7 daily + 4 weekly + 12 monthly = 23 backups covering a year. |
| `retention_min_keep` | Floor: the N newest *good* backups are never pruned, whatever their age. |
| `include` / `exclude` / `max_size` / `exclude_buckets` | Don't back up temp files, caches, giant exports. |
| `cache: drop` | Archive formats keep no staging mirror (each run downloads everything). |
| `min_free_space` | A run refuses to start rather than fill the disk (checks bytes and inodes). |

Snapshots are the right default: restore of a single object is a file copy, and incremental
cost is close to zero. Archives suit buckets that change completely between runs, or when the
backup must be one encrypted file.

**Encryption**: `encrypt: age` with `age_recipients` (public keys) on a `tar.zst` / `tar.gz`
source. The host that makes backups never needs the private key; restore and full verify need
`defaults.age_identity_file` (mode 0600). `bucketool test` checks the key pair matches.

## Verify

```bash
bucketool verify --latest media              # quick: every object present with the right size, SHA256SUMS, archive integrity
bucketool verify --latest media --full       # re-hash every object against the manifest
bucketool verify --latest media -t minio_dr  # also check a restored bucket against the backup
bucketool verify /backup/s3/media/20261113T013000Z
```

Every backup is verified right after it is written (`defaults.verify`, `quick` by default). When
`--full` finds a damaged file in a snapshot, the report also lists every older snapshot that shares
the damaged inode, and the object is downloaded fresh on the next run.

## Restore

```bash
bucketool restore --latest media -t minio_dr                           # merge into the target bucket
bucketool restore --latest media --at 2026-11-01 -t minio_dr           # newest good backup on or before a date (UTC)
bucketool restore --latest media --prefix invoices/2026 --to-dir /srv/restore
bucketool restore --latest media --include '*.pdf' -t minio_dr --verify full
bucketool restore -f /backup/s3/media/20261113T013000Z -t minio_dr --mode mirror -y
```

- `--mode merge` (default) uploads the backup over the target; `skip-existing` leaves existing
  objects alone; `mirror` also deletes target objects that are not in the backup (asks first).
- After every restore the target is listed and compared with the manifest; `--verify full`
  compares every object byte for byte; `--verify none` skips it.
- Restores refuse a backup marked `verify=failed` (`--force` overrides) and check the files
  against the manifest before writing anything.
- A restore into a bucket that a source reads from (compared by host:port and bucket, not by name)
  is refused unless `--force-source`.
- Folder marker objects (`photos/`) are recreated. Object metadata (Content-Type, user metadata,
  tags) is not kept: Content-Type is derived from the file extension on upload.

## Automation

`install.sh --systemd` installs two timers:

| Timer | Runs | When |
|---|---|---|
| `bucketool-backup.timer` | `backup all` → verify → off-site → prune → metrics → alerts | nightly 01:30 |
| `bucketool-verify.timer` | `verify --latest all --full`, then `drill` | Sundays 05:00 |

`SuccessExitStatus=3` keeps warnings from marking the unit failed. `ReadWritePaths` in the units
must match `backup_dir`. cron works too:

```cron
30 1 * * * BUCKETOOL_CONFIG=/etc/bucketool/bucketool.yml BUCKETOOL_SCHEDULED=1 /opt/bucketool/bucketool.sh backup all -y -q >> /var/log/bucketool-cron.log 2>&1
```

- **Alerts**: `notify.status` picks which runs alert (`ok`, `failed`, `warning` — say `success`
  or `errors` if you prefer; the old `on_success: true` still works). `notify.webhook` gets a
  JSON POST and `notify.email` sends a mail (see below) for those runs. A failed alert never
  fails a backup.
- **Manual runs stay quiet**: with `notify.only_scheduled: true` (the default), a run from a
  terminal sends nothing — only cron / systemd runs alert. bucketool decides by looking for a
  terminal; when a wrapper confuses it, say so outright with `BUCKETOOL_SCHEDULED=1` (the units
  in `systemd/` set it, the cron line above does too). Set `only_scheduled: false` to have
  manual runs alert as well.
- **Healthcheck beacon**: `notify.healthcheck_url` gets `/start`, success and `/fail` pings
  ([healthchecks.io](https://healthchecks.io) or compatible). A beacon is not a message to a
  person, so it follows every real run, manual ones included.
- **Email alerts**: point `notify.email` at any SMTP server (Gmail app password, SES,
  Outlook, Mailgun, a localhost relay). Multiple `to`/`cc`/`bcc` recipients, a display name and
  a subject prefix are optional niceties; the password lives in `env_file` under the variable
  named by `password_env` and never travels on a command line. `smtplib: host:465` (or
  `smtps://`) is implicit TLS, `host:587` upgrades with STARTTLS.

```yaml
notify:
  status: [failed, warning]     # what to alert on: ok/success, failed/error, warning
  only_scheduled: true          # a manual run stays quiet; cron and systemd alert
  email:
    enabled: true
    to: [ops@corp.com, oncall@corp.com]
    from: backups@host01.example.com
    from_name: Backups (host01)
    subject_prefix: "[bucketool]"
    smtplib: smtp.corp.com:587
    username: backup@corp.com
    password_env: SMTP_PASSWORD  # the NAME of a variable in env_file, not the password
```

  `bucketool.sh test` prints what is switched on and whether this run would have sent;
  `test --deep` sends one live test mail, but only from a scheduled run (a manual one reports
  why it skipped). `BUCKETOOL_SCHEDULED=1 ./bucketool.sh test --deep` is the way to prove
  SMTP works right after setting it up.
- **Metrics**: with `metrics.textfile_dir`, a `bucketool.prom` file for node_exporter's textfile
  collector: `bucketool_last_success_timestamp_seconds`, `bucketool_last_backup_ok`, `bucketool_backup_bytes`,
  `bucketool_backup_unique_bytes`, `bucketool_backup_objects`, `bucketool_backup_skipped_objects`,
  `bucketool_backup_duration_seconds`, `bucketool_backups` — all per label. Alert on
  `time() - bucketool_last_success_timestamp_seconds > 93600`.
- **Locks**: two runs never touch the same label at once; prune waits for running backups and
  verifies. A run waits up to `lock_wait` seconds, then fails rather than run unlocked.
- **Resume**: an interrupted snapshot run is picked up by the next run; what was already
  downloaded is not downloaded again.

## Off-site copy

```yaml
offsite: { enabled: true, endpoint: offsite_s3, bucket: s3-backups, prefix: host01, retention_days: 90 }
```

- For copies nobody can delete early, create the off-site bucket with **Object Lock** and a default
  retention (e.g. `mc mb --with-lock` + `mc retention set --default COMPLIANCE 30d`, or the AWS
  console), and set `require_object_lock: true`: every run checks the bucket before uploading and
  fails loudly if the protection is gone.
- Snapshots keep `<prefix>/<label>/current/` in step with the newest backup, uploading only the
  objects that changed and deleting the ones that went away. Each backup's manifest goes to
  `<label>/manifests/<timestamp>/`. **Turn on bucket versioning** (and a lifecycle rule for
  non-current versions) on the off-site bucket for point-in-time history; `test --deep` warns when it
  is off. Use credentials that cannot delete object versions, or Object Lock, so a compromised host
  cannot erase the off-site copy.
- Archives are copied as they are to `<label>/<timestamp>/` and pruned after `retention_days`.
- Off-site snapshots are plain files. For encrypted off-site copies use an archive format with
  `encrypt: age`.

## MCP (AI hosts over HTTP)

`bucketool mcp` serves the [Model Context Protocol](https://modelcontextprotocol.io) over
Streamable HTTP (`POST /mcp`, JSON answers, no session) so an agent host can ask about the backups.
It is off until you set it up, and it needs no other software: the server is `mcp_server.py`, the
standard library only.

Switch it on in the config, and put the key in the env file (never on the command line):

```yaml
mcp:
  enabled: true              # off by default
  listen: 127.0.0.1          # keep it on localhost
  port: 8765
  token_env: BUCKETOOL_MCP_KEY   # the variable in env_file holding the key
  writes: false              # true also allows backup_source and verify_backup
```

```bash
# /etc/bucketool/bucketool.env (mode 0600): at least 32 characters
BUCKETOOL_MCP_KEY=<openssl rand -hex 32>
```

Then `bucketool mcp`. It refuses to run as root unless you pass `--allow-root`. The optional unit is
installed only with `sudo ./install.sh --mcp --user bucketool --chown` (never as root, and never enabled):
then `sudo systemctl enable --now bucketool-mcp`. A key shorter than 32 characters, or an unknown `mcp:`
setting, stops the start.

| Tool | Kind | What it does |
|---|---|---|
| `list_config` | read | sources and targets, credentials masked |
| `list_backups` | read | backups of every source, or of one (`source`) |
| `get_status` | read | newest good backup, its age, last verify, off-site copy, drill |
| `check_setup` | read | `bucketool test`: tools, disk, endpoints, buckets, keys (contacts the servers) |
| `get_version` | read | version of the installed script |
| `get_job_status` | read | the latest background action: running, succeeded, failed, output end |
| `backup_source` | write, destructive | back up one configured source, in the background (only with `writes: true`). The run also applies the retention policy, as the nightly run does: older backups beyond it are deleted |
| `verify_backup` | write | verify the newest backup of one source, `quick` or `full`, in the background |

Restore, migrate, prune, self-update and any path or address from the caller are not offered.
Source names must be configured names; the server never passes anything else to the script.
Only one write runs at a time; a second is refused until the first has finished.

Connect with curl (the key stays in your shell, not in the config):

```bash
K=...   # your key
curl -s http://127.0.0.1:8765/mcp -H "Authorization: Bearer $K" -H 'Content-Type: application/json' \
     -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'
curl -s http://127.0.0.1:8765/mcp -H "Authorization: Bearer $K" -H 'Content-Type: application/json' \
     -d '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"get_status","arguments":{}}}'
```

Any MCP client that supports Streamable HTTP and a bearer token works with the same URL and header.
Requests from a browser origin other than the server's own are refused (403), bodies are limited to
1 MiB, and a wrong or missing key gets 401. Keep the port on localhost or behind a TLS proxy: the key
travels in every request.

`self-update` installs `mcp_server.py` next to the script, checksum-verified from the same release, and
refuses the whole update if that file is missing. It also fetches the file when the script is already
current but the file is missing; `bucketool self-update --check` reports that case (exit 10).

Upgrading from 1.3.0: the old updater swaps only the script. Run `sudo bucketool self-update` twice:
the first run installs the new script, the second fetches `mcp_server.py`. Or re-run the checkout's
`sudo ./install.sh`, which installs both.

## Security

- Credentials only through environment variables (`RCLONE_CONFIG_*`); rclone runs with an empty
  in-memory config, and every inherited `RCLONE_*` variable is cleared first.
- `umask 077`; `backup_dir` is made `0700`; the age identity file must be `0600`.
- A backup is as sensitive as the bucket. Keep `backup_dir` on an encrypted disk, or use
  `encrypt: age`.
- Services run unprivileged; secrets can come from a secrets manager (`*_cmd`) instead of the env file;
  every run is recorded in the audit log.
- Restores never delete without `--mode mirror` and a confirmation; drills only use targets marked
  `scratch: true`, refuse a non-empty scratch bucket, and delete only the keys they wrote.

## Limits

- Per-object retention (Object Lock) settings are not backed up. Object metadata is kept with the
  rclone engine and the snapshot/tar formats, not with `engine: aws` or `format: zip`; tags, ACLs and
  versions need access keys (not `env_auth`), and versions need the snapshot format.
- Replayed versions get new version IDs and timestamps (S3 assigns them); versions over 5 GB are not
  replayed.
- Objects whose names cannot be files (`a` next to `a/b`, `//`, `..`, segments over 255 bytes, line
  breaks) and objects in GLACIER/DEEP_ARCHIVE storage are skipped and listed in `skipped.jsonl`
  (exit 3). `test --deep` reports them up front.
- Snapshot dedup is per file: a 10 GB object that changes by one byte is stored again.
- A split source restores as a whole into a bucket; into a directory, restore its labels one by one.
  `--mode mirror` is refused for split labels (it would delete the other folders).
- Memory: about 300 MB per million objects during a run.

## Contributing

Bug reports and pull requests are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md).
Security issues: [SECURITY.md](SECURITY.md), please not as public issues.

```bash
bash -n bucketool.sh && shellcheck --severity=warning bucketool.sh install.sh tests/e2e.sh
python3 tests/test_py.py       # unit tests for the embedded helper
tests/e2e.sh                   # full round trip against a throwaway MinIO (needs docker)
```

## License

GNU Affero General Public License v3.0 or later — see [LICENSE](LICENSE).
Copyright (C) 2026 Anshu Kushwaha. bucketool comes with **no warranty**.
