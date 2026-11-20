#!/bin/bash
# Bagchee off-site backup.
#
# Takes tonight's DB dump (made by /opt/bagchee/backup.sh at 02:00) plus
# api/.env, checks the dump is complete, encrypts both to a PUBLIC key and
# uploads them to the client's Cloudflare R2 bucket.
#
#  - The private key is never on this server, so even someone with root here
#    cannot read past backups.
#  - Object names are dated and never overwritten; the bucket's lock rule stops
#    the upload key from deleting recent backups; a lifecycle rule expires old ones.
#  - Exits non-zero on any problem and, if HC_URL is set, pings a
#    dead-man's-switch so a silent failure still raises an alert.
#
# Config: /opt/bagchee/offsite-backup.conf (see offsite-backup.conf.example)
# Setup / restore: ops/offsite-backup/README.md
set -euo pipefail
umask 077

CONF=${OFFSITE_CONF:-/opt/bagchee/offsite-backup.conf}
# shellcheck source=/dev/null
source "$CONF"
: "${GPG_RECIPIENT:?GPG_RECIPIENT must be set in $CONF}"
: "${RCLONE_REMOTE:?RCLONE_REMOTE must be set in $CONF}"
BACKUP_DIR=${BACKUP_DIR:-/opt/bagchee/backups}
ENV_FILE=${ENV_FILE:-/opt/bagchee/api/.env}
RCLONE=${RCLONE:-rclone}
MIN_DUMP_BYTES=${MIN_DUMP_BYTES:-20000000} # nightly dump is ~72 MB; much smaller = broken
MIN_TABLES=${MIN_TABLES:-50}               # the schema has 68 tables
HC_URL=${HC_URL:-}

DATE=${BACKUP_DATE:-$(date +%F)}
YM="${DATE:0:4}/${DATE:5:2}"
DUMP="$BACKUP_DIR/bagcheedb_$DATE.dump"
DB_OBJ="db/$YM/bagcheedb_$DATE.dump.gpg"
ENV_OBJ="env/$YM/api-env_$DATE.tar.gpg"

log()  { echo "$(date '+%F %T') $*"; }
ping() { if [ -n "$HC_URL" ]; then curl -fsS -m 10 --retry 3 -o /dev/null "$HC_URL${1:+/$1}" || true; fi; }
REASON_LOGGED=
fail() { log "FAILED: $*"; REASON_LOGGED=1; exit 1; }

# Any exit (explicit fail, or set -e on an unexpected error anywhere, including
# inside functions) cleans up and, if non-zero, logs + sends the failure ping.
WORK=
finish() {
    local rc=$?
    [ -n "$WORK" ] && rm -rf "$WORK"
    if [ "$rc" -ne 0 ]; then
        [ -n "$REASON_LOGGED" ] || log "FAILED: unexpected error (exit $rc)"
        ping fail
    fi
}
trap finish EXIT
WORK=$(mktemp -d "$BACKUP_DIR/.offsite.XXXXXX")

# upload <local file> <object path>: never overwrites; verifies the stored size.
upload() {
    local existing
    existing=$("$RCLONE" lsf "$RCLONE_REMOTE/$2" 2>/dev/null || true)
    if [ -n "$existing" ]; then
        log "already in R2, not overwriting: $2"
        return 0
    fi
    "$RCLONE" copyto --s3-no-check-bucket "$1" "$RCLONE_REMOTE/$2"
    local local_size remote_size
    local_size=$(wc -c < "$1" | tr -d ' ')
    remote_size=$("$RCLONE" lsjson "$RCLONE_REMOTE/$2" \
        | python3 -c 'import json,sys; print(json.load(sys.stdin)[0]["Size"])')
    [ "$remote_size" = "$local_size" ] || fail "size mismatch for $2 (local $local_size, R2 $remote_size)"
    log "uploaded $2 ($local_size bytes)"
}

ping start

# 1. Never ship a broken dump: it must exist, be a sensible size and list all tables.
[ -s "$DUMP" ] || fail "no dump for $DATE at $DUMP (did backup.sh run?)"
bytes=$(wc -c < "$DUMP" | tr -d ' ')
[ "$bytes" -ge "$MIN_DUMP_BYTES" ] || fail "dump too small: $bytes bytes"
tables=$(pg_restore --list "$DUMP" 2>/dev/null | grep -cE ' TABLE [a-z_]+ ' || true)
[ "$tables" -ge "$MIN_TABLES" ] || fail "dump lists only $tables tables (unreadable or partial)"
[ -s "$ENV_FILE" ] || fail "missing $ENV_FILE"

# 2. Encrypt. pg_dump -Fc is already compressed, so gpg compression is skipped.
gpg --batch --yes --trust-model always --compress-algo none \
    --recipient "$GPG_RECIPIENT" --output "$WORK/db.gpg" --encrypt "$DUMP"
tar -C "$(dirname "$ENV_FILE")" -cf - "$(basename "$ENV_FILE")" \
    | gpg --batch --yes --trust-model always \
          --recipient "$GPG_RECIPIENT" --output "$WORK/env.gpg" --encrypt

# 3. Upload and verify.
upload "$WORK/db.gpg" "$DB_OBJ"
upload "$WORK/env.gpg" "$ENV_OBJ"

ping
log "OK $DATE: dump $bytes bytes, $tables tables + .env -> $RCLONE_REMOTE"
