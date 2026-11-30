# Changelog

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
