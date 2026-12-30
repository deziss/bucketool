#!/usr/bin/env bash
#
# install.sh — install or update bucketool on this machine.
#
# Safe to re-run: the script, the example configs and the systemd units are
# refreshed, while an existing bucketool.yml / bucketool.env is never touched.
#
#   sudo ./install.sh                  # install or update
#   sudo ./install.sh --systemd        # ...and enable the nightly backup + weekly verify timers
#   sudo ./install.sh --mcp --user bucketool --chown   # ...and install (not enable) the MCP unit; never as root
#   sudo ./install.sh --with-rclone    # ...and put a checksum-verified rclone in $PREFIX/bin
#   sudo ./install.sh --user NAME      # service account the timers run as (default: bucketool;
#                                      #   an existing install keeps running as root unless asked)
#   sudo ./install.sh --chown          # ...and hand an existing backup_dir over to that account
#   sudo ./install.sh --docker-group   # ...and let it use docker (root-equivalent; prefer --with-rclone)
#   PREFIX=/opt/bucketool BIN=/usr/local/bin/bucketool CONF=/etc/bucketool ./install.sh
#
set -Eeuo pipefail

PREFIX="${PREFIX:-/opt/bucketool}"
BIN="${BIN:-/usr/local/bin/bucketool}"
CONF="${CONF:-/etc/bucketool}"
RCLONE_VERSION="${RCLONE_VERSION:-1.75.2}"
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WITH_SYSTEMD=false
WITH_MCP=false
WITH_RCLONE=false
RUN_USER=""
DO_CHOWN=false
DOCKER_GROUP=false
while (( $# )); do
    case "$1" in
        --systemd) WITH_SYSTEMD=true ;;
        --mcp) WITH_MCP=true ;;
        --with-rclone) WITH_RCLONE=true ;;
        --user) RUN_USER="${2:?--user needs a name}"; shift ;;
        --user=*) RUN_USER="${1#--user=}" ;;
        --chown) DO_CHOWN=true ;;
        --docker-group) DOCKER_GROUP=true ;;
        -h|--help) sed -n '3,16p' "$0"; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

say() { printf '\033[36m==>\033[0m %s\n' "$*"; }
die() { printf '\033[31mERROR\033[0m %s\n' "$*" >&2; exit 1; }

[[ -f "$SRC/bucketool.sh" ]] || die "run this from an bucketool checkout (no bucketool.sh next to install.sh)"
[[ -f "$SRC/mcp_server.py" ]] || die "mcp_server.py is missing next to install.sh — refusing an incomplete install"
bash -n "$SRC/bucketool.sh" || die "bucketool.sh does not parse — refusing to install it"

OLD=""
[[ -x "$PREFIX/bucketool.sh" ]] && OLD="$("$PREFIX/bucketool.sh" --version 2>/dev/null || true)"
NEW="$(sed -n 's/^readonly BUCKETOOL_VERSION="\([^"]*\)".*/\1/p' "$SRC/bucketool.sh" | head -1)"

install -d -m 0755 "$PREFIX" "$CONF" "$(dirname "$BIN")"
install -m 0755 "$SRC/bucketool.sh" "$PREFIX/bucketool.sh"
install -m 0644 "$SRC/mcp_server.py" "$PREFIX/mcp_server.py"     # `bucketool mcp` serves it; self-update refreshes it
for f in README.md SOP.md TROUBLESHOOTING.md CHANGELOG.md; do
    [[ -f "$SRC/$f" ]] && install -m 0644 "$SRC/$f" "$PREFIX/$f"
done
ln -sfn "$PREFIX/bucketool.sh" "$BIN"

# templates are always refreshed; real config and secrets never are
install -m 0644 "$SRC/bucketool.example.yml"  "$CONF/bucketool.example.yml"
install -m 0644 "$SRC/bucketool.example.json" "$CONF/bucketool.example.json"
install -m 0600 "$SRC/bucketool.env.example"  "$CONF/bucketool.env.example"
FRESH=false
if [[ ! -f "$CONF/bucketool.yml" ]]; then install -m 0640 "$SRC/bucketool.example.yml" "$CONF/bucketool.yml"; FRESH=true; fi
if [[ ! -f "$CONF/bucketool.env" ]]; then install -m 0600 "$SRC/bucketool.env.example" "$CONF/bucketool.env"; FRESH=true; fi

if $WITH_RCLONE; then
    command -v curl >/dev/null || die "--with-rclone needs curl"
    command -v unzip >/dev/null || die "--with-rclone needs unzip"
    arch="$(uname -m)"
    case "$arch" in x86_64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; armv7l) arch=arm-v7 ;; *) die "no rclone build for $arch" ;; esac
    zip="rclone-v${RCLONE_VERSION}-linux-${arch}.zip"
    base="https://downloads.rclone.org/v${RCLONE_VERSION}"
    tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
    say "downloading rclone v$RCLONE_VERSION ($arch)"
    curl -fsSL -o "$tmp/$zip" "$base/$zip" || die "cannot download $base/$zip"
    curl -fsSL -o "$tmp/SHA256SUMS" "$base/SHA256SUMS" || die "cannot download $base/SHA256SUMS"
    want="$(grep " $zip\$" "$tmp/SHA256SUMS" | awk '{print $1}')"
    [[ -n $want && "$(sha256sum "$tmp/$zip" | awk '{print $1}')" == "$want" ]] || die "rclone checksum mismatch — refusing"
    unzip -q "$tmp/$zip" -d "$tmp"
    install -d -m 0755 "$PREFIX/bin"
    install -m 0755 "$tmp/${zip%.zip}/rclone" "$PREFIX/bin/rclone"
    say "rclone $("$PREFIX/bin/rclone" version | head -1) installed in $PREFIX/bin (checksum verified)"
fi

# ---------------------------------------------------------------------------
#  Service account. Fresh installs run as an unprivileged `bucketool` user; an
#  existing root install keeps root until --user says otherwise (its backups are
#  root-owned and would become unwritable).
# ---------------------------------------------------------------------------
DROPIN_USER=""
if [[ $EUID -ne 0 ]]; then
    say "not root: skipping the service account and permissions (re-run with sudo for a system install)"
else
    if [[ -z $RUN_USER ]]; then
        if [[ -n $OLD ]] && ! id bucketool >/dev/null 2>&1 \
           && ! grep -qs '^User=' /etc/systemd/system/bucketool-backup.service.d/10-install.conf; then
            RUN_USER=root
            say "existing install: services keep running as root (move to an unprivileged account with: --user bucketool --chown)"
        elif grep -qs '^User=' /etc/systemd/system/bucketool-backup.service.d/10-install.conf; then
            RUN_USER="$(sed -n 's/^User=//p' /etc/systemd/system/bucketool-backup.service.d/10-install.conf | head -1)"
        else
            RUN_USER=bucketool
        fi
    fi
    # where the config says it writes
    CFG_VARS="$("$PREFIX/bucketool.sh" _py defaults "$CONF/bucketool.yml" X_ 2>/dev/null \
                | grep -E "^X_(BACKUP_DIR|LOG_FILE|AUDIT_LOG)=" || true)"
    MET_VARS="$("$PREFIX/bucketool.sh" _py section "$CONF/bucketool.yml" metrics M_ 2>/dev/null | grep -E '^M_TEXTFILE_DIR=' || true)"
    X_BACKUP_DIR=/backup/s3; X_LOG_FILE=""; X_AUDIT_LOG=""; M_TEXTFILE_DIR=""
    eval "$CFG_VARS"; eval "$MET_VARS"
    if [[ $RUN_USER != root ]]; then
        if ! id "$RUN_USER" >/dev/null 2>&1; then
            useradd --system --user-group --home-dir /var/lib/bucketool --create-home \
                    --shell /usr/sbin/nologin --comment "bucketool backups" "$RUN_USER"
            say "created service account $RUN_USER"
        fi
        RUN_GROUP="$(id -gn "$RUN_USER")"
        # config readable by the service account, writable only by root
        chown root:"$RUN_GROUP" "$CONF" "$CONF/bucketool.yml" "$CONF/bucketool.env"
        chmod 0750 "$CONF"; chmod 0640 "$CONF/bucketool.yml" "$CONF/bucketool.env"
        install -d -o "$RUN_USER" -g "$RUN_GROUP" -m 0700 "$X_BACKUP_DIR"
        for d in .tmp .locks .cache reports; do      # created by the account, never by a root run
            [[ -d $X_BACKUP_DIR/$d ]] || install -d -o "$RUN_USER" -g "$RUN_GROUP" -m 0700 "$X_BACKUP_DIR/$d"
        done
        if [[ -n $(find "$X_BACKUP_DIR" -mindepth 1 -maxdepth 2 ! -user "$RUN_USER" -print -quit 2>/dev/null) ]]; then
            if $DO_CHOWN; then
                say "handing $X_BACKUP_DIR over to $RUN_USER (chown -R)"
                chown -R "$RUN_USER:$RUN_GROUP" "$X_BACKUP_DIR"
            else
                say "WARNING: $X_BACKUP_DIR holds files not owned by $RUN_USER — run: sudo chown -R $RUN_USER:$RUN_GROUP $X_BACKUP_DIR (or re-run with --chown)"
            fi
        fi
        install -d -o "$RUN_USER" -g "$RUN_GROUP" -m 0750 /var/log/bucketool
        if [[ -n $X_LOG_FILE && $(dirname "$X_LOG_FILE") == /var/log ]]; then
            say "WARNING: log_file $X_LOG_FILE is not writable by $RUN_USER — use /var/log/bucketool/bucketool.log"
        elif [[ -n $X_LOG_FILE && ! -d $(dirname "$X_LOG_FILE") ]]; then
            install -d -o "$RUN_USER" -g "$RUN_GROUP" -m 0750 "$(dirname "$X_LOG_FILE")"
        fi
        if [[ -n $M_TEXTFILE_DIR ]]; then
            install -d -m 0755 "$M_TEXTFILE_DIR"
            setfacl -m "u:$RUN_USER:rwx" "$M_TEXTFILE_DIR" 2>/dev/null \
                || say "give $RUN_USER write access to $M_TEXTFILE_DIR (metrics)"
        fi
        if ! [[ -x $PREFIX/bin/rclone ]] && ! command -v rclone >/dev/null && ! command -v aws >/dev/null; then
            if $DOCKER_GROUP; then
                usermod -aG docker "$RUN_USER" && say "added $RUN_USER to the docker group (root-equivalent access to this host)"
            else
                say "WARNING: $RUN_USER has no native rclone/aws-cli and no docker access — re-run with --with-rclone (recommended) or --docker-group"
            fi
        fi
    else
        RUN_GROUP=root
    fi
    # The audit log is append-only: the service can add to it, nobody can rewrite it without root.
    if [[ -n $X_AUDIT_LOG ]]; then
        adir="$(dirname "$X_AUDIT_LOG")"
        case "$adir" in
            /|/etc|/var|/var/log|/tmp|/usr|/opt|/home|/root)
                die "audit_log must live in a directory of its own (e.g. /var/log/bucketool-audit/), not $adir" ;;
        esac
        [[ -d $adir ]] || install -d -m 0750 -g "$RUN_GROUP" "$adir"
        if [[ ! -e $X_AUDIT_LOG ]]; then
            install -m 0660 -o root -g "$RUN_GROUP" /dev/null "$X_AUDIT_LOG"
        fi
        if lsattr -d "$X_AUDIT_LOG" 2>/dev/null | awk '{exit ($1 ~ /a/) ? 0 : 1}'; then
            say "audit log $X_AUDIT_LOG is append-only"
        elif chattr +a "$X_AUDIT_LOG" 2>/dev/null; then say "audit log $X_AUDIT_LOG is now append-only (chattr +a)"
        else say "audit log $X_AUDIT_LOG: this filesystem has no append-only flag; ship it to your log system"; fi
    fi
    DROPIN_USER="$RUN_USER"
fi

# the writable paths of the units follow the config, so they never drift from it
# ('-' = optional: a path that does not exist yet does not stop the unit)
unit_rw_paths() {
    local rw="$X_BACKUP_DIR -/var/log/bucketool"
    [[ -n $X_LOG_FILE ]] && rw+=" -$(dirname "$X_LOG_FILE")"
    [[ -n $X_AUDIT_LOG ]] && rw+=" -$(dirname "$X_AUDIT_LOG")"
    [[ -n $M_TEXTFILE_DIR ]] && rw+=" -$M_TEXTFILE_DIR"
    printf '%s' "$rw"
}

if $WITH_SYSTEMD; then
    for u in bucketool-backup.service bucketool-backup.timer bucketool-verify.service bucketool-verify.timer; do
        install -m 0644 "$SRC/systemd/$u" "/etc/systemd/system/$u"
    done
    if [[ -n $DROPIN_USER ]]; then
        rw="$(unit_rw_paths)"
        for svc in bucketool-backup bucketool-verify; do
            install -d -m 0755 "/etc/systemd/system/$svc.service.d"
            printf '[Service]\nUser=%s\nGroup=%s\nReadWritePaths=\nReadWritePaths=%s\n' \
                "$DROPIN_USER" "$RUN_GROUP" "$rw" >"/etc/systemd/system/$svc.service.d/10-install.conf"
        done
        say "services run as $DROPIN_USER, may write: $rw"
    fi
    systemctl daemon-reload
    systemctl enable --now bucketool-backup.timer bucketool-verify.timer
    say "timers enabled — check: systemctl list-timers 'bucketool-*'"
fi

# The MCP unit is opt-in (--mcp). It is installed, never enabled, and never runs as root.
if $WITH_MCP; then
    [[ $EUID -eq 0 ]] || die "--mcp needs sudo: it installs the bucketool-mcp unit"
    if [[ $DROPIN_USER == root || -z $DROPIN_USER ]]; then
        die "refusing --mcp: the service account is root, and the MCP server must not run as root. Re-run with an unprivileged account: sudo ./install.sh --mcp --user bucketool --chown"
    fi
    install -m 0644 "$SRC/systemd/bucketool-mcp.service" /etc/systemd/system/bucketool-mcp.service
    install -d -m 0755 /etc/systemd/system/bucketool-mcp.service.d
    printf '[Service]\nUser=%s\nGroup=%s\nReadWritePaths=\nReadWritePaths=%s\n' \
        "$DROPIN_USER" "$RUN_GROUP" "$(unit_rw_paths)" >/etc/systemd/system/bucketool-mcp.service.d/10-install.conf
    systemctl daemon-reload
    say "MCP unit installed as $DROPIN_USER but NOT enabled: set mcp.enabled and the key first; then: systemctl enable --now bucketool-mcp"
fi

if [[ -n $OLD && $OLD != "$NEW" ]]; then say "updated bucketool v$OLD -> v$NEW"
elif [[ -n $OLD ]]; then say "reinstalled bucketool v$NEW"
else say "installed bucketool v$NEW"; fi
if $FRESH; then say "edit $CONF/bucketool.yml and $CONF/bucketool.env, then run:  bucketool test --deep"
else say "config left untouched. Check with:  bucketool test --deep"; fi
