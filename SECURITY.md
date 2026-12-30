# Security policy

## Supported versions

Only the latest release receives fixes. Update with `sudo bucketool self-update`.

## Reporting a vulnerability

Please **do not open a public issue**. Use GitHub's private reporting:
[Security → Report a vulnerability](https://github.com/deziss/bucketool/security/advisories/new).

Include the version (`bucketool --version`), the engine (rclone or aws), and steps to reproduce.
You will get an acknowledgement within a few days and a fix or mitigation plan after triage.

## Scope

In scope: credential exposure (argv, logs, files), backups reported good while incomplete,
modification of older backups, restores or drills writing to the wrong bucket, path traversal
from object keys or archive members, and self-update integrity.

Hardening checklist for production:

- run the timers as the unprivileged `bucketool` account (install.sh default) with native rclone;
- read-only keys for sources; off-site keys that cannot delete object versions, on a bucket with
  Object Lock default retention and `require_object_lock: true`;
- secrets from your secrets manager (`*_cmd`) or systemd credentials (`*_file`), not plain values;
- `audit_log` on a filesystem that supports `chattr +a`, shipped to your log system with
  `log_format: json`;
- `self-update` from releases only (checksummed); never `--main --unverified` in production.
- MCP (`mcp:`) only if you need it: keep it on localhost or behind TLS, keep the key (32+ characters) in
  env_file, and leave `writes: false` unless an agent must start backups.

Backups contain your data: protect `backup_dir`, the env file and the age identity file with
filesystem permissions or disk encryption — bucketool cannot defend a host that is already
compromised.
