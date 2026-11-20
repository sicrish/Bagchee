#!/bin/bash
# Fetch, decrypt and verify a Bagchee DB backup from R2, and optionally restore
# it into a THROWAWAY local database to prove it really restores.
#
# Run on a machine that holds the backup PRIVATE key (never the server).
#
# Usage:
#   restore-from-r2.sh [options]
#     --date YYYY-MM-DD   which night (default: latest in the bucket)
#     --file PATH         use an already-downloaded .dump.gpg (e.g. from the R2 dashboard)
#     --via-ssh HOST      download through a server that has rclone set up (e.g. bagchee-vps)
#     --restore-db NAME   restore into local DB NAME (must start with restoretest_), print
#                         row counts, then drop it (add --keep to keep DB + decrypted dump)
#     --out PATH          keep the decrypted .dump at PATH (for a real disaster restore)
#
# Without --file/--via-ssh it uses local rclone with remote $RCLONE_REMOTE.
set -euo pipefail
umask 077

RCLONE_REMOTE=${RCLONE_REMOTE:-r2:bagchee-backups}
MIN_TABLES=${MIN_TABLES:-50}
DATE= FILE= VIA= DB= OUT= KEEP=

while [ $# -gt 0 ]; do
    case "$1" in
        --date) DATE=$2; shift 2 ;;
        --file) FILE=$2; shift 2 ;;
        --via-ssh) VIA=$2; shift 2 ;;
        --restore-db) DB=$2; shift 2 ;;
        --out) OUT=$2; shift 2 ;;
        --keep) KEEP=1; shift ;;
        -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done

if [ -n "$DB" ] && [[ "$DB" != restoretest_* ]]; then
    echo "refusing: --restore-db name must start with restoretest_ (got '$DB')" >&2
    exit 2
fi

TMP=$(mktemp -d)
cleanup() {
    local rc=$?
    if [ -z "$KEEP" ]; then rm -rf "$TMP"; else echo "kept: $TMP"; fi
    [ "$rc" -eq 0 ] || echo "RESTORE CHECK FAILED (exit $rc)" >&2
    return "$rc"
}
trap cleanup EXIT

rcl() { if [ -n "$VIA" ]; then ssh "$VIA" rclone "$@"; else rclone "$@"; fi; }

# 1. Get the encrypted file.
if [ -n "$FILE" ]; then
    cp "$FILE" "$TMP/db.gpg"
    SRC=$FILE
else
    if [ -n "$DATE" ]; then
        OBJ="db/${DATE:0:4}/${DATE:5:2}/bagcheedb_$DATE.dump.gpg"
    else
        LIST=$(rcl lsf -R --files-only "$RCLONE_REMOTE/db") \
            || { echo "could not list $RCLONE_REMOTE/db (rclone config / network?)" >&2; exit 1; }
        LATEST=$(printf '%s\n' "$LIST" | grep '\.dump\.gpg$' | sort | tail -1 || true)
        [ -n "$LATEST" ] || { echo "no backups found in $RCLONE_REMOTE/db" >&2; exit 1; }
        OBJ="db/$LATEST"
    fi
    rcl cat "$RCLONE_REMOTE/$OBJ" > "$TMP/db.gpg"
    SRC="$RCLONE_REMOTE/$OBJ"
fi
echo "source:     $SRC ($(wc -c < "$TMP/db.gpg" | tr -d ' ') bytes encrypted)"

# 2. Decrypt (gpg asks for the key passphrase).
gpg --quiet --decrypt --output "$TMP/db.dump" "$TMP/db.gpg"
rm -f "$TMP/db.gpg"

# 3. Verify the archive is complete.
TABLES=$(pg_restore --list "$TMP/db.dump" | grep -cE ' TABLE [a-z_]+ ' || true)
echo "decrypted:  $(wc -c < "$TMP/db.dump" | tr -d ' ') bytes, $TABLES tables"
[ "$TABLES" -ge "$MIN_TABLES" ] || { echo "FAIL: expected at least $MIN_TABLES tables" >&2; exit 1; }

if [ -n "$OUT" ]; then
    cp "$TMP/db.dump" "$OUT"
    echo "saved:      $OUT  (contains customer data: delete when done)"
fi

# 4. Optional full restore into a throwaway DB.
if [ -n "$DB" ]; then
    if psql -XtAc "select 1 from pg_database where datname='$DB'" postgres | grep -q 1; then
        echo "refusing: database $DB already exists" >&2
        exit 1
    fi
    createdb "$DB"
    [ -n "$KEEP" ] || trap 'rc=$?; dropdb --if-exists "$DB"; (exit $rc); cleanup' EXIT
    # Roles/grants from the server don't exist locally, so skip ownership/ACLs.
    pg_restore --no-owner --no-acl --exit-on-error -d "$DB" "$TMP/db.dump"
    echo "restored:   $DB"
    psql -X "$DB" -c "
        select 'users' as table_name, count(*) from users
        union all select 'orders', count(*) from orders
        union all select 'products', count(*) from products
        union all select 'tables in public', count(*) from information_schema.tables
            where table_schema = 'public' and table_type = 'BASE TABLE';"
    psql -XtAc "select 'newest order: ' || max(created_at) from orders" "$DB"
    if [ -n "$KEEP" ]; then echo "kept DB:    $DB (dropdb $DB when done)"; fi
fi

echo "RESTORE CHECK PASSED"
