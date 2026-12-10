#!/bin/bash
# ──────────────────────────────────────────────
# ePHEM Backup Script
# Dumps every database + the filestore, optionally encrypts the whole
# snapshot, and pings a monitoring URL on success.
#
# Configure in .env (all optional, but the first is STRONGLY recommended):
#
#   BACKUP_AGE_RECIPIENT=age1...
#       Encrypt each snapshot with age (sudo apt install -y age).
#       Generate a key pair on your ADMIN machine, not the server:
#           age-keygen -o ephem-backup-key.txt
#       Put the printed public "age1..." key here. Keep the private key
#       file in a vault, OFF the server — without it nobody can read the
#       backups, including whoever stores the off-site copies.
#       A post-quantum key (age1pq1..., one very long line) works the same
#       way but needs age 1.3 or later on this server, newer than Ubuntu's
#       package: README, Backups, "A post-quantum key". age-keygen makes
#       that kind by itself from age 1.4 on (a classic one there:
#       age-keygen -pq=false). This script tries the key before it dumps
#       anything and says so when age refuses it.
#
#   BACKUP_PING_URL=https://hc-ping.com/<uuid>
#       Pinged only after a fully successful backup (healthchecks.io,
#       Uptime Kuma, ...). The monitor alerts you when backups STOP
#       arriving — quiet failure is how backups are usually lost.
#
#   BACKUP_KEEP_DAYS=14
#       Local retention.
#
# Works in every mode setup.sh leaves a checkout in (EPHEM_MODE in .env):
# the database dump covers every database in the shared Postgres, and the
# filestore archive is read straight off the data volume(s), so it is
# complete whether Odoo is running or not and, in multi-instance developer
# mode, gathers every instance's volume into the one archive.
#
# BACKUP_DIR=/some/dir bash scripts/backup.sh   writes somewhere else
# (a test run, an external disk); retention then applies there.
#
# Restore an ENCRYPTED snapshot (needs the private key from your vault):
#   age -d -i ephem-backup-key.txt backups/TIMESTAMP.tar.age | tar -x
#   → yields the same DBNAME_TIMESTAMP.sql.gz / filestore_*.tar.gz files;
#   restore them as described in README → Backups.
# ──────────────────────────────────────────────
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BACKUP_DIR="${BACKUP_DIR:-$SCRIPT_DIR/backups}"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)

# Mode, compose files, data volumes: scripts/stack-lib.sh (env_get, compose,
# filestore_archive, DB_USER). Absolute paths, so cron can run this.
EPHEM_ROOT="$SCRIPT_DIR"
# shellcheck source=stack-lib.sh
source "$SCRIPT_DIR/scripts/stack-lib.sh"
stack_init || { echo "[$TIMESTAMP] FATAL: $STACK_ERROR" >&2; exit 1; }

AGE_RECIPIENT="$(env_get BACKUP_AGE_RECIPIENT)"
PING_URL="$(env_get BACKUP_PING_URL)"
RETENTION_DAYS="$(env_get BACKUP_KEEP_DAYS)"
RETENTION_DAYS="${RETENTION_DAYS:-14}"

# Dumps and archives are health data: created readable by the owner only (the
# plain staging folder, the dumps, the encrypted snapshot), and the default
# backups/ folder is closed to everyone else. A BACKUP_DIR chosen with the
# environment is somebody's own folder: its mode is left alone.
umask 077
mkdir -p "$BACKUP_DIR"
[ "$BACKUP_DIR" = "$SCRIPT_DIR/backups" ] && chmod 700 "$BACKUP_DIR"
echo "[$TIMESTAMP] Starting backup ($(ephem_mode_label)) into $BACKUP_DIR"

if [ -n "$AGE_RECIPIENT" ]; then
    # Before anything is dumped: does this server's age encrypt to that key?
    # (age missing, a key cut short when pasted, a post-quantum key and an
    # age too old for it.) Found only at the encryption step, the dumps of a
    # whole run were made for nothing, every night until somebody looked.
    if ! WHY="$(backup_key_problem "$AGE_RECIPIENT")"; then
        printf '%s\n' "$WHY" | sed "1s/^/[$TIMESTAMP] FATAL: /; 2,\$s/^/[$TIMESTAMP]        /" >&2
        exit 1
    fi
    AGE="$(age_bin)"
    # Stage plaintext in a hidden dir and remove it on EVERY exit path, so
    # a failed run can never strand unencrypted dumps on disk.
    DEST="$BACKUP_DIR/.staging_$TIMESTAMP"
    mkdir -p "$DEST"
    trap 'rm -rf "$DEST"' EXIT INT TERM
else
    echo "[$TIMESTAMP] WARNING: backups are NOT encrypted — set BACKUP_AGE_RECIPIENT in .env" >&2
    echo "[$TIMESTAMP]          (see the header of this script for how)." >&2
    DEST="$BACKUP_DIR"
fi

# Get list of all Odoo databases
# With the database on another server: the ones ePHEM's role owns, never a
# database of another system that server holds (db_list_where, stack-lib.sh).
DATABASES=$(db_exec psql -U "$DB_USER" -d postgres -t -A -c \
    "SELECT datname FROM pg_database WHERE $(db_list_where);" \
    </dev/null | tr -d '\r')

if [ -z "$DATABASES" ]; then
    echo "[$TIMESTAMP] No databases found to back up."
    exit 1
fi

# A database name ends up here in a file name and as an argument of pg_dump.
# Odoo and manage.sh only make names of letters, digits, . _ and - (an older
# menu also left a comma). Any other name was made behind their back: by hand,
# or by something that took the application over, whose database role may
# create databases. A name such as ../../x would write its dump outside
# backups/, and one such as --version would be read by pg_dump as an option
# and stop the run before the filestore is saved. Such a database is not
# dumped; the run goes on with every other one and ends as failed, so the
# monitor is not pinged and somebody looks.
safe_db_name() { printf '%s' "$1" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._,-]*$'; }

# Backup each database (pipefail makes a failed pg_dump abort the run)
SKIPPED=()
while IFS= read -r DB; do
    [ -n "$DB" ] || continue
    if ! safe_db_name "$DB"; then
        echo "[$TIMESTAMP] ERROR: NOT backed up, its name is not one Odoo makes: '$DB'" >&2
        SKIPPED+=("$DB")
        continue
    fi
    echo "[$TIMESTAMP] Backing up database: $DB"
    # </dev/null: the list of names is this loop's input, pg_dump must not read it.
    db_exec pg_dump -U "$DB_USER" -d "$DB" </dev/null | gzip > "$DEST/${DB}_${TIMESTAMP}.sql.gz"
    echo "[$TIMESTAMP] Done: $DB"
done <<< "$DATABASES"

# Backup filestore (attachments / uploaded documents), read off the data
# volume(s) by scripts/stack-lib.sh's filestore_archive: one directory per
# database at the top level, every instance's volume in multi-instance
# developer mode. tar exit 1 means "file changed while reading", routine on
# a live system, not a failure. Exit 3 means there is no filestore yet.
# Anything else is a real error and must abort instead of being swallowed.
echo "[$TIMESTAMP] Backing up filestore..."
rc=0
filestore_archive > "$DEST/filestore_${TIMESTAMP}.tar.gz" || rc=$?
if [ "$rc" -eq 3 ]; then
    rm -f "$DEST/filestore_${TIMESTAMP}.tar.gz"
    echo "[$TIMESTAMP] Note: no filestore directory yet, skipping"
elif [ "$rc" -gt 1 ]; then
    echo "[$TIMESTAMP] FATAL: filestore backup failed (exit $rc)" >&2
    exit "$rc"
else
    [ "$rc" -eq 1 ] && echo "[$TIMESTAMP] Note: files changed while archiving (normal on a live system)"
    echo "[$TIMESTAMP] Done: filestore ($(du -h "$DEST/filestore_${TIMESTAMP}.tar.gz" | cut -f1))"
fi

# Config needed to rebuild this server. Bundled only into ENCRYPTED
# snapshots, because .env and odoo.conf contain passwords.
if [ -n "$AGE_RECIPIENT" ]; then
    CONF_FILES=()
    # db-client/ca.crt: with the database on another server, the certificate
    # authority this server checks that one against.
    for f in .env odoo.conf odoo-*.conf docker-compose.yml docker-compose.override.yml \
             docker-compose.dev-multi.yml .dev-instances nginx/active.conf nginx/default.conf \
             db-client/ca.crt; do
        [ -f "$SCRIPT_DIR/$f" ] && CONF_FILES+=("$f")
    done
    tar -czf "$DEST/config_${TIMESTAMP}.tar.gz" -C "$SCRIPT_DIR" "${CONF_FILES[@]}"
    echo "[$TIMESTAMP] Done: config"

    # Encrypt the snapshot. Written to a .partial name first so an
    # interrupted run never leaves a truncated file that looks valid.
    OUT="$BACKUP_DIR/${TIMESTAMP}.tar.age"
    tar -C "$DEST" -cf - . | "$AGE" -r "$AGE_RECIPIENT" -o "${OUT}.partial"
    mv "${OUT}.partial" "$OUT"
    chmod 600 "$OUT"
    rm -rf "$DEST"
    trap - EXIT INT TERM
    echo "[$TIMESTAMP] Encrypted snapshot: $OUT ($(du -h "$OUT" | cut -f1))"

    # ── Copy OFF-SITE (strongly recommended — a backup on the same disk
    # ── dies with the server). Example, with rclone configured:
    # rclone copy "$OUT" remote:ephem-backups/$(hostname)/
fi

# Clean old backups (encrypted snapshots, legacy plain files, stray
# staging dirs and .partial files from killed runs)
echo "[$TIMESTAMP] Removing backups older than $RETENTION_DAYS days..."
find "$BACKUP_DIR" -maxdepth 1 -type f \
    \( -name '*.gz' -o -name '*.age' -o -name '*.age.partial' \) \
    -mtime +"$RETENTION_DAYS" -delete
find "$BACKUP_DIR" -maxdepth 1 -type d -name '.staging_*' -mtime +1 -exec rm -rf {} +

ls -lh "$BACKUP_DIR"/*"${TIMESTAMP}"* 2>/dev/null || true

# Every other database and the filestore are saved above. The run still
# counts as failed: no ping, so the monitor raises the alarm.
if [ "${#SKIPPED[@]}" -gt 0 ]; then
    echo "[$TIMESTAMP] FAILED: ${#SKIPPED[@]} database(s) were NOT backed up because of their name:" >&2
    for DB in "${SKIPPED[@]}"; do
        echo "[$TIMESTAMP]            '$DB'" >&2
    done
    echo "[$TIMESTAMP]         Neither Odoo nor manage.sh makes such a name. Find out who did before" >&2
    echo "[$TIMESTAMP]         anything else:  docker compose exec db psql -U $DB_USER -d postgres -c '\\l'" >&2
    exit 1
fi
# With the database on another server and its certificate checked: an
# expired certificate stops Odoo altogether. This run talks to that server
# every night, so it is where the warning is sure to be written.
db_cert_refresh
while IFS= read -r line; do
    if [ -n "$line" ]; then echo "[$TIMESTAMP] WARNING: $line" >&2; fi
done < <(db_cert_warning)
# The same for an HTTPS certificate the organisation brought itself
# (scripts/own-cert.sh): nobody renews that one but its owner. Read from a
# small file next to the nginx config; no container is asked.
if [ -s "$SCRIPT_DIR/nginx/own-certs.tsv" ]; then
    # shellcheck source=nginx-lib.sh
    source "$SCRIPT_DIR/scripts/nginx-lib.sh"
    while IFS= read -r line; do
        if [ -n "$line" ]; then echo "[$TIMESTAMP] WARNING: $line" >&2; fi
    done < <(own_cert_warning)
fi
echo "[$TIMESTAMP] Backup complete."

# Tell the monitor we succeeded (only reached if everything above passed)
if [ -n "$PING_URL" ]; then
    curl -fsS -m 10 --retry 3 "$PING_URL" >/dev/null \
        || echo "[$TIMESTAMP] WARN: could not reach BACKUP_PING_URL" >&2
fi
