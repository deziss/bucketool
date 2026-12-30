# Changelog

## 1.4.0 — 2026-12-30

- **MCP endpoint** (`bucketool mcp`): read tools (sources and targets, backups, health, configuration
  check, version, background job status) over Streamable HTTP with an API key. Off by default: set
  `mcp.enabled: true`, and the key (32+ characters) in env_file (`mcp.token_env`) or a file
  (`mcp.token_file`). Writes only with `mcp.writes: true`: `backup_source` and `verify_backup`.
  `backup_source` is marked destructive: its run applies the retention policy, as the nightly run does.
- **Never as root**: `bucketool mcp` refuses to run as uid 0 unless `--allow-root` is given. The optional
  unit `bucketool-mcp.service` is installed only by `install.sh --mcp`, never enabled, and `--mcp` refuses a
  root service account (use `--user bucketool --chown`).
- **Hardening**: a 30-second socket timeout; output is read as it comes and capped, and masked before it is
  cut; at most 4 calls at once (more get 429); a warning on stderr for a non-loopback address; a running
  script is killed when the server stops and when a job outlasts its timeout.
- **Self-update** fetches `mcp_server.py` from the same release, checked against `SHA256SUMS`, also when
  the script is current but the file is missing; `--check` reports that case.
- Upgrading from 1.3.0: run `sudo bucketool self-update` twice (or re-run the checkout's `install.sh`).
## 1.3.0 — 2026-12-12

- **Object tags** (`tags: true`) and **ACLs** (`acls: true`) are backed up — one request per new or
  changed object, unchanged objects reuse the last backup's — and put back after a restore. ACLs
  are restored only onto the server they came from; `restore --no-tags` skips both.
- **Object history** (`versions: true`): older versions and delete markers of a versioned bucket
  are kept in each snapshot under `versions/`, hardlinked between snapshots so each version is
  stored once, verified like objects (size, SHA-256), and limited by `versions_keep` /
  `versions_max_age_days`. `restore --versions` replays the history oldest first into a versioned
  bucket, including deletions. Works with either engine.
- **Very large buckets**: `split: prefix` backs up one label per top-level folder, `parallel: N` runs
  N labels at once, `shard: "i/n"` lets several hosts share one bucket deterministically.
  `restore --latest <source>` restores every folder back under its own prefix.
- The built-in S3 client (SigV4) now signs any request, streams uploads and downloads, and honours
  `no_check_certificate`.
- Fix: parallel labels keep separate error files and aws-cli configs.

## 1.2.0 — 2026-12-12

Enterprise hardening.

- **Object metadata is backed up and restored**: Content-Type, Cache-Control, Content-Disposition,
  Content-Encoding and user metadata (`x-amz-meta-*`) travel as `user.*` xattrs on snapshot files
  and inside tar archives (`metadata: true`, default; rclone engine). A metadata mapper keeps file
  attributes out of restored objects and stops object metadata from setting modes or owners on
  the backup host (an object with `x-amz-meta-mode: 104755` can no longer produce a setuid file).
  Metadata that merely shares those names (s3fs/goofys `uid`, `gid`, `mode`) is kept under a
  renamed key on disk and restored under its original name.
- **Immutability is enforced, not assumed**: a built-in SigV4 client reads the off-site bucket's
  versioning and Object Lock default retention (any engine). `offsite.require_object_lock` /
  `require_versioning` fail the run when the protection is missing; `test` reports it.
- **Audit log**: `audit_log` gets one JSON record per run — run id, user (sudo-aware), host,
  command, masked arguments, exit code, duration, and every backup/restore/prune/verify/drill.
  install.sh makes it append-only where the filesystem allows.
- **JSON logs**: `log_format: json` for central log pipelines.
- **Secrets managers**: `access_key_cmd`, `secret_key_cmd`, `session_token_cmd` and
  `notify.email.password_cmd` read a secret from Vault, AWS Secrets Manager, sops, pass, … The
  output is never printed, even when the command fails.
- **Unprivileged services**: install.sh creates a `bucketool` service account, gives it the config
  read-only and the backup dir, and writes a unit drop-in with the account and the writable paths
  taken from the config (`--user`, `--chown`, `--docker-group`). Existing root installs stay root
  until moved.
- **Fleet view**: `bucketool status [--json]` (newest good backup, age, verify, off-site, last drill
  per label) and `catalog:`, which publishes that JSON per host to one central bucket.
- `self-update --main` requires `--unverified`: only checksummed releases install silently.
- `sudo bucketool …` on a host whose timers run as the service account re-runs itself as that
  account, so manual runs never leave root-owned files the timers cannot use.
- `discover` fails fast and exits non-zero when a server cannot be listed; a failing `*_cmd`
  never echoes the command's output; endpoint secrets are resolved once per run.
- Fix: `grep -q` at the end of a pipeline under pipefail could report a false negative
  (self-update's script check).

## 1.1.0 — 2026-11-30

- **Email alerts.** `notify.email` sends the run report over SMTP: one or many `to`/`cc`/`bcc`
  recipients, `from` + `from_name`, a `subject_prefix`, any SMTP server (implicit TLS on 465,
  STARTTLS on 587, or an unauthenticated localhost relay). The password is read from the
  variable named by `password_env` (or a `password_file`) inside the helper, so it never appears
  in a command line or the log. Sending mail uses python3, which bucketool already requires.
- **Choose what alerts**: `notify.status: [failed, warning]` (accepted words: ok/success,
  failed/error/fail, warning; the old `on_success:` still works and stays in sync). It is
  `status`, not `on` — YAML reads a bare `on:` as `true`.
- **Manual runs stay quiet**: `notify.only_scheduled: true` (the default) sends alerts only from
  cron / systemd runs; a run from a terminal prints nothing to anyone's mailbox. bucketool
  decides by looking for a terminal — set `BUCKETOOL_SCHEDULED=1` to say so outright (the units
  in `systemd/` now set it). `only_scheduled: false` restores the old always-alert behaviour,
  and `notify.email.only_scheduled` overrides it for mail alone.
- The healthcheck beacon is a beacon, not a message: it keeps firing on every real run,
  manual ones included.
- `bucketool.sh test` now reports the alert setup (statuses, run type, recipients, whether the
  SMTP password variable is set); `test --deep` sends one live test mail from a scheduled run.
- Fix: a bare `host` SMTP server defaults to port 587 with STARTTLS (implicit TLS only for
  `smtps://` or an explicit `:465`), and an IPv6 SMTP server keeps its brackets. An unknown
  word in `notify.status` is an error instead of being silently dropped.

## 1.0.2 — 2026-11-13

- `access_key_env` / `secret_key_env` holding a key value instead of a variable name is now an
  error that never prints the value (it used to be echoed in a "not set" warning).

## 1.0.1 — 2026-11-13

- Fix: Ctrl-C now stops a run. `timeout` had moved rclone/aws-cli out of the terminal's
  process group, so interrupts never reached them and a stuck call waited for `defaults.timeout`.
- Fix: an endpoint that does not answer no longer hangs for up to hours: connects time out
  after 15 s (`--contimeout` / `--cli-connect-timeout`), and `test` retries only once, so it
  reports `dial tcp ... i/o timeout` within about a minute.

## 1.0.0 — 2026-11-13

First release.

- Back up any S3-compatible bucket (AWS S3, MinIO, Ceph, R2, Wasabi, Garage, ...) through rclone,
  native (>= 1.66) or the pinned `rclone/rclone:1.75.2` container.
- Formats: hardlinked incremental snapshots, `tar.zst`, `tar.gz`, `zip`; optional `age` encryption
  for tar formats.
- One listing per run, no per-object HEAD requests; bucketool decides what changed from the previous
  manifest and unlinks changed paths before downloading, so older snapshots are never modified.
- Completeness gate, resumable interrupted runs, objects changing mid-run reported instead of failing.
- Manifest with SHA-256 per object; `verify` quick/full, against a restored bucket, with bit-rot
  reporting across shared inodes.
- Restore to a bucket or directory: `--at`, `--prefix`, `--include`, merge/mirror/skip-existing,
  folder markers recreated, post-restore verification; refuses to write into a source bucket.
- Restore drills into scratch targets with RPO/RTO reports.
- Retention by days or GFS (daily/weekly/monthly/yearly) with a floor of N good backups.
- Off-site copy to a second S3 (delta-driven for snapshots), off-site retention.
- `all_buckets` sources, `discover`, `test --deep`, `list` with hardlink savings.
- Two S3 engines, per endpoint or default: rclone and aws-cli v2 (native or pinned
  `amazon/aws-cli:2.40.2` container); the end-to-end suite runs against both.
- Safety: shrink guard (`max_delete_percent`, `--allow-shrink`), restores refuse failed backups
  and pre-check files, fail-closed source-bucket and scratch-emptiness checks, one broken source
  no longer stops the others, unknown config keys are errors, alert URLs kept out of `ps`,
  self-update verifies the release's SHA256SUMS.
- healthchecks/webhook alerts, Prometheus textfile metrics, systemd timers, `install.sh`, `self-update`.
