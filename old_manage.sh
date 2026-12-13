#!/bin/bash
# ──────────────────────────────────────────────
# ePHEM Menu, the old numbered one. The menu people use is manage.sh; this
# file stays for two reasons. manage.sh is navigation only: restore, delete,
# clone, nginx, certificates and snapshots are the functions of this file,
# which it loads (everything above the "Menu loop" line), so this file has
# to stay next to it. And the numbered menu itself still opens, for anyone
# who knows it by heart: bash old_manage.sh
#
# Day-to-day management of an installed checkout, in whatever mode setup.sh
# left it (EPHEM_MODE in .env, see scripts/stack-lib.sh):
#
#   server            production menu: tenants, SSL, updates, backups, health
#   demo, dev         developer menu: addons, restart + logs, modules, doctor
#   dev-multi         the developer menu per instance (odca1, odca2, ...)
#
# Addons: every Odoo mounts one parent folder (addons/, or odcaN/) holding
# one subfolder per source: the ePHEM clone (ePHEM-core) and any repository
# added from the Addons item, each with its own remote and access key.
#
#     bash old_manage.sh          # dev-multi: the instance used last time
#     bash old_manage.sh 2        # dev-multi: pin odca2 (remembered in .env)
#
# Everything here wraps the scripts/ tools and docker compose. Each menu item
# prints the commands it runs, so this doubles as a cheat sheet.
# ──────────────────────────────────────────────
set -uo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

if [ ! -f .env ] || [ ! -f docker-compose.yml ]; then
    echo -e "${RED}✗${NC} Run this from the ephem-deploy directory of an installed checkout"
    echo "  (.env not found: run 'bash setup.sh' first)."
    exit 1
fi

# Shared helpers:
#   scripts/stack-lib.sh   mode, compose files, instances, filestore routing
#   scripts/nginx-lib.sh   nginx + Let's Encrypt (active_domains, ssl_is_configured, cert_*)
for _lib in scripts/stack-lib.sh scripts/nginx-lib.sh; do
    if [ ! -f "$_lib" ]; then
        echo -e "${RED}✗${NC} $_lib is missing: run 'git pull' here first."
        exit 1
    fi
done
EPHEM_ROOT="$SCRIPT_DIR"
# shellcheck source=scripts/stack-lib.sh
source scripts/stack-lib.sh
# shellcheck source=scripts/nginx-lib.sh
source scripts/nginx-lib.sh

# Mode and, in dev-multi, the instance to act on. A wrong instance name is a
# hard stop: acting on the wrong odcaN by accident is what this menu exists
# to prevent.
if ! stack_init "${1:-}"; then
    if [ "$EPHEM_MODE" = dev-multi ] && [ ! -f docker-compose.dev-multi.yml ] && [ "${#INSTANCES[@]}" -gt 0 ]; then
        echo -e "${YELLOW}!${NC} $STACK_ERROR"
        read -r -p "  Regenerate it now (data is kept)? [Y/n]: " R
        [[ "${R:-Y}" =~ ^[Nn]$ ]] && exit 1
        bash scripts/dev-instances.sh up "${INSTANCES[@]}" || exit 1
        stack_init "${1:-}" || { echo -e "${RED}✗${NC} $STACK_ERROR"; exit 1; }
    else
        echo -e "${RED}✗${NC} $STACK_ERROR"
        exit 1
    fi
fi

# Installs that predate EPHEM_MODE: the mode was read off the files on disk.
# Record it, so every tool agrees from now on.
if [ "$EPHEM_MODE_SOURCE" = detected ]; then
    echo -e "${YELLOW}!${NC} EPHEM_MODE is not set in .env. From the files here this is: ${BOLD}$(ephem_mode_label)${NC}"
    read -r -p "  Record EPHEM_MODE=$EPHEM_MODE in .env? [Y/n]: " R
    if [[ ! "${R:-Y}" =~ ^[Nn]$ ]]; then
        ephem_mode_save "$EPHEM_MODE"
        echo -e "  ${GREEN}✓${NC} EPHEM_MODE=$EPHEM_MODE saved. Wrong? Edit .env, or re-run bash setup.sh."
    fi
fi
# OFFICE_CONVERTER written by hand as "off" would stop every compose command.
office_converter_normalize
# dev-multi: remember the instance for next time.
if [ "$EPHEM_MODE" = dev-multi ] && [ "$(env_get EPHEM_INSTANCE)" != "$EPHEM_INSTANCE" ]; then
    stack_pin_instance "$EPHEM_INSTANCE"
fi

# Layout from before addons/$CORE_NAME: the clone WAS the mounted folder.
# The Addons item (and bash setup.sh) moves it one level down.
if [ "$EPHEM_MODE" = dev-multi ]; then
    for _n in "${INSTANCES[@]}"; do
        addons_is_legacy "$EPHEM_ROOT/odca$_n" && \
            echo -e "${YELLOW}!${NC} odca$_n/ is still the ePHEM clone itself: menu 3 (Addons) moves it into odca$_n/$CORE_NAME/."
    done
elif { [ -d "$EPHEM_ROOT/custom-addons" ] && [ ! -d "$ADDONS_DIR/$CORE_NAME" ]; } || addons_is_legacy "$ADDONS_DIR"; then
    echo -e "${YELLOW}!${NC} The addons folder still has the old layout (custom-addons/ as the clone): the"
    echo "   Addons menu item moves it into addons/$CORE_NAME/, and so does bash setup.sh."
fi
unset _n

local_mode() { [ "$EPHEM_MODE" != server ]; }
# Where a few shared screens should send people, which differs by menu.
services_hint() { if local_mode; then echo "Stack menu, 6"; else echo "Advanced → 1"; fi; }
backup_item()   { if local_mode; then echo 10; else echo 7; fi; }

# Every menu takes b (back) and x (exit) besides its numbers; Enter alone is
# back as well. Sets CHOICE. x leaves the program from any depth.
ask_choice() {  # ask_choice "1-4" ["b, x"]
    local keys="${2:-b, x}"
    # EOF (stdin closed, a piped run) would otherwise spin the menu forever.
    read -r -p "  Choose [$1, $keys]: " CHOICE || { echo ""; echo "Bye. Re-open anytime:  bash old_manage.sh"; exit 0; }
    echo ""
    case "${CHOICE:-}" in
        x|X)    echo "Bye. Re-open anytime:  bash old_manage.sh"; exit 0 ;;
        b|B|"") CHOICE=b ;;
    esac
}
invalid_choice() { echo -e "  ${YELLOW}!${NC} Invalid choice."; }

# Wait until Odoo actually accepts connections on 8069 inside the container:
# the container is "running" seconds before the workers are ready. 8069 is
# the container port, always; the port people use is DIRECT_PORT (.env) or
# nginx. An xmlrpc_port changed in odoo.conf makes this wait run out.
wait_for_odoo() {  # wait_for_odoo [SECONDS]
    local secs="${1:-90}" i=0
    printf "  Waiting for Odoo (%s) to accept requests" "$ODOO_SVC"
    while [ "$i" -lt "$secs" ]; do
        if compose exec -T "$ODOO_SVC" python3 -c \
             "import socket,sys; s=socket.socket(); s.settimeout(2); sys.exit(s.connect_ex(('127.0.0.1',8069)))" \
             </dev/null >/dev/null 2>&1; then
            echo ""; echo -e "  ${GREEN}✓${NC} Odoo is answering (took ${i}s)"; return 0
        fi
        printf "."; sleep 2; i=$((i + 2))
    done
    echo ""
    echo -e "  ${YELLOW}!${NC} Still not answering after ${secs}s: check its log."
    local p; p=$(grep -E '^xmlrpc_port *=' "$ODOO_CONF" 2>/dev/null | head -1 | sed 's/.*= *//')
    if [ -n "$p" ] && [ "$p" != 8069 ]; then
        echo -e "  ${YELLOW}!${NC} $(basename "$ODOO_CONF") has xmlrpc_port = $p: Odoo is listening on $p inside the"
        echo "     container, where everything expects 8069 (health check, this wait, the published"
        echo "     port). Set it back to 8069; the port people use is DIRECT_PORT in .env"
        echo "     (bash setup.sh asks for it), applied with: docker compose up -d $ODOO_SVC"
    fi
    return 1
}

BACKUP_DIR="$SCRIPT_DIR/backups"

# Database names typed by the operator end up inside `rm -rf` paths and SQL
# identifiers. Accept only what Odoo itself accepts, so a name can never
# escape the filestore directory or close a quoted identifier.
valid_db_name() { printf '%s' "$1" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._-]*$'; }

# A database that already exists may also carry a comma: an earlier version of
# the Duplicate menu took "a,b,c" as ONE target name. Such a name is still safe
# in every path and identifier the delete and snapshot code builds, so it can
# be acted on; it can never be typed as a NEW name (valid_db_name above).
existing_db_name() { printf '%s' "$1" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._,-]*$'; }

# Choose an existing database by its number in the list or by name.
# Sets PICKED_DB; returns 1 when cancelled or not usable.
PICKED_DB=""
pick_db() {  # pick_db [PROMPT]
    local i=1 d N
    local -a dbs=()
    while IFS= read -r d; do [ -n "$d" ] && dbs+=("$d"); done < <(list_dbs)
    if [ "${#dbs[@]}" -eq 0 ]; then
        echo "  (no databases, or the database container is not running)"
    else
        for d in "${dbs[@]}"; do printf '  %2d) %s\n' "$i" "$d"; i=$((i + 1)); done
    fi
    read -r -p "  ${1:-Database} (number or name, empty to cancel): " N
    [ -z "${N:-}" ] && { echo "  Cancelled."; return 1; }
    if printf '%s' "$N" | grep -Eq '^[0-9]+$' && [ "$N" -ge 1 ] && [ "$N" -le "${#dbs[@]}" ]; then
        PICKED_DB="${dbs[$((N - 1))]}"
    else
        PICKED_DB="$N"
    fi
    if ! existing_db_name "$PICKED_DB"; then
        echo -e "  ${RED}✗${NC} '$PICKED_DB' is not a name this menu can act on (letters, digits, . _ - and ,)."
        return 1
    fi
    return 0
}

db_exists() {  # call valid_db_name or existing_db_name first
    [ "$(db_exec psql -U "$DB_USER" -d postgres -t -A -c \
        "SELECT 1 FROM pg_database WHERE datname = '$1';" \
        </dev/null 2>/dev/null | tr -d '\r')" = "1" ]
}

list_dbs_sized() {
    db_exec psql -U "$DB_USER" -d postgres -t -A -c \
        "SELECT datname || '  (' || pg_size_pretty(pg_database_size(datname)) || ')'
           FROM pg_database WHERE $(db_list_where)
          ORDER BY datname;" </dev/null 2>/dev/null | tr -d '\r'
}

# "dbname  (12M)", to read like the PostgreSQL listing above it. du prints
# the size first, so strip the path prefix only (a greedy .*/ eats the size).
# dev-multi: every instance's volume, tagged with the instance.
list_filestores() {
    local n
    if [ "$EPHEM_MODE" = dev-multi ]; then
        for n in "${INSTANCES[@]}"; do
            odoo_sh_on "odoo_$n" "du -sh $FILESTORE/* 2>/dev/null" 2>/dev/null | tr -d '\r' \
                | sed "s|^\([^[:space:]]*\)[[:space:]]*$FILESTORE/\(.*\)$|\2  (\1)  [odca$n]|"
        done
    else
        odoo_sh "du -sh $FILESTORE/* 2>/dev/null" 2>/dev/null | tr -d '\r' \
            | sed "s|^\([^[:space:]]*\)[[:space:]]*$FILESTORE/\(.*\)$|\2  (\1)|"
    fi
}

# ── Snapshots ─────────────────────────────────
# One snapshot = one folder under backups/, named <database>_<timestamp>,
# holding the database dump, the filestore archive and a manifest:
#
#     backups/ephem_2_20260822_004512/
#       ├── database.sql.gz
#       ├── filestore.tar.gz
#       └── manifest          (database=, created=, db_dump=, filestore=)
#
# Restore reads the database name from the manifest, never by splitting the
# folder name — "ephem_2_20260822_004512" cannot be cut back into name and
# timestamp reliably, because database names contain underscores too.
#
# scripts/backup.sh (menu item 7) is untouched and still writes its own
# whole-server snapshots as flat files here; its retention sweep only
# deletes files at the top level, so these folders are left alone.

manifest_get() { grep -m1 "^$2=" "$1/manifest" 2>/dev/null | cut -d'=' -f2-; }

# Snapshot one database + its filestore. Sets SNAPSHOT_DIR on success; on any
# failure the half-written folder is removed, because a partial snapshot in
# the restore list is worse than no snapshot at all.
snapshot_create() {  # snapshot_create DBNAME
    local DB="$1" TS DIR rc HAS_DB=no HAS_FS=no
    # dev-multi: the filestore lives on the instance's own volume, whichever
    # instance the menu is pinned to (fs_svc_for).
    local ODOO_SH_SVC; ODOO_SH_SVC=$(fs_svc_for "$DB")
    SNAPSHOT_DIR=""
    TS=$(date +%Y%m%d_%H%M%S)
    DIR="$BACKUP_DIR/${DB}_${TS}"

    if [ "$(db_state)" != "running" ]; then
        echo -e "  ${RED}✗${NC} $(db_down_text "$(services_hint)")"
        return 1
    fi
    # 700: a snapshot holds a database dump and its filestore.
    if ! mkdir -p -m 700 "$BACKUP_DIR" "$DIR"; then
        echo -e "  ${RED}✗${NC} Could not create $DIR"
        return 1
    fi
    echo -e "  ${CYAN}→${NC} Snapshot: backups/${DIR##*/}/"

    if db_exists "$DB"; then
        if ! db_exec pg_dump -U "$DB_USER" "$DB" </dev/null | gzip > "$DIR/database.sql.gz" \
           || ! gzip -t "$DIR/database.sql.gz" 2>/dev/null; then
            echo -e "  ${RED}✗${NC} pg_dump failed or produced a corrupt file — snapshot discarded."
            rm -rf "$DIR"
            return 1
        fi
        HAS_DB=yes
        echo -e "     ${GREEN}✓${NC} database.sql.gz    ($(du -h "$DIR/database.sql.gz" | cut -f1))"
    else
        echo -e "     ${YELLOW}!${NC} no database named '$DB' — filestore only"
    fi

    if odoo_sh "test -d $FILESTORE/$DB" >/dev/null 2>&1; then
        rc=0
        # tar exit 1 = "file changed while reading", routine on a live system.
        odoo_sh "tar -czf - -C $FILESTORE $DB" > "$DIR/filestore.tar.gz" 2>/dev/null || rc=$?
        if [ "$rc" -gt 1 ] || ! gzip -t "$DIR/filestore.tar.gz" 2>/dev/null; then
            echo -e "  ${RED}✗${NC} Filestore archive failed (tar exit $rc) — snapshot discarded."
            rm -rf "$DIR"
            return 1
        fi
        [ "$rc" -eq 1 ] && echo -e "     ${YELLOW}!${NC} files changed while archiving (normal on a live system)"
        HAS_FS=yes
        echo -e "     ${GREEN}✓${NC} filestore.tar.gz   ($(du -h "$DIR/filestore.tar.gz" | cut -f1))"
        [ "$EPHEM_MODE" = dev-multi ] && echo "       (read from the volume of instance $(svc_instance "$ODOO_SH_SVC"))"
    else
        echo -e "     ${YELLOW}!${NC} no filestore directory for '$DB' — database only"
    fi

    if [ "$HAS_DB" = no ] && [ "$HAS_FS" = no ]; then
        echo -e "  ${RED}✗${NC} Nothing to snapshot for '$DB' — no database, no filestore."
        rm -rf "$DIR"
        return 1
    fi

    { echo "database=$DB"
      echo "created=$(date '+%Y-%m-%d %H:%M:%S')"
      echo "db_dump=$HAS_DB"
      echo "filestore=$HAS_FS"
      echo "host=$(hostname)"
    } > "$DIR/manifest"

    SNAPSHOT_DIR="$DIR"
    echo -e "  ${GREEN}✓${NC} Saved: backups/${DIR##*/}  ($(du -sh "$DIR" | cut -f1))"
    snapshot_prune "$DB"
}

# Every snapshot folder, newest first. A folder with neither artifact is
# skipped: it cannot restore anything.
snapshot_list_all() {
    ls -1dt "$BACKUP_DIR"/*/ 2>/dev/null | while IFS= read -r d; do
        d="${d%/}"
        { [ -f "$d/database.sql.gz" ] || [ -f "$d/filestore.tar.gz" ]; } && printf '%s\n' "$d"
    done
}

# Capped at 100 for the menu — a server with a year of snapshots should not
# scroll a thousand lines past the operator before the prompt appears.
snapshot_list() { snapshot_list_all | head -100; }

# Keep the newest SNAPSHOT_KEEP snapshots OF ONE DATABASE and remove the rest.
# Per database, not per server: a global cap would make "back up every
# database" evict the other tenants' snapshots on every run.
#
# Only folders whose manifest names this database are ever removed — anything
# hand-made, or copied in from another server, has no manifest and is left
# alone. Deleting backups automatically is worth being fussy about.
snapshot_prune() {  # snapshot_prune DBNAME
    local DB="$1" keep i dropped=0
    local -a MINE=()
    keep=$(env_get SNAPSHOT_KEEP); keep="${keep:-10}"
    # Anything non-numeric or 0 turns pruning off.
    printf '%s' "$keep" | grep -Eq '^[0-9]+$' || return 0
    [ "$keep" -lt 1 ] && return 0

    local d
    while IFS= read -r d; do
        [ "$(manifest_get "$d" database)" = "$DB" ] && MINE+=("$d")
    done < <(snapshot_list_all)

    [ "${#MINE[@]}" -le "$keep" ] && return 0
    for ((i = keep; i < ${#MINE[@]}; i++)); do
        [ -f "${MINE[$i]}/manifest" ] || continue
        rm -rf "${MINE[$i]}" && dropped=$((dropped + 1))
    done
    # Never prune silently: a backup disappearing without a word is how people
    # discover their retention policy at the worst possible moment.
    [ "$dropped" -gt 0 ] && \
        echo -e "     ${CYAN}·${NC} pruned $dropped older snapshot(s) of '$DB' (keeping the newest $keep)"
    return 0
}

# Point the restore at something that is not one of our own snapshot folders:
# a folder copied off another server, or the flat files scripts/backup.sh
# writes. Sets RS_SQL / RS_TAR (either may be empty) and RS_DB as a suggested
# target name. Returns 1 when the path yields nothing usable.
resolve_external_path() {  # resolve_external_path PATH
    local P="$1" n
    RS_SQL=""; RS_TAR=""; RS_DB=""
    P="${P/#\~/$HOME}"
    P="${P%/}"

    if [ -d "$P" ]; then
        [ -f "$P/database.sql.gz" ] && RS_SQL="$P/database.sql.gz"
        [ -f "$P/filestore.tar.gz" ] && RS_TAR="$P/filestore.tar.gz"
        # Not our layout — take the only dump / only archive in the folder.
        # More than one and we cannot guess: ask for the file itself.
        if [ -z "$RS_SQL" ]; then
            n=$(ls -1 "$P"/*.sql.gz "$P"/*.sql 2>/dev/null | wc -l)
            if [ "$n" -eq 1 ]; then RS_SQL=$(ls -1 "$P"/*.sql.gz "$P"/*.sql 2>/dev/null)
            elif [ "$n" -gt 1 ]; then
                echo -e "  ${YELLOW}!${NC} Several dumps in that folder — point at one file instead:"
                ls -1 "$P"/*.sql.gz "$P"/*.sql 2>/dev/null | sed 's|^|    • |'
                return 1
            fi
        fi
        if [ -z "$RS_TAR" ]; then
            n=$(ls -1 "$P"/*.tar.gz "$P"/*.tgz "$P"/*.tar 2>/dev/null | wc -l)
            if [ "$n" -eq 1 ]; then RS_TAR=$(ls -1 "$P"/*.tar.gz "$P"/*.tgz "$P"/*.tar 2>/dev/null)
            elif [ "$n" -gt 1 ]; then
                echo -e "  ${YELLOW}!${NC} Several archives in that folder — none picked automatically:"
                ls -1 "$P"/*.tar.gz "$P"/*.tgz "$P"/*.tar 2>/dev/null | sed 's|^|    • |'
                read -r -p "  Filestore archive to use (empty for none): " RS_TAR
                RS_TAR="${RS_TAR/#\~/$HOME}"
                [ -n "$RS_TAR" ] && [ ! -f "$RS_TAR" ] && {
                    echo -e "  ${RED}✗${NC} No such file: $RS_TAR"; return 1; }
            fi
        fi
        RS_DB=$(manifest_get "$P" database)
    elif [ -f "$P" ]; then
        case "$P" in
            *.sql.gz|*.sql) RS_SQL="$P" ;;
            *.tar.gz|*.tgz|*.tar) RS_TAR="$P" ;;
            *) echo -e "  ${RED}✗${NC} Not a dump or archive: $P"; return 1 ;;
        esac
        # Offer to pair it with the other half.
        if [ -n "$RS_SQL" ]; then
            read -r -p "  Filestore archive to restore with it (empty for none): " RS_TAR
            RS_TAR="${RS_TAR/#\~/$HOME}"
            [ -n "$RS_TAR" ] && [ ! -f "$RS_TAR" ] && {
                echo -e "  ${RED}✗${NC} No such file: $RS_TAR"; return 1; }
        fi
    else
        echo -e "  ${RED}✗${NC} No such file or folder: $P"
        return 1
    fi

    if [ -z "$RS_SQL" ] && [ -z "$RS_TAR" ]; then
        echo -e "  ${RED}✗${NC} Nothing restorable found at: $P"
        return 1
    fi
    # Suggest a name: manifest, else the dump filename with a trailing
    # _YYYYMMDD_HHMMSS stripped off (that is how backup.sh names them).
    if [ -z "$RS_DB" ] && [ -n "$RS_SQL" ]; then
        RS_DB=$(basename "$RS_SQL"); RS_DB="${RS_DB%.gz}"; RS_DB="${RS_DB%.sql}"
        RS_DB=$(printf '%s' "$RS_DB" | sed -E 's/_[0-9]{8}_[0-9]{6}$//')
    fi
    [ "$RS_DB" = "database" ] && RS_DB=""
    return 0
}

# Everything this server can restore, one line per restorable database:
#
#     epoch|kind|database|created|size|sqlfile|tarfile
#
# kind: snap = our own snapshot folder
#       auto = the flat files scripts/backup.sh writes (menu item 7 / cron)
#       age  = an encrypted run; its contents stay unknown until decrypted
#
# The two kinds are listed together on purpose: "what can I restore" is one
# question, and an operator should not have to know which tool wrote a backup
# before they can find it.
# YYYYMMDD_HHMMSS -> epoch. Sorting on file mtime instead would put a backup
# COPIED onto this server today above one taken here last week, which is the
# opposite of what the printed date says.
ts_epoch() { date -d "${1:0:4}-${1:4:2}-${1:6:2} ${1:9:2}:${1:11:2}:${1:13:2}" +%s 2>/dev/null; }

restore_sources() {
    local d f base ts db epoch created size tar
    while IFS= read -r d; do
        [ -n "$d" ] || continue
        db=$(manifest_get "$d" database); [ -z "$db" ] && db="${d##*/}"
        created=$(manifest_get "$d" created)
        epoch=$(date -d "$created" +%s 2>/dev/null || true)
        [ -z "$epoch" ] && epoch=$(stat -c %Y "$d" 2>/dev/null || echo 0)
        [ -z "$created" ] && created=$(date -d "@$epoch" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)
        created="${created:0:16}"   # minutes: seconds would break the column
        size=$(du -sh "$d" 2>/dev/null | cut -f1)
        printf '%s|snap|%s|%s|%s|%s|%s\n' "$epoch" "$db" "$created" "$size" \
            "$([ -f "$d/database.sql.gz" ] && echo "$d/database.sql.gz")" \
            "$([ -f "$d/filestore.tar.gz" ] && echo "$d/filestore.tar.gz")"
    done < <(snapshot_list_all)

    # backup.sh names its dumps <database>_<YYYYMMDD>_<HHMMSS>.sql.gz and
    # writes ONE filestore_<same timestamp>.tar.gz for the whole run, holding
    # every database's attachments. Hand-made dumps without that exact suffix
    # are skipped here — paste their path instead.
    for f in "$BACKUP_DIR"/*_[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]_[0-9][0-9][0-9][0-9][0-9][0-9].sql.gz; do
        [ -f "$f" ] || continue
        base="${f##*/}"; base="${base%.sql.gz}"
        ts="${base: -15}"
        db="${base%_$ts}"
        [ -n "$db" ] || continue
        epoch=$(ts_epoch "$ts"); [ -z "$epoch" ] && epoch=$(stat -c %Y "$f" 2>/dev/null || echo 0)
        created="${ts:0:4}-${ts:4:2}-${ts:6:2} ${ts:9:2}:${ts:11:2}"
        size=$(du -h "$f" 2>/dev/null | cut -f1)
        tar="$BACKUP_DIR/filestore_${ts}.tar.gz"; [ -f "$tar" ] || tar=""
        printf '%s|auto|%s|%s|%s|%s|%s\n' "$epoch" "$db" "$created" "$size" "$f" "$tar"
    done

    for f in "$BACKUP_DIR"/*.tar.age; do
        [ -f "$f" ] || continue
        base="${f##*/}"; ts="${base%.tar.age}"
        epoch=$(ts_epoch "$ts"); [ -z "$epoch" ] && epoch=$(stat -c %Y "$f" 2>/dev/null || echo 0)
        created="${ts:0:4}-${ts:4:2}-${ts:6:2} ${ts:9:2}:${ts:11:2}"
        size=$(du -h "$f" 2>/dev/null | cut -f1)
        printf '%s|age|(encrypted)|%s|%s|%s|\n' "$epoch" "$created" "$size" "$f"
    done
}

# Decrypt one .tar.age run and let the operator pick a database out of it.
# Sets AGE_STAGE (the caller removes it — the unpacked files are plaintext
# health data), RS_SQL, RS_TAR, RS_DB.
age_unpack() {  # age_unpack AGEFILE
    local F="$1" KEY n i pick AGE why
    local -a DUMPS=()
    RS_SQL=""; RS_TAR=""; RS_DB=""; AGE_STAGE=""

    AGE="$(age_bin)"    # the newest one here: scripts/stack-lib.sh
    if [ -z "$AGE" ]; then
        echo -e "  ${RED}✗${NC} 'age' is not installed on this server — sudo apt install -y age"
        return 1
    fi
    echo "  This run is encrypted. Decrypting needs the PRIVATE key that was"
    echo "  generated with age-keygen and kept off this server."
    read -r -p "  Path to the key file (empty to cancel): " KEY
    [ -z "${KEY:-}" ] && { echo "  Cancelled."; return 1; }
    KEY="${KEY/#\~/$HOME}"
    if [ ! -f "$KEY" ]; then
        echo -e "  ${RED}✗${NC} No such key file: $KEY"
        return 1
    fi
    # A post-quantum key opens only with age 1.3 or later. Said here, in
    # words: an older age only reports a key file it cannot read.
    if grep -q '^AGE-SECRET-KEY-PQ-' "$KEY" 2>/dev/null && ! age_opens_pq "$AGE"; then
        echo -e "  ${RED}✗${NC} That key is a post-quantum one, and the age on this server ($(age_version "$AGE")) is too old to use it:"
        echo "     it needs age 1.3 or later (README, Backups, \"A post-quantum key\"). Nothing was changed."
        return 1
    fi

    AGE_STAGE="$BACKUP_DIR/.age_unpack_$$"
    mkdir -p "$AGE_STAGE" || return 1
    chmod 700 "$AGE_STAGE"
    echo -e "  ${CYAN}→${NC} Decrypting $(basename "$F")"
    if ! "$AGE" -d -i "$KEY" "$F" 2>"$AGE_STAGE/.age-says" | tar -x -C "$AGE_STAGE" 2>/dev/null; then
        why="$(age_reason "$(cat "$AGE_STAGE/.age-says" 2>/dev/null)")"
        rm -f "$AGE_STAGE/.age-says"
        echo -e "  ${RED}✗${NC} Decryption failed — wrong key, or the file is damaged."
        [ -n "$why" ] && echo "     age says: $why"
        return 1
    fi
    rm -f "$AGE_STAGE/.age-says"
    chmod -R go-rwx "$AGE_STAGE" 2>/dev/null

    while IFS= read -r n; do [ -n "$n" ] && DUMPS+=("$n"); done \
        < <(ls -1 "$AGE_STAGE"/*.sql.gz 2>/dev/null)
    if [ "${#DUMPS[@]}" -eq 0 ]; then
        echo -e "  ${RED}✗${NC} No database dumps inside that run."
        return 1
    fi
    echo -e "  ${GREEN}✓${NC} Decrypted. Databases in this run:"
    for i in "${!DUMPS[@]}"; do
        n=$(basename "${DUMPS[$i]}"); n="${n%.sql.gz}"; n="${n%_*_*}"
        printf "    %2d) %-28s (%s)\n" "$((i + 1))" "$n" "$(du -h "${DUMPS[$i]}" | cut -f1)"
    done
    [ -f "$AGE_STAGE"/config_*.tar.gz ] 2>/dev/null && \
        echo "     (the run also carries config_*.tar.gz — .env, odoo.conf, nginx;"
    [ -f "$AGE_STAGE"/config_*.tar.gz ] 2>/dev/null && \
        echo "      not restored here, copy it out by hand if you need it)"
    echo ""
    read -r -p "  Which database? [1-${#DUMPS[@]}] (empty to cancel): " pick
    if ! printf '%s' "${pick:-}" | grep -Eq '^[0-9]+$' \
       || [ "$pick" -lt 1 ] || [ "$pick" -gt "${#DUMPS[@]}" ]; then
        echo "  Cancelled."
        return 1
    fi
    RS_SQL="${DUMPS[$((pick - 1))]}"
    RS_DB=$(basename "$RS_SQL"); RS_DB="${RS_DB%.sql.gz}"; RS_DB="${RS_DB%_*_*}"
    RS_TAR=$(ls -1 "$AGE_STAGE"/filestore_*.tar.gz 2>/dev/null | head -1)
    return 0
}

# Restore into TARGET_DB. SQL_FILE and TAR_FILE may each be empty. The caller
# has already confirmed, and taken the operator through the three warnings if
# this overwrites anything.
snapshot_restore() {  # snapshot_restore SQL_FILE TAR_FILE SRC_NAME TARGET_DB
    local SQLF="$1" TARF="$2" SRC="$3" TGT="$4" LOG errs mods rc CAT dirs pick roles

    if [ "$(db_state)" != "running" ]; then
        echo -e "  ${RED}✗${NC} $(db_down_text "$(services_hint)")"
        return 1
    fi

    # ── database ──────────────────────────────────────────────────────
    if [ -n "$SQLF" ]; then
        if db_exists "$TGT"; then
            drop_database "$TGT" || return 1
        fi
        echo -e "  ${CYAN}→${NC} Creating database '$TGT'"
        # template0: the cluster's template1 may carry local additions that
        # would collide with objects in the dump.
        if ! db_exec psql -U "$DB_USER" -d postgres -c \
             "CREATE DATABASE \"$TGT\" WITH TEMPLATE template0 ENCODING 'UTF8';" </dev/null; then
            echo -e "  ${RED}✗${NC} Could not create '$TGT' — nothing was restored."
            return 1
        fi
        echo -e "  ${CYAN}→${NC} Loading $(basename "$SQLF") into '$TGT' (this can take a while)"
        CAT=cat; [ "${SQLF##*.}" = "gz" ] && CAT="gunzip -c"
        LOG=$(mktemp)
        rc=0
        $CAT "$SQLF" | db_exec psql -U "$DB_USER" -q -d "$TGT" >"$LOG" 2>&1 || rc=$?
        errs=$(restore_error_count "$LOG")
        # psql exits 0 on a dump that produced errors, so trust the data, not
        # the exit code: an Odoo database with no ir_module_module is broken.
        mods=$(db_exec psql -U "$DB_USER" -d "$TGT" -t -A -c \
               "SELECT count(*) FROM ir_module_module;" </dev/null 2>/dev/null | tr -d '\r')
        if ! printf '%s' "$mods" | grep -Eq '^[1-9][0-9]*$'; then
            echo -e "  ${RED}✗${NC} Restore failed — '$TGT' has no ir_module_module rows (psql exit $rc)."
            echo "     psql output kept at: $LOG"
            return 1
        fi
        roles=$(restore_foreign_roles "$LOG")
        if [ -n "$roles" ]; then
            echo -e "  ${CYAN}→${NC} The dump was made under another role name ($roles), which this database server"
            echo "     does not have: everything in it now belongs to $DB_USER, the role ePHEM uses here."
        fi
        if [ "${errs:-0}" -gt 0 ]; then
            echo -e "  ${YELLOW}!${NC} Loaded, but psql reported $errs error line(s): $LOG"
        else
            rm -f "$LOG"
        fi
        echo -e "  ${GREEN}✓${NC} Database '$TGT' restored ($mods modules)"
    else
        echo -e "  ${YELLOW}!${NC} No database dump in this restore — filestore only."
    fi

    # ── filestore ─────────────────────────────────────────────────────
    if [ -n "$TARF" ]; then
        local ODOO_SH_SVC; ODOO_SH_SVC=$(fs_svc_for "$TGT")
        [ "$EPHEM_MODE" = dev-multi ] && echo "  Filestore goes to the volume of instance $(svc_instance "$ODOO_SH_SVC")"
        echo -e "  ${CYAN}→${NC} Unpacking $(basename "$TARF")"
        # Unpack to a staging dir first. The archive is rooted at the SOURCE
        # database's name, so extracting straight into filestore/ would
        # overwrite that database's live attachments when the target name
        # differs — and backup.sh's archive holds EVERY database.
        local STAGE="$FS_PARENT/.restore_staging"
        odoo_sh "rm -rf $STAGE && mkdir -p $STAGE" >/dev/null 2>&1
        # Decompress on this side: tar cannot auto-detect compression on a
        # pipe (it has nothing to rewind), and hard-coding -z would reject a
        # plain .tar. Feeding it an uncompressed stream handles both.
        local TCAT=cat
        case "$TARF" in *.gz|*.tgz) TCAT="gunzip -c" ;; esac
        if ! $TCAT "$TARF" | odoo_pipe "tar -xf - -C $STAGE" >/dev/null 2>&1; then
            echo -e "  ${RED}✗${NC} Could not unpack the archive."
            odoo_sh "rm -rf $STAGE" >/dev/null 2>&1
            return 1
        fi
        # Which directory inside the archive is the filestore? Our snapshots
        # are rooted at the source database's name; scripts/backup.sh archives
        # the whole filestore, so it holds one directory per database.
        # Every candidate must be non-empty and a real directory — an empty
        # name would make "test -d $STAGE/" match the staging dir itself and
        # move the entire archive into place.
        dirs=$(odoo_sh "ls -1 $STAGE 2>/dev/null" | tr -d '\r' | grep . || true)
        pick=""
        if   [ -n "$SRC" ] && odoo_sh "test -d $STAGE/$SRC" >/dev/null 2>&1; then pick="$SRC"
        elif [ -n "$TGT" ] && odoo_sh "test -d $STAGE/$TGT" >/dev/null 2>&1; then pick="$TGT"
        elif [ "$(printf '%s\n' "$dirs" | grep -c .)" = "1" ] && valid_db_name "$dirs" \
             && odoo_sh "test -d $STAGE/$dirs" >/dev/null 2>&1; then pick="$dirs"
        fi
        if [ -z "$pick" ]; then
            echo "  This archive holds more than one filestore:"
            printf '%s\n' "$dirs" | sed 's/^/    • /'
            read -r -p "  Which one belongs to '$TGT'? (empty to skip the filestore): " pick
            if [ -z "$pick" ] || ! valid_db_name "$pick" \
               || ! odoo_sh "test -d $STAGE/$pick" >/dev/null 2>&1; then
                echo -e "  ${YELLOW}!${NC} Filestore skipped — attachments will be missing."
                odoo_sh "rm -rf $STAGE" >/dev/null 2>&1
                return 0
            fi
        fi
        odoo_sh "rm -rf $FILESTORE/$TGT && mkdir -p $FILESTORE && mv $STAGE/$pick $FILESTORE/$TGT && rm -rf $STAGE" \
            >/dev/null 2>&1
        if odoo_sh "test -d $FILESTORE/$TGT" >/dev/null 2>&1; then
            echo -e "  ${GREEN}✓${NC} Filestore restored  ($(filestore_size "$TGT"))"
        else
            echo -e "  ${RED}✗${NC} Filestore move failed — attachments will be missing."
            odoo_sh "rm -rf $STAGE" >/dev/null 2>&1
            return 1
        fi
    else
        echo -e "  ${YELLOW}!${NC} No filestore in this restore — attachments will be missing."
    fi
    return 0
}

db_size() {  # "" when the database does not exist
    db_exec psql -U "$DB_USER" -d postgres -t -A -c \
        "SELECT pg_size_pretty(pg_database_size('$1'));" </dev/null 2>/dev/null | tr -d '\r'
}
filestore_size() {  # "" when there is no filestore for this database
    local ODOO_SH_SVC; ODOO_SH_SVC=$(fs_svc_for "$1")
    odoo_sh "du -sh $FILESTORE/$1 2>/dev/null | cut -f1" 2>/dev/null | tr -d '\r'
}

# Three escalating gates before anything is destroyed: see what goes, prove
# you mean THIS database by typing its name, then commit. Each asks a
# different question on purpose — three identical prompts only train people
# to hit Enter three times, and the middle one is the real check: a name
# typed from memory is not something you fat-finger.
confirm_destructive() {  # confirm_destructive DBNAME db|filestore|both [delete|overwrite]
    local DB="$1" MODE="$2" ACT="${3:-delete}" C DBSZ FSSZ LAST VERB
    [ "$MODE" != "filestore" ] && DBSZ=$(db_size "$DB")
    [ "$MODE" != "db" ] && FSSZ=$(filestore_size "$DB")

    if [ -z "${DBSZ:-}" ] && [ -z "${FSSZ:-}" ]; then
        echo -e "  ${YELLOW}!${NC} Nothing there for '$DB' — no such database, and no filestore."
        return 1
    fi

    # ── 1 of 3: exactly what disappears ──────────────────────────────
    echo ""
    echo -e "  ${RED}${BOLD}⚠  WARNING 1 of 3 — what will be destroyed${NC}"
    [ -n "${DBSZ:-}" ] && echo -e "     • PostgreSQL database ${BOLD}$DB${NC}  ($DBSZ) — every record in it"
    [ -n "${FSSZ:-}" ] && echo -e "     • Filestore ${BOLD}$DB${NC}  ($FSSZ) — every attachment and uploaded document"
    [ "$MODE" != "db" ] && [ -z "${FSSZ:-}" ] && echo "     • (no filestore directory for '$DB')"
    echo ""
    echo "     Anyone using this tenant loses access the moment it goes."
    [ "$ACT" = overwrite ] && echo "     The snapshot you chose replaces it — the current contents are lost."
    read -r -p "  Continue? [y/N]: " C
    [[ "${C:-N}" =~ ^[Yy]$ ]] || { echo "  Cancelled."; return 1; }

    # ── 2 of 3: it is permanent, and how old the safety net is ───────
    echo ""
    echo -e "  ${RED}${BOLD}⚠  WARNING 2 of 3 — this is permanent${NC}"
    echo "     There is no undo and no recycle bin. The only way back is a"
    echo "     snapshot or a backup taken BEFORE this point."
    LAST=$(snapshot_list | head -1)
    if [ -n "$LAST" ]; then
        echo "     Newest snapshot on this server: ${LAST##*/} ($(manifest_get "$LAST" created))"
    else
        echo -e "     ${YELLOW}!${NC} No snapshot exists in backups/ at all."
    fi
    echo ""
    read -r -p "  Type the database name '$DB' to confirm: " C
    [ "$C" = "$DB" ] || { echo "  Cancelled."; return 1; }

    # ── 3 of 3: authority ────────────────────────────────────────────
    echo ""
    echo -e "  ${RED}${BOLD}⚠  WARNING 3 of 3 — last chance${NC}"
    VERB="Deleting"; [ "$ACT" = overwrite ] && VERB="Overwriting"
    case "$MODE" in
        db)        echo "     $VERB the database '$DB' now. Nothing has been changed yet." ;;
        filestore) echo "     $VERB the filestore of '$DB' now. Nothing has been changed yet." ;;
        both)      echo "     $VERB the database AND filestore of '$DB' now. Nothing has been changed yet." ;;
    esac
    echo "     Nothing else is asked after this."
    echo ""
    read -r -p "  Type y to go ahead, anything else to walk away: " C
    [[ "${C:-N}" =~ ^[Yy]$ ]] || { echo "  Cancelled."; return 1; }
}

drop_database() {  # drop_database DBNAME
    echo -e "  ${CYAN}→${NC} Disconnecting sessions, then DROP DATABASE \"$1\""
    db_exec psql -U "$DB_USER" -d postgres -c \
        "SELECT pg_terminate_backend(pid) FROM pg_stat_activity
          WHERE datname = '$1' AND pid <> pg_backend_pid();" </dev/null >/dev/null 2>&1
    if db_exec psql -U "$DB_USER" -d postgres -c "DROP DATABASE \"$1\";" </dev/null; then
        echo -e "  ${GREEN}✓${NC} Database '$1' dropped."
        return 0
    fi
    echo -e "  ${RED}✗${NC} Drop failed — see the output above."
    return 1
}

delete_filestore() {  # delete_filestore DBNAME
    local ODOO_SH_SVC; ODOO_SH_SVC=$(fs_svc_for "$1")
    if ! odoo_sh "test -d $FILESTORE/$1" >/dev/null 2>&1; then
        echo -e "  ${YELLOW}!${NC} No filestore directory for '$1' — nothing to delete."
        return 0
    fi
    echo -e "  ${CYAN}→${NC} rm -rf filestore/$1"
    if odoo_sh "rm -rf $FILESTORE/$1" >/dev/null 2>&1; then
        echo -e "  ${GREEN}✓${NC} Filestore for '$1' deleted."
        return 0
    fi
    echo -e "  ${RED}✗${NC} Could not delete the filestore."
    return 1
}

# ── 1) Status & health ────────────────────────
menu_status() {
    echo -e "${CYAN}${BOLD}Status & health${NC}"
    echo ""
    compose ps
    echo ""
    echo -e "${BOLD}Databases:${NC}"
    local dbs; dbs=$(list_dbs)
    if [ -n "$dbs" ]; then echo "$dbs" | sed 's/^/  • /'; else echo "  (none, or database not running)"; fi
    echo ""
    echo -e "${BOLD}App image:${NC}  borrs/ephem:$(env_get EPHEM_IMAGE_TAG | grep . || echo 'latest  (! unpinned — set EPHEM_IMAGE_TAG in .env on production)'), $(running_image_text)"
    if office_converter_on; then
        echo -e "${BOLD}Office image:${NC} borrs/ephem-office:$(env_get EPHEM_OFFICE_TAG | grep . || env_get EPHEM_IMAGE_TAG | grep . || echo latest)"
    else
        echo -e "${BOLD}Office image:${NC} not installed (OFFICE_CONVERTER=0, Advanced → Document converter)"
    fi
    echo -e "${BOLD}Addons ($ADDONS_NAME/):${NC}"
    sources_table "$ADDONS_DIR"
    echo -e "${BOLD}Disk:${NC}"
    df -h / | tail -1 | awk '{printf "  root: %s used of %s (%s)\n", $3, $2, $5}'
    echo ""
    echo -e "${BOLD}SSL certificate:${NC}"
    if [ "$(server_access)" = direct ]; then
        echo "  none: Odoo is reached directly on port $(direct_port), no nginx (SERVER_ACCESS=direct)"
    elif [ "$(server_access)" = proxy ]; then
        echo "  on $(proxy_where), which serves https://$(env_get PROXY_DOMAIN)"
        echo "  Its config, for nginx: $(proxy_conf_path "$(env_get PROXY_DOMAIN)")"
        echo "  and for Apache:        $(proxy_conf_path_apache "$(env_get PROXY_DOMAIN)")"
        bash "$SCRIPT_DIR/scripts/proxy-firewall.sh" check || true
    elif ssl_is_configured; then
        certs_refresh
        local lin
        for lin in $(cert_lineages); do
            printf '  %-34s expires %s\n' "$lin" "$(cert_expiry_of "$lin")"
        done
        for lin in $(own_certs); do
            printf '  %-34s your own, valid until %s\n' "$lin" "$(own_cert_state_text "$(own_cert_end_of "$lin")")"
        done
        [ -z "$(cert_lineages)$(own_certs)" ] && \
            echo -e "  ${YELLOW}!${NC} nginx serves HTTPS but no certificate could be read"
    else
        echo "  none (HTTP-only server)"
    fi
    echo ""
    echo -e "${BOLD}Last backup:${NC}"
    # shellcheck disable=SC2012
    ls -t backups/*.age backups/*.gz 2>/dev/null | head -1 | xargs -r ls -lh | awk '{print "  " $NF " (" $5 ", " $6 " " $7 " " $8 ")"}'
    [ -z "$(ls backups/*.age backups/*.gz 2>/dev/null)" ] && echo -e "  ${YELLOW}!${NC} no whole-server backup found — use menu item 7, and add the cron job (README → Backups)"
    local snap; snap=$(snapshot_list | head -1)
    if [ -n "$snap" ]; then
        echo "  newest snapshot: ${snap##*/} ($(manifest_get "$snap" created))"
    else
        echo "  no per-database snapshots yet (Advanced → Databases → Backup)"
    fi
}

# ── 2) Manage domains ─────────────────────────
# Domains are routing only: nginx server block + certificate. Databases live
# in the Databases menu — adding a domain never creates or touches one.
menu_domains() {
    nginx_in_use || return 0
    while true; do
        echo -e "${CYAN}${BOLD}Manage domains${NC}"
        echo ""
        if ssl_is_configured; then
            echo -e "  ${BOLD}Served over HTTPS:${NC}"
            active_domains | sed 's/^/    • /' | grep . || echo "    (none)"
        else
            echo -e "  ${YELLOW}!${NC} HTTP only — this server answers on any hostname. Set up HTTPS"
            echo "     first (main menu → 3), then come back."
        fi
        echo ""
        echo "  A domain here is just the way in: nginx + its own certificate."
        echo "  The data behind it is a database of the same first label"
        echo "  (training.pheoc.com → 'training'), managed under Advanced."
        echo ""
        echo "  1) Add domain(s)       — one certificate each, no database created"
        echo "  2) Remove domain(s)    — drops nginx block + certificate, keeps the data"
        echo "  3) Split the shared certificate into one per domain"
        echo "  b) Back"
        echo "  x) Exit"
        ask_choice "1-3"
        case "$CHOICE" in
            1) menu_domain_add ;;
            2) menu_domain_remove ;;
            3) bash scripts/split-certs.sh ;;
            b) return 0 ;;
            *) invalid_choice ;;
        esac
        echo ""
    done
}

menu_domain_add() {
    echo -e "${CYAN}${BOLD}Add domain(s)${NC}"
    echo ""
    echo "  Space-separated for several at once:"
    echo "    training.pheoc.com simex.pheoc.com staging.pheoc.com"
    echo ""
    echo "  Each gets its OWN Let's Encrypt certificate, so removing one later"
    echo "  never disturbs the others. DNS for every domain must already point"
    echo "  at this server."
    echo ""
    read -r -a DOMAINS -p "  Domain(s), empty to cancel: "
    [ "${#DOMAINS[@]}" -eq 0 ] && { echo "  Cancelled."; return 0; }

    echo ""
    echo "  Each domain will serve the database named after its first label:"
    local d
    for d in "${DOMAINS[@]}"; do
        printf '    %-40s → database: %s\n' "$d" "${d%%.*}"
    done
    echo ""
    echo -e "  ${BOLD}No database is created${NC} — restore, duplicate or create one from"
    echo "  Advanced → Databases when you are ready."
    echo ""
    read -r -p "  Continue? [Y/n]: " OK
    [[ "${OK:-Y}" =~ ^[Nn]$ ]] && { echo "  Cancelled."; return 0; }

    if ssl_is_configured; then
        bash scripts/add-domain.sh "${DOMAINS[@]}" || return 1
    else
        echo ""
        echo -e "  ${YELLOW}!${NC} No HTTPS yet, so there is no nginx or certificate work to do —"
        echo "     an HTTP-only server already answers for every hostname. Set up"
        echo "     SSL with main menu → 3 and these domains will be included."
    fi

    # Multi-tenant routing must be on before a second database exists
    local NDBS; NDBS=$(list_dbs | grep -c . || true)
    if [ "$(env_get ODOO_DBFILTER)" = "" ] && [ "${NDBS:-0}" -ge 1 ]; then
        echo ""
        echo -e "  ${YELLOW}!${NC} ODOO_DBFILTER is not set. With more than one database, Odoo needs"
        echo "     it to pick the right database per domain (subdomain = db name)."
        read -r -p "  Set ODOO_DBFILTER=^%d\$ now? [Y/n]: " DF
        if [[ ! "${DF:-Y}" =~ ^[Nn]$ ]]; then
            set_env_key ODOO_DBFILTER '^%d$'
            # In place (odoo_conf_set_key): the file is a single file mount,
            # and sed -i would put a new file where the container looks.
            odoo_conf_set_key "$ODOO_CONF" dbfilter '^%d$'
            echo -e "  ${GREEN}✓${NC} dbfilter set (subdomain = database name, exact match)"
            offer_odoo_restart
        fi
    fi
}

menu_domain_remove() {
    echo -e "${CYAN}${BOLD}Remove domain(s)${NC}"
    echo ""
    if ! ssl_is_configured; then
        echo -e "  ${RED}✗${NC} No HTTPS configuration — there is no per-domain routing to remove."
        return 1
    fi
    echo "  Served now:"
    active_domains | sed 's/^/    • /' | grep . || { echo "    (none)"; return 1; }
    echo ""
    echo "  Removing a domain drops its nginx block and deletes its certificate."
    echo -e "  Its database and filestore are ${BOLD}kept${NC} — delete those separately"
    echo "  from Advanced → Databases if you really want the data gone."
    echo ""
    read -r -a DOMAINS -p "  Domain(s) to remove, space-separated (empty to cancel): "
    [ "${#DOMAINS[@]}" -eq 0 ] && { echo "  Cancelled."; return 0; }
    bash scripts/remove-domain.sh "${DOMAINS[@]}"
}

# ── 3) Duplicate a database ───────────────────
menu_duplicate_db() {
    echo -e "${CYAN}${BOLD}Duplicate a database${NC} (e.g. training copies)"
    echo ""
    echo "  Existing databases:"
    list_dbs | sed 's/^/    • /'
    echo ""
    read -r -p "  Source database (empty to cancel): " SRC
    [ -z "${SRC:-}" ] && { echo "  Cancelled."; return 0; }
    existing_db_name "$SRC" || { echo -e "  ${RED}✗${NC} '$SRC' is not a valid database name."; return 1; }
    read -r -p "  New database name(s), separated by SPACES: " -a TARGETS
    [ "${#TARGETS[@]}" -eq 0 ] && { echo "  Cancelled."; return 0; }
    # Every target is checked before anything is created: a comma-separated
    # list would otherwise become one database called "a,b,c".
    local t
    for t in "${TARGETS[@]}"; do
        if ! valid_db_name "$t"; then
            echo -e "  ${RED}✗${NC} '$t' is not a valid database name (letters, digits, . _ -)."
            case "$t" in *,*) echo "     Separate several names with spaces, not commas:  eg2 eg3 eg4 eg5" ;; esac
            return 1
        fi
    done
    bash scripts/duplicate-db.sh "$SRC" "${TARGETS[@]}"
}

# ── 4) SSL setup / status ─────────────────────
menu_ssl() {
    nginx_in_use || return 0
    echo -e "${CYAN}${BOLD}SSL (Let's Encrypt)${NC}"
    echo ""
    if ssl_is_configured; then
        echo "  SSL is configured. Certificates on this server:"
        echo ""
        certs_refresh
        local lin doms
        for lin in $(cert_lineages); do
            doms="$(cert_domains_of "$lin")"
            if [ "$(printf '%s' "$doms" | wc -w)" -gt 1 ]; then
                printf "    %b%-34s%b %s\n" "$YELLOW" "$lin" "$NC" "shared by: $doms"
            else
                printf "    %-34s expires %s\n" "$lin" "$(cert_expiry_of "$lin")"
            fi
        done
        for lin in $(own_certs); do
            printf "    %-34s your own, valid until %s\n" "$lin" "$(own_cert_state_text "$(own_cert_end_of "$lin")")"
        done
        echo ""
        if [ -z "$(own_certs)" ]; then
            echo "  Certificates renew automatically (certbot container, checked every 12h)."
        else
            echo "  A certificate of your own is renewed by you: Web access (w), then o,"
            echo "  or bash scripts/own-cert.sh install NEW-FILES."
            [ -n "$(cert_lineages)" ] && \
                echo "  The Let's Encrypt ones renew automatically (certbot container, checked every 12h)."
        fi
        echo "  • Add or remove a domain:  menu item 2 (Manage domains)"
        echo "  • Re-run from scratch:     bash scripts/ssl-setup.sh DOMAIN EMAIL"
        echo ""
        echo "  A certificate marked in yellow is shared by several domains: one dead"
        echo "  DNS record then blocks renewal for all of them. Menu item 2 → 3 splits"
        echo "  it into one certificate per domain."
        return 0
    fi
    echo "  SSL is NOT set up yet (HTTP only)."
    echo "  Requirements: a DNS record pointing at this server, ports 80+443 open"
    echo "  at your cloud provider."
    echo "  Where the internet cannot reach this server, or certificates come from your"
    echo "  own authority: cancel here, then Web access (w), o (your own certificate)."
    echo ""
    read -r -p "  Domain(s), comma-separated (empty to cancel): " DOMAINS
    [ -z "${DOMAINS:-}" ] && { echo "  Cancelled."; return 0; }
    read -r -p "  Email for expiry notices (use a team mailbox): " EMAIL
    [ -z "${EMAIL:-}" ] && { echo "  Cancelled."; return 0; }
    bash scripts/ssl-setup.sh "$DOMAINS" "$EMAIL"
}

# ── 5) Update the app image ───────────────────
menu_update_app() {
    echo -e "${CYAN}${BOLD}Update the ePHEM app image${NC}"
    echo ""
    local TAG; TAG=$(env_get EPHEM_IMAGE_TAG)
    local RUN; RUN=$(running_image_version)
    echo "  Pinned version: ${TAG:-'(none — tracking latest; pin one on production!)'}"
    echo "  Running now:    ${RUN:-not running}"
    # The newest releases, numbered: Docker Hub's tag list, version numbers only
    # (latest and the per-architecture tags left out), newest first.
    local -a RELEASES=()
    mapfile -t RELEASES < <(image_releases 5)
    if [ "${#RELEASES[@]}" -gt 0 ]; then
        echo "  Newest release: ${RELEASES[0]}"
        echo ""
        echo "  Releases, newest first:"
        local i mark
        for i in "${!RELEASES[@]}"; do
            mark=()
            [ "$i" -eq 0 ] && mark+=("newest")
            [ "${RELEASES[$i]}" = "$TAG" ] && mark+=("pinned")
            [ "${RELEASES[$i]}" = "$RUN" ] && mark+=("running")
            printf "    %d) %-8s %s\n" "$((i + 1))" "${RELEASES[$i]}" "$(IFS=,; echo "${mark[*]}" | sed 's/,/, /g')"
        done
        echo ""
        read -r -p "  Choose 1 to ${#RELEASES[@]}, or type a version, or Enter to keep '${TAG:-latest}': " NEWTAG
        if [[ "${NEWTAG:-}" =~ ^[0-9]+$ ]]; then
            if [ "$NEWTAG" -ge 1 ] && [ "$NEWTAG" -le "${#RELEASES[@]}" ]; then
                NEWTAG="${RELEASES[$((NEWTAG - 1))]}"
                echo "  Chosen: $NEWTAG"
            else
                echo -e "  ${RED}✗${NC} There is no number $NEWTAG in the list. Nothing changed."
                return 1
            fi
        fi
        if [ -n "${NEWTAG:-}" ] && [ "$NEWTAG" = "$TAG" ]; then
            echo "  $NEWTAG is already pinned: the pull below only refreshes it."
            NEWTAG=""
        fi
    else
        echo -e "  ${YELLOW}!${NC} Could not read the release list from Docker Hub (no internet here?)."
        echo "  Released versions: https://hub.docker.com/r/borrs/ephem/tags"
        echo ""
        read -r -p "  New version to pin (e.g. 1.0.6), empty to keep '$TAG': " NEWTAG
    fi
    if [ -n "${NEWTAG:-}" ]; then
        # A tag that does not exist would be written to .env and break the
        # next `docker compose up`. Check the registry first (a typo, or a
        # menu key such as x typed here by habit, is refused).
        if ! printf '%s' "$NEWTAG" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$'; then
            echo -e "  ${RED}✗${NC} '$NEWTAG' is not a valid image tag. Nothing changed."
            return 1
        fi
        echo -n "  Checking that borrs/ephem:$NEWTAG exists on Docker Hub... "
        if docker manifest inspect "borrs/ephem:$NEWTAG" >/dev/null 2>&1; then
            echo "yes"
        else
            echo "no"
            echo -e "  ${RED}✗${NC} No release 'borrs/ephem:$NEWTAG' (or Docker Hub is unreachable)."
            echo "     Released versions: https://hub.docker.com/r/borrs/ephem/tags"
            echo "     Nothing changed."
            return 1
        fi
        # The office converter (borrs/ephem-office) is released under the same
        # number since 1.0.5 and follows EPHEM_IMAGE_TAG. For a release
        # without one, pin the office image to what runs today so the pull
        # below cannot fail on it. Not installed (OFFICE_CONVERTER=0): nothing
        # to check, EPHEM_OFFICE_TAG is left as it is.
        if office_converter_on; then
            echo -n "  Checking that borrs/ephem-office:$NEWTAG exists too... "
            if docker manifest inspect "borrs/ephem-office:$NEWTAG" >/dev/null 2>&1; then
                echo "yes"
                set_env_key EPHEM_OFFICE_TAG ""
            else
                echo "no"
                local OFFICE_KEEP; OFFICE_KEEP=$(env_get EPHEM_OFFICE_TAG); OFFICE_KEEP="${OFFICE_KEEP:-${TAG:-latest}}"
                set_env_key EPHEM_OFFICE_TAG "$OFFICE_KEEP"
                echo -e "  ${YELLOW}!${NC} That release has no office converter image: keeping borrs/ephem-office:$OFFICE_KEEP"
                echo "     (EPHEM_OFFICE_TAG in .env; clear it once you pin a release that has one)."
            fi
        fi
        set_env_key EPHEM_IMAGE_TAG "$NEWTAG"
        echo -e "  ${GREEN}✓${NC} EPHEM_IMAGE_TAG=$NEWTAG"
    fi
    echo ""
    read -r -p "  Back up before updating? [Y/n]: " B
    [[ ! "${B:-Y}" =~ ^[Nn]$ ]] && bash scripts/backup.sh
    echo ""
    echo -e "  ${CYAN}→${NC} $(compose_cmd_text) pull && $(compose_cmd_text) up -d"
    local before; before=$(odoo_cid)
    # shellcheck disable=SC2046  # one service name per word (none = every service)
    compose pull $(pull_services) && compose up -d
    nginx_follow_odoo "$before"      # a new image means a new container: nginx re-resolves
    # The download brings a newer nginx too. Its config is written again
    # when the key exchange line no longer fits what that nginx can do
    # (scripts/nginx-lib.sh); a refused config is rolled back there.
    tls_groups_catch_up || true
    echo ""
    echo "  If this release includes module changes, run menu item 6 next"
    echo "  (update modules across databases). To roll back: re-run this item"
    echo "  with the previous version number."
}

# ── 5) Addons: the sources of one Odoo ────────
# The mounted folder (addons/, or odcaN/ in dev-multi) holds one subfolder
# per SOURCE: $CORE_NAME, the ePHEM clone setup.sh made, and every
# repository added here. Each source is its own git clone, so pull, branch
# switching and status act on one source at a time; add, remove and rename
# change the folders and rewrite the Odoo config's addons_path in place.
# server: one addons/, shared by every tenant. dev-multi: one odcaN/, asked
# for on every visit (ask_addons_instance below).

# dev-multi: which odcaN/ this visit works in. Asked every time, with the
# roster on screen: the pinned instance is only whatever the last run used,
# and pulling or switching the wrong folder is the accident this menu exists
# to prevent. Choosing another instance pins it, so Restart and Update
# modules then act on the folder whose code just changed.
ask_addons_instance() {
    local N
    echo -e "${CYAN}${BOLD}Addons: which instance?${NC}"
    echo ""
    instances_table
    echo ""
    read -r -p "  Work in the folder of instance [${INSTANCES[*]}] (Enter = $EPHEM_INSTANCE, odca$EPHEM_INSTANCE; b back): " N || return 1
    N="${N#odca}"
    N="${N:-$EPHEM_INSTANCE}"
    if ! inst_index "$N" >/dev/null; then
        case "$N" in
            b|B) return 1 ;;
            x|X) echo "Bye. Re-open anytime:  bash old_manage.sh"; exit 0 ;;
        esac
        echo -e "  ${RED}✗${NC} No instance named '$N'. Configured: ${INSTANCES[*]}"
        return 1
    fi
    if [ "$N" != "$EPHEM_INSTANCE" ]; then
        stack_use_instance "$N"
        stack_pin_instance "$N"
        FS_SVC_CACHE=()
        echo -e "  ${GREEN}✓${NC} Instance $N pinned: the menu now acts on odca$N, $ODOO_URL, database $ODOO_DB (remembered in .env)"
    fi
    echo ""
}

# One line per source: branch, uncommitted work, module count, last commit.
sources_table() {  # sources_table PARENT
    local s dir dirty
    printf "  %-24s %-32s %-11s %-8s %s\n" "SOURCE" "BRANCH" "CHANGES" "MODULES" "LAST COMMIT"
    while IFS= read -r s; do
        [ -n "$s" ] || continue
        dir="$1/$s"
        if [ -d "$dir/.git" ]; then
            dirty=$(src_dirty_count "$dir")
            if [ "$dirty" -gt 0 ]; then dirty="$dirty file(s)"; else dirty="clean"; fi
            printf "  %-24s %-32s %-11s %-8s %s\n" "$s" "$(src_branch "$dir")" "$dirty" "$(src_module_count "$dir")" "$(src_last_commit "$dir")"
        else
            printf "  %-24s %-32s %-11s %-8s %s\n" "$s" "(not a git clone)" "-" "$(src_module_count "$dir")" "-"
        fi
    done < <(addons_sources "$1")
}

# Set by the actions below when the code on disk changed, so the restart /
# module update is offered once, at the end of the visit.
ADDONS_CHANGED=0
PICKED_SOURCE=""

# What puts the ePHEM clone itself in place, in this mode.
core_clone_cmd() {
    case "$EPHEM_MODE" in
        server|demo) echo "bash scripts/clone-addons.sh (once its deploy key has access)" ;;
        *)           echo "bash setup.sh" ;;
    esac
}

# Rewrite addons_path for the pinned Odoo, in place (single-file mount).
addons_conf_refresh() {
    if odoo_conf_set_addons_path "$ODOO_CONF" "$ADDONS_DIR"; then
        echo -e "  ${GREEN}✓${NC} $(basename "$ODOO_CONF"): addons_path = $(addons_path_value "$ADDONS_DIR")"
    else
        echo -e "  ${YELLOW}!${NC} $(basename "$ODOO_CONF") not found: bash setup.sh regenerates it."
    fi
}

# The container from before a move still shows the folder that was moved (a
# bind mount follows the inode, not the path): recreate it. Data volumes stay.
addons_recreate_if_stale() {
    [ "$(svc_state "$ODOO_SVC")" = absent ] && return 0
    if odoo_mount_stale "$ODOO_SVC" "$ADDONS_DIR" || [ "$(svc_state "$ODOO_SVC")" != running ]; then
        local before; before=$(odoo_cid)
        echo -e "  ${CYAN}→${NC} $(compose_cmd_text) up -d --force-recreate --no-deps $ODOO_SVC   (its mount still showed the moved folder)"
        compose up -d --force-recreate --no-deps "$ODOO_SVC" || return 1
        wait_for_odoo || true
        nginx_follow_odoo "$before"
    fi
}

# Move a folder from before the layout one level down, then make the
# running Odoo follow. Single modes also adopt custom-addons/ as addons/.
addons_fix_legacy() {
    if [ "$EPHEM_MODE" = dev-multi ]; then
        addons_migrate_legacy "$ADDONS_DIR" || return 1
    else
        addons_adopt_single_legacy || return 1
    fi
    addons_conf_refresh
    addons_recreate_if_stale
}

addons_apply_prompt() {
    echo ""
    if [ "$EPHEM_MODE" = server ]; then
        echo "  Apply the new code now (update modules, then restart)?"
        echo "    1) Only what changed on each database (recommended)"
        echo "       Each database updates the modules whose code differs from its last"
        echo "       update. The first time, a database updates every installed module once."
        echo "    2) All our modules on every database (never Odoo's own)"
        echo "    3) Later"
        read -r -p "  Choose [1-3] (default: 1): " U
        case "${U:-1}" in
            1) bash scripts/update-modules.sh --auto --changed --ask-odoo ;;
            2) bash scripts/update-modules.sh --auto --ask-odoo ;;
            *) echo "  Remember: the new code is NOT active until modules are updated"
               echo "  (menu item 6) and Odoo is restarted (Advanced → 1)." ;;
        esac
    else
        echo "  Apply the new code to $ODOO_SVC now?"
        echo "    1) Restart and follow the log"
        echo "    2) Update modules, then restart and follow the log"
        echo "    3) Later"
        ask_choice "1-3" "b"
        case "$CHOICE" in
            1) menu_restart_logs_local ;;
            2) menu_modules_local ;;
            *) echo "  Remember: new Python code needs a restart, new views and data a module update (menu 4 and 5)." ;;
        esac
    fi
}

# Numbered choice among the sources → PICKED_SOURCE; 1 when cancelled.
pick_source() {  # pick_source PARENT [nocore]
    local parent="$1" skip_core="${2:-}" i=1 s N
    local -a names=()
    while IFS= read -r s; do
        [ -n "$s" ] || continue
        [ "$skip_core" = nocore ] && [ "$s" = "$CORE_NAME" ] && continue
        names+=("$s")
    done < <(addons_sources "$parent")
    [ "${#names[@]}" -eq 0 ] && { echo "  (no source to choose from)"; return 1; }
    for s in "${names[@]}"; do echo "  $i) $s"; i=$((i + 1)); done
    read -r -p "  Which one [1-${#names[@]}] (Enter = 1, b back): " N
    N="${N:-1}"
    case "$N" in b|B) return 1 ;; esac
    if ! printf '%s' "$N" | grep -Eq '^[0-9]+$' || [ "$N" -lt 1 ] || [ "$N" -gt "${#names[@]}" ]; then
        invalid_choice; return 1
    fi
    PICKED_SOURCE="${names[$((N - 1))]}"
    echo ""
}

menu_addons() {
    if [ "$EPHEM_MODE" = dev-multi ]; then ask_addons_instance || return 1; fi
    local parent="$ADDONS_DIR" pname="$ADDONS_NAME" M
    ADDONS_CHANGED=0
    echo -e "${CYAN}${BOLD}Addons: $pname/${NC}"
    echo ""
    # The layout before $CORE_NAME/: the clone was the mounted folder itself.
    if { [ "$EPHEM_MODE" != dev-multi ] && [ -d "$EPHEM_ROOT/custom-addons" ] && [ ! -d "$parent/$CORE_NAME" ]; } \
       || addons_is_legacy "$parent"; then
        echo -e "  ${YELLOW}!${NC} The ePHEM clone is still the mounted folder itself (the layout before $CORE_NAME/)."
        echo "     It moves one folder down, into $pname/$CORE_NAME/, the config's addons_path"
        echo "     follows, and the container is recreated so it sees the new place."
        echo "     Nothing is deleted; databases and filestores are untouched."
        read -r -p "  Move it now? [Y/n]: " M
        if [[ "${M:-Y}" =~ ^[Nn]$ ]]; then
            echo "  Left as it is (bash setup.sh does the same move)."
            return 0
        fi
        addons_fix_legacy || return 1
        echo ""
    fi
    if [ ! -d "$parent" ]; then
        echo -e "  ${RED}✗${NC} $pname/ does not exist yet."
        [ "$EPHEM_MODE" = dev-multi ] && \
            echo "     Populate it:  bash scripts/dev-instances.sh up $EPHEM_INSTANCE:$CORE_BRANCH" || \
            echo "     bash setup.sh creates it and clones ePHEM into $pname/$CORE_NAME."
        return 1
    fi
    sources_table "$parent"
    echo ""
    [ -d "$parent/$CORE_NAME/.git" ] || \
        echo -e "  ${YELLOW}!${NC} $pname/$CORE_NAME is not a git clone yet: $(core_clone_cmd) clones ePHEM into it."
    addons_warn_duplicates "$parent" || echo ""
    case "$EPHEM_MODE" in
        server)
            echo -e "  ${YELLOW}!${NC} This changes the live code for EVERY database on this server."
            echo "     Take a backup first for anything beyond a routine pull."
            ;;
        dev-multi)
            echo "  Only instance $EPHEM_INSTANCE uses this folder ($ODOO_URL, database $ODOO_DB)."
            ;;
    esac
    echo ""
    echo "  1) Pull every source"
    echo "  2) One source: pull, fetch & switch branch, local changes"
    echo "  3) Add a source: clone another repository next to $CORE_NAME"
    echo "  4) Remove a source"
    echo "  5) Rename a source"
    echo "  b) Back"
    echo "  x) Exit"
    ask_choice "1-5"
    case "$CHOICE" in
        1) addons_pull_all "$parent" ;;
        2) pick_source "$parent" || return 0; addons_source_menu "$parent" "$PICKED_SOURCE" ;;
        3) addons_add_source "$parent" ;;
        4) addons_remove_source "$parent" ;;
        5) addons_rename_source "$parent" ;;
        b) return 0 ;;
        *) invalid_choice; return 0 ;;
    esac
    [ "$ADDONS_CHANGED" -eq 1 ] && addons_apply_prompt
    return 0
}

# git pull --ff-only in every source that is a clone.
addons_pull_all() {  # addons_pull_all PARENT
    local parent="$1" s dir before after remote
    # One agent load for every github.com remote reached with the own key.
    while IFS= read -r s; do
        [ -n "$s" ] && [ -d "$parent/$s/.git" ] || continue
        remote=$(git -C "$parent/$s" remote get-url origin 2>/dev/null || echo "")
        if remote_uses_own_key "$remote"; then ensure_github_ssh || true; break; fi
    done < <(addons_sources "$parent")
    while IFS= read -r s; do
        [ -n "$s" ] || continue
        dir="$parent/$s"
        [ -d "$dir/.git" ] || { echo "  · $s: not a git clone, skipped"; continue; }
        before=$(git -C "$dir" rev-parse HEAD 2>/dev/null || echo "")
        echo -e "  ${CYAN}→${NC} $s: git pull --ff-only   ($(src_branch "$dir"))"
        if git -C "$dir" pull --ff-only; then
            after=$(git -C "$dir" rev-parse HEAD 2>/dev/null || echo "")
            if [ "$before" != "$after" ]; then
                echo -e "  ${GREEN}✓${NC} $s updated"; ADDONS_CHANGED=1
            else
                echo -e "  ${GREEN}✓${NC} $s already up to date"
            fi
        else
            echo -e "  ${RED}✗${NC} $s: pull failed (diverged, local changes in the way, or no access): resolve manually."
        fi
    done < <(addons_sources "$parent")
}

# One source: pull, fetch & switch branch, git status.
addons_source_menu() {  # addons_source_menu PARENT NAME
    local dir="$1/$2" name="$ADDONS_NAME/$2"
    echo -e "${CYAN}${BOLD}Source: $name${NC}"
    echo ""
    if [ ! -d "$dir/.git" ]; then
        echo -e "  ${RED}✗${NC} $name is not a git clone: nothing to pull or switch."
        return 1
    fi
    local cur dirty=0
    cur=$(git -C "$dir" branch --show-current 2>/dev/null || echo "?")
    echo "  Current branch: ${cur:-(detached)}"
    if local_mode; then
        dirty=$(git -C "$dir" status --porcelain --untracked-files=no 2>/dev/null | grep -c .) || dirty=0
        echo "  Last commit:    $(git -C "$dir" log -1 --format='%h %ad %s' --date=short 2>/dev/null | cut -c1-90)"
        [ "${dirty:-0}" -gt 0 ] && echo -e "  ${YELLOW}!${NC} $dirty tracked file(s) with uncommitted changes (option 3 lists them)"
    else
        # Repair: an earlier version widened the fetch refspec, which makes
        # every fetch download ALL branches; on a slow server link that looks
        # like a freeze. Keep it narrowed to the branch in use.
        if [ "$cur" != "?" ] && [ -n "$cur" ] && \
           [ "$(git -C "$dir" config --get remote.origin.fetch 2>/dev/null)" = "+refs/heads/*:refs/remotes/origin/*" ]; then
            git -C "$dir" config remote.origin.fetch "+refs/heads/$cur:refs/remotes/origin/$cur"
            echo -e "  ${GREEN}✓${NC} repaired fetch config (was set to fetch every branch)"
        fi
    fi
    # A github.com remote reached with the own key may need a passphrase-
    # protected key loaded once; a deploy-key alias or HTTPS never prompts.
    local remote ssh_ok=1
    remote=$(git -C "$dir" remote get-url origin 2>/dev/null || echo "")
    echo "  Origin:         $remote"
    if remote_uses_own_key "$remote"; then ensure_github_ssh || ssh_ok=0; fi
    # Bounded check: never lets a slow network look like a hang, and never
    # prompts (BatchMode): a prompt under timeout cannot be answered anyway.
    echo -n "  Checking origin... "
    if [ "$ssh_ok" -eq 0 ]; then
        echo "skipped (no SSH access without a prompt)"
    elif [ -n "$cur" ] && [ "$cur" != "?" ] && \
         GIT_SSH_COMMAND="ssh -o BatchMode=yes" GIT_TERMINAL_PROMPT=0 timeout 15 git -C "$dir" fetch --quiet origin "$cur" </dev/null 2>/dev/null; then
        local behind ahead
        behind=$(git -C "$dir" rev-list HEAD..origin/"$cur" --count 2>/dev/null || echo "?")
        ahead=$(git -C "$dir" rev-list origin/"$cur"..HEAD --count 2>/dev/null || echo "?")
        echo "behind by ${behind} commit(s), ahead by ${ahead}"
    else
        echo "unreachable or slow, skipped"
    fi
    echo ""
    echo "  1) Pull latest on '$cur'"
    echo "  2) Fetch & switch to a different branch"
    local_mode && echo "  3) Show local changes (git status)"
    echo "  b) Back"
    echo "  x) Exit"
    if local_mode; then ask_choice "1-3"; else ask_choice "1-2"; fi
    case "$CHOICE" in
        1)
            git -C "$dir" pull --ff-only || {
                echo -e "  ${RED}✗${NC} Pull failed (diverged, local changes in the way, or no access): resolve manually."
                return 1
            }
            ADDONS_CHANGED=1
            ;;
        2)
            if [ "$2" = "$CORE_NAME" ] && [ "$cur" != "$CORE_BRANCH" ]; then
                read -r -p "  Branch name on origin [$CORE_BRANCH, recommended]: " BR
                BR="${BR:-$CORE_BRANCH}"
            else
                read -r -p "  Branch name on origin: " BR
            fi
            [ -z "${BR:-}" ] && { echo "  Cancelled."; return 0; }
            # Validate FIRST: nothing is changed until the branch is known
            # to exist under exactly this name.
            if ! git -C "$dir" ls-remote --exit-code --heads origin "$BR" >/dev/null 2>&1; then
                echo -e "  ${RED}✗${NC} No branch named '$BR' on origin. Branches that exist:"
                git -C "$dir" ls-remote --heads origin 2>/dev/null \
                    | sed 's|.*refs/heads/|    • |' \
                    || echo "    (could not list: is the deploy key or your SSH key authorized?)"
                return 1
            fi
            if [ "$EPHEM_MODE" = server ]; then
                # Re-point the (narrow) refspec at the new branch, then fetch:
                # only that one branch is ever downloaded, and git can resolve
                # it for switch/tracking. --depth 1 keeps shallow clones small.
                local DEPTH=""
                [ -f "$dir/.git/shallow" ] && DEPTH="--depth 1"
                ( cd "$dir" &&
                  git config remote.origin.fetch "+refs/heads/$BR:refs/remotes/origin/$BR" &&
                  git fetch $DEPTH origin &&
                  { git switch "$BR" 2>/dev/null || git switch -c "$BR" --track "origin/$BR"; } &&
                  git merge --ff-only "origin/$BR" &&
                  git branch --set-upstream-to="origin/$BR" "$BR"
                ) || { echo -e "  ${RED}✗${NC} Fetch/switch failed: see the git output above."; return 1; }
            else
                # A developer clone tracks every branch (setup.sh widens the
                # refspec), so a plain fetch + switch does it. Uncommitted work
                # is carried over when it does not conflict; git refuses the
                # switch otherwise, and nothing is lost either way.
                if [ "${dirty:-0}" -gt 0 ]; then
                    echo -e "  ${YELLOW}!${NC} $dirty file(s) have uncommitted changes. They come along if they"
                    echo "     do not conflict with '$BR'; otherwise git refuses and nothing changes."
                    read -r -p "  Continue? [y/N]: " C
                    [[ "${C:-N}" =~ ^[Yy]$ ]] || { echo "  Cancelled."; return 0; }
                fi
                ( cd "$dir" &&
                  git config remote.origin.fetch "+refs/heads/*:refs/remotes/origin/*" &&
                  git fetch origin "$BR" &&
                  { git switch "$BR" 2>/dev/null || git switch -c "$BR" --track "origin/$BR"; }
                ) || { echo -e "  ${RED}✗${NC} Fetch/switch failed: see the git output above."; return 1; }
                local lr
                lr=$(git -C "$dir" rev-list --left-right --count "$BR"...origin/"$BR" 2>/dev/null || echo "? ?")
                if [ "${lr%%[[:space:]]*}" = "0" ] && [ "${lr##*[[:space:]]}" != "0" ]; then
                    git -C "$dir" merge --ff-only "origin/$BR" >/dev/null 2>&1 && \
                        echo "  fast-forwarded '$BR' by ${lr##*[[:space:]]} commit(s)"
                elif [ "${lr%%[[:space:]]*}" != "0" ]; then
                    echo "  note: local '$BR' is ${lr%%[[:space:]]*} commit(s) ahead of origin, left as is"
                fi
            fi
            echo -e "  ${GREEN}✓${NC} $name now on '$BR'"
            ADDONS_CHANGED=1
            ;;
        3)
            local_mode || { invalid_choice; return 0; }
            echo "  git -C $name status --short  (first 60 lines)"
            git -C "$dir" status --short 2>/dev/null | head -60 | sed 's/^/    /'
            [ "$(git -C "$dir" status --short 2>/dev/null | grep -c .)" -eq 0 ] && echo "    (clean)"
            return 0
            ;;
        b) return 0 ;;
        *) invalid_choice; return 0 ;;
    esac
    return 0
}

# Clone another repository next to $CORE_NAME and put it on the addons path.
# Access: a deploy key made here for that one repository (server default:
# the key opens only that repo, read-only), the operator's own SSH key
# (developer default), or none for a public repository. A local path works
# too (no access question).
addons_add_source() {  # addons_add_source PARENT
    local parent="$1" pname="$ADDONS_NAME" URL NAME BR METHOD dflt hint url key alias target n K
    echo -e "${CYAN}${BOLD}Add a source${NC}"
    echo ""
    echo "  A source is a git repository whose top level holds Odoo modules"
    echo "  (<module>/__manifest__.py). It is cloned into $pname/<name>/ and put on"
    echo "  this Odoo's addons path after $CORE_NAME, so on a name clash $CORE_NAME wins."
    echo ""
    read -r -p "  Repository (owner/repo, git@host:owner/repo.git, https://…; Enter cancels): " URL
    [ -z "${URL:-}" ] && { echo "  Cancelled."; return 0; }
    if ! git_url_parse "$URL"; then
        echo -e "  ${RED}✗${NC} Not a repository address I can read. Examples:"
        echo "       borse/ePHEM-extra     git@github.com:borse/ePHEM-extra.git     https://github.com/OCA/web"
        return 1
    fi
    dflt=$(basename "$GIT_PATH"); dflt="${dflt%.git}"
    read -r -p "  Folder name [$dflt]: " NAME
    NAME="${NAME:-$dflt}"
    valid_source_name "$NAME" || { echo -e "  ${RED}✗${NC} Folder names: letters, digits, dot, dash and underscore, no leading dot."; return 1; }
    [ "$NAME" = "$CORE_NAME" ] && { echo -e "  ${RED}✗${NC} $CORE_NAME is the ePHEM clone itself: $(core_clone_cmd) installs it."; return 1; }
    target="$parent/$NAME"
    if [ -e "$target" ]; then
        echo -e "  ${RED}✗${NC} $pname/$NAME already exists. Remove or rename it first (options 4 and 5)."
        return 1
    fi
    dflt=""
    [ -d "$parent/$CORE_NAME/.git" ] && dflt=$(git -C "$parent/$CORE_NAME" branch --show-current 2>/dev/null || echo "")
    if [ -n "$dflt" ]; then hint=" [$dflt, the branch $CORE_NAME is on]"; else hint=" (Enter = the repository's default branch)"; fi
    read -r -p "  Branch$hint: " BR
    BR="${BR:-$dflt}"

    if [ -z "$GIT_HOST" ]; then
        url="$GIT_PATH"     # a local path: git clone reads it directly
    else
        echo ""
        echo "  How does this machine reach $GIT_HOST/$GIT_PATH?"
        echo "    1) A deploy key made here for this repository: read-only, opens only this"
        echo "       repository. You add it to the repository (or send it to the ePHEM team"
        echo "       for an ePHEM repository), then come back."
        echo "    2) Your own SSH key (the one 'ssh -T git@$GIT_HOST' uses)"
        echo "    3) No key: the repository is public (HTTPS)"
        if [ "$EPHEM_MODE" = server ]; then dflt=1; else dflt=2; fi
        read -r -p "  Choose [1-3] (default: $dflt): " METHOD
        METHOD="${METHOD:-$dflt}"
        case "$METHOD" in
            1)
                ensure_deploy_key "$NAME" "$GIT_HOST"
                key=$(deploy_key_for "$NAME"); alias=$(deploy_alias_for "$NAME")
                url=$(git_url_ssh "$alias" "$GIT_PATH")
                echo -n "  Testing the deploy key ($alias)... "
                if repo_reachable "$url"; then
                    echo "access granted"
                else
                    echo "not granted yet"
                    print_deploy_key_notice "$NAME" "$key.pub" "$GIT_PATH"
                    echo "  Once the key has been added, come back here (Addons → Add a source) with"
                    echo "  the same repository and folder name: the key and its ssh alias '$alias'"
                    echo "  are kept and reused. Nothing was cloned."
                    return 0
                fi
                ;;
            2)
                url=$(git_url_ssh "$GIT_HOST" "$GIT_PATH")
                if remote_uses_own_key "$url"; then ensure_github_ssh || true; fi
                ;;
            3) url=$(git_url_https "$GIT_HOST" "$GIT_PATH") ;;
            *) invalid_choice; return 1 ;;
        esac
    fi
    echo ""
    local -a opts=(--single-branch --progress)
    [ -n "$BR" ] && opts+=(--branch "$BR")
    [ "$EPHEM_MODE" = server ] && opts+=(--depth 1)
    echo -e "  ${CYAN}→${NC} git clone ${opts[*]} $url $pname/$NAME"
    if ! GIT_TERMINAL_PROMPT=0 git clone "${opts[@]}" "$url" "$target"; then
        rm -rf "$target"
        echo -e "  ${RED}✗${NC} Clone failed: see the git output above (wrong address or branch, or no access)."
        return 1
    fi
    n=$(src_module_count "$target")
    if [ "$n" -eq 0 ]; then
        echo -e "  ${YELLOW}!${NC} No Odoo module at the top level of this repository (<module>/__manifest__.py),"
        echo "     so it is NOT on the addons path. Modules must sit directly inside the folder."
        read -r -p "  Keep the folder anyway? [y/N]: " K
        [[ "${K:-N}" =~ ^[Yy]$ ]] || { rm -rf "$target"; echo "  Removed."; return 0; }
    else
        echo -e "  ${GREEN}✓${NC} $pname/$NAME: $n module(s) on $(src_branch "$target")"
    fi
    addons_warn_duplicates "$parent" || true
    addons_conf_refresh
    ADDONS_CHANGED=1
    [ "$n" -gt 0 ] && echo "  Its modules are installable after the restart (Apps → Update Apps List, or the modules menu)."
    return 0
}

addons_remove_source() {  # addons_remove_source PARENT
    local parent="$1" s dir C
    echo -e "${CYAN}${BOLD}Remove a source${NC}   ($CORE_NAME cannot be removed here)"
    echo ""
    pick_source "$parent" nocore || return 0
    s="$PICKED_SOURCE"; dir="$parent/$s"
    echo -e "  ${RED}Deletes $ADDONS_NAME/$s from disk${NC}: $(src_module_count "$dir") module(s), $(src_dirty_count "$dir") file(s) with uncommitted changes."
    echo "  A database that has its modules installed keeps them marked installed and"
    echo "  will complain until they are uninstalled or the folder comes back."
    read -r -p "  Type the folder name to delete it, anything else cancels: " C
    [ "${C:-}" = "$s" ] || { echo "  Cancelled."; return 0; }
    rm -rf "$dir"
    echo -e "  ${GREEN}✓${NC} $ADDONS_NAME/$s removed"
    addons_conf_refresh
    ADDONS_CHANGED=1
}

addons_rename_source() {  # addons_rename_source PARENT
    local parent="$1" s NEW n
    echo -e "${CYAN}${BOLD}Rename a source${NC}"
    echo ""
    if [ "$EPHEM_MODE" = dev-multi ]; then
        echo "  $CORE_NAME (the ePHEM clone) has the same name in every instance folder;"
        echo "  renaming it renames it in all of them (one setting, EPHEM_CORE_NAME in .env)."
        echo ""
    fi
    pick_source "$parent" || return 0
    s="$PICKED_SOURCE"
    read -r -p "  New name for $ADDONS_NAME/$s: " NEW
    [ -z "${NEW:-}" ] && { echo "  Cancelled."; return 0; }
    valid_source_name "$NEW" || { echo -e "  ${RED}✗${NC} Folder names: letters, digits, dot, dash and underscore, no leading dot."; return 1; }
    [ "$NEW" = "$s" ] && { echo "  Same name, nothing to do."; return 0; }
    [ -e "$parent/$NEW" ] && { echo -e "  ${RED}✗${NC} $ADDONS_NAME/$NEW already exists."; return 1; }
    mv "$parent/$s" "$parent/$NEW" || return 1
    echo -e "  ${GREEN}✓${NC} $ADDONS_NAME/$s → $ADDONS_NAME/$NEW"
    if [ "$s" = "$CORE_NAME" ]; then
        if [ "$EPHEM_MODE" = dev-multi ]; then
            for n in "${INSTANCES[@]}"; do
                [ "$n" = "$EPHEM_INSTANCE" ] && continue
                if [ -d "$EPHEM_ROOT/odca$n/$s" ] && [ ! -e "$EPHEM_ROOT/odca$n/$NEW" ]; then
                    mv "$EPHEM_ROOT/odca$n/$s" "$EPHEM_ROOT/odca$n/$NEW" && \
                        echo -e "  ${GREEN}✓${NC} odca$n/$s → odca$n/$NEW"
                fi
            done
        fi
        set_env_key EPHEM_CORE_NAME "$NEW"
        CORE_NAME="$NEW"; CORE_DIR="$parent/$NEW"
        echo -e "  ${GREEN}✓${NC} EPHEM_CORE_NAME=$NEW recorded in .env"
        if [ "$EPHEM_MODE" = dev-multi ]; then
            for n in "${INSTANCES[@]}"; do
                [ "$n" = "$EPHEM_INSTANCE" ] && continue
                odoo_conf_set_addons_path "$EPHEM_ROOT/odoo-$n.conf" "$EPHEM_ROOT/odca$n" 2>/dev/null || true
            done
            echo "  addons_path rewritten in every odoo-N.conf; restart the other instances when convenient."
        fi
    fi
    addons_conf_refresh
    ADDONS_CHANGED=1
}

# ── 9) Database manager lock ──────────────────
# Open or close the web database manager everywhere it is decided: .env (what
# setup.sh writes the next time), odoo.conf in place (what Odoo reads, after
# a restart), and on a server with nginx its config, which refuses
# /web/database/ itself while the manager is closed (Odoo alone still serves
# the page and its forms, it only refuses what they submit).
db_manager_set() {  # db_manager_set True|False
    set_env_key ODOO_LIST_DB "$1"
    odoo_conf_set_key "$ODOO_CONF" list_db "$1"
    compose restart "$ODOO_SVC" >/dev/null 2>&1 && echo "  Odoo restarted."
    if [ "$EPHEM_MODE" = server ] && [ "$(server_access)" = nginx ] && [ -f "$NGINX_ACTIVE" ]; then
        rerender_active_conf \
            || echo -e "  ${YELLOW}!${NC} nginx kept its previous config: run bash setup.sh, which writes it again."
    fi
}

menu_db_manager() {
    echo -e "${CYAN}${BOLD}Web database manager${NC} (/web/database/manager)"
    echo ""
    local CUR; CUR=$(env_get ODOO_LIST_DB)
    echo "  Current state: ODOO_LIST_DB=${CUR:-True}"
    echo ""
    echo "  Keep it DISABLED on production — it can create, drop and download"
    echo "  databases, protected only by the master password. Neither adding a"
    echo "  domain (menu item 2) nor the Databases menu next door needs it."
    echo ""
    if [ "${CUR:-True}" = "False" ]; then
        read -r -p "  Enable it temporarily? [y/N]: " E
        [[ "${E:-N}" =~ ^[Yy]$ ]] || { echo "  Left disabled."; return 0; }
        db_manager_set True
        echo -e "  ${YELLOW}!${NC} Enabled. Come back and DISABLE it as soon as you are done."
    else
        read -r -p "  Disable it now (recommended)? [Y/n]: " D
        [[ "${D:-Y}" =~ ^[Nn]$ ]] && { echo "  Left enabled."; return 0; }
        db_manager_set False
        echo -e "  ${GREEN}✓${NC} Disabled."
    fi
}

# ── Database routing (dbfilter) ───────────────
# Odoo reads odoo.conf, never .env: ODOO_DBFILTER in .env only becomes the
# dbfilter line when setup.sh regenerates the file. This item writes both
# and restarts Odoo, so a routing change applies right away and survives
# the next setup run.
menu_dbfilter() {
    local ENV_VAL CONF_VAL NEW C
    ENV_VAL=$(env_get ODOO_DBFILTER)
    CONF_VAL=$(odoo_conf_get_key "$ODOO_CONF" dbfilter)
    echo -e "${CYAN}${BOLD}Database routing${NC} (dbfilter: which database answers which domain)"
    echo ""
    echo "  In .env (ODOO_DBFILTER):  ${ENV_VAL:-(empty)}"
    echo "  In odoo.conf (in force):  ${CONF_VAL:-(none: every database is offered)}"
    if [ "${ENV_VAL:-}" != "${CONF_VAL:-}" ]; then
        echo -e "  ${YELLOW}!${NC} They differ. Odoo uses odoo.conf; .env is what the next setup.sh writes."
    fi
    echo ""
    echo "  Odoo picks the database by matching this pattern against the first"
    echo "  label of the requested domain (%d). Exactly one match = that tenant;"
    echo "  none or several = the database selector page instead of a login."
    echo ""
    echo "  1) ^%d\$      one tenant per domain: training.example.org → database 'training'"
    echo "                (recommended; a database that is a prefix of another, temp"
    echo "                and template-18, is why the ^ and \$ matter)"
    echo "  2) (none)     no routing: every domain offers every database"
    echo "                (fine for a single-database server, confusing beyond that)"
    echo "  3) other      type a pattern (%d = first label, %h = whole host)"
    echo "  b) Back"
    echo "  x) Exit"
    ask_choice "1-3"
    case "$CHOICE" in
        1) NEW='^%d$' ;;
        2) NEW="" ;;
        3) read -r -p "  Pattern: " NEW ;;
        b) return 0 ;;
        *) invalid_choice; return 0 ;;
    esac
    if [ -n "$NEW" ] && ! printf '%s' "$NEW" | grep -Eq '^[][A-Za-z0-9^$%.*+?_|()-]+$'; then
        echo -e "  ${RED}✗${NC} A pattern is letters, digits and the characters ^ \$ % . * + ? _ | ( ) [ ] -"
        return 1
    fi
    echo ""
    echo "  .env:      ODOO_DBFILTER=$NEW"
    if [ -n "$NEW" ]; then echo "  odoo.conf: dbfilter = $NEW"; else echo "  odoo.conf: (dbfilter line removed)"; fi
    read -r -p "  Apply and restart Odoo? [y/N]: " C
    [[ "${C:-N}" =~ ^[Yy]$ ]] || { echo "  Cancelled."; return 0; }
    set_env_key ODOO_DBFILTER "$NEW"
    odoo_conf_set_key "$ODOO_CONF" dbfilter "$NEW" || { echo -e "  ${RED}✗${NC} $ODOO_CONF not found: run bash setup.sh."; return 1; }
    echo -e "  ${GREEN}✓${NC} Written to .env and, in place, to $(basename "$ODOO_CONF")"
    svc_restart "$ODOO_SVC" && wait_for_odoo
}

# ── Local basemap ─────────────────────────────
# The maps draw from OpenFreeMap unless a database names a basemap file on this
# server (the ephem.map.local_basemap system parameter). This item downloads
# one for a country, several countries or a WHO region from the Protomaps daily
# build (OpenStreetMap data, no key), and points a database at it or back.
# With one, the maps depend on no outside tile host: no request limit however
# many staff use them, and a basemap in a training room with no internet.
# basemaps/ is mounted into Odoo and nginx (docker-compose.yml); nginx serves
# it at /ephem/basemap/, and where no nginx runs Odoo does.
BASEMAP_DIR="$SCRIPT_DIR/basemaps"
BASEMAP_IMAGE="protomaps/go-pmtiles:v1.31.2"
BASEMAP_BUILDS="https://build-metadata.protomaps.dev/builds.json"
BASEMAP_PARAM="ephem.map.local_basemap"
# Reads the country boundaries eoc_base ships and prints "box<TAB>slug" for an
# area typed as country codes, a WHO region or a box; a message and exit 1
# for anything else.
BASEMAP_AREA_PY=$(cat <<'PY'
import json, re, sys
path, area = sys.argv[1], sys.argv[2].strip()
num = r'\s*(-?\d+(?:\.\d+)?)\s*'
box = re.fullmatch(','.join([num] * 4), area)
if box:
    w, s, e, n = map(float, box.groups())
    if not (-180 <= w < e <= 180 and -90 <= s < n <= 90):
        print('A box is min_lon,min_lat,max_lon,max_lat, each minimum below its maximum.')
        sys.exit(1)
    print('%.4f,%.4f,%.4f,%.4f\tbox' % (w, s, e, n))
    sys.exit(0)
codes = [c.strip().upper() for c in area.split(',') if c.strip()]
if not codes or not all(re.fullmatch(r'[A-Z]{2,5}', c) for c in codes):
    print('Type country codes (YE, or YE,SA), a WHO region (EMRO) or a box.')
    sys.exit(1)
points, found = [], set()
def walk(coords):
    if coords and isinstance(coords[0], (int, float)):
        points.append(coords)
    else:
        for part in coords:
            walk(part)
with open(path) as handle:
    features = json.load(handle)['features']
for feature in features:
    props = feature.get('properties') or {}
    keys = {str(props.get(k) or '').upper() for k in ('ISO_2_CODE', 'ISO_3_CODE', 'WHO_REGION')}
    hit = keys & set(codes)
    if hit and feature.get('geometry'):
        found |= hit
        walk(feature['geometry']['coordinates'])
missing = [c for c in codes if c not in found]
if missing:
    print('Not in the boundary file: ' + ', '.join(missing))
    sys.exit(1)
lons = [p[0] for p in points]
lats = [p[1] for p in points]
# A margin, so towns just across a border still show.
w, e, s, n = min(lons) - 0.2, max(lons) + 0.2, min(lats) - 0.2, max(lats) + 0.2
if e - w > 180:
    print('This area crosses the 180th meridian, so its box would go round the world. Type a box for the part you need.')
    sys.exit(1)
print('%.4f,%.4f,%.4f,%.4f\t%s' % (max(w, -180), max(s, -85), min(e, 180), min(n, 85), '-'.join(c.lower() for c in codes)))
PY
)

basemap_files() {  # the downloaded basemap files, newest first, one name per line
    find "$BASEMAP_DIR" -maxdepth 1 -type f -name '*.pmtiles' ! -name '.*' -printf '%T@ %f\n' 2>/dev/null \
        | sort -rn | cut -d' ' -f2-
}

basemap_valid_name() {  # the same rule Odoo applies before serving a file
    printf '%s' "$1" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9_.-]{0,120}\.pmtiles$'
}

basemap_of_db() {  # basemap_of_db DB: the file the database uses, empty for OpenFreeMap
    db_exec psql -U "$DB_USER" -d "$1" -t -A -c \
        "SELECT value FROM ir_config_parameter WHERE key = '$BASEMAP_PARAM';" \
        </dev/null 2>/dev/null | tr -d '\r'
}

basemap_service_for() {  # the Odoo service that serves a database
    if [ "$EPHEM_MODE" = dev-multi ] && [[ "$1" == ephem_* ]]; then
        echo "odoo_${1#ephem_}"
    else
        echo "$ODOO_SVC"
    fi
}

menu_basemap() {
    local f d v any=0
    mkdir -p "$BASEMAP_DIR" 2>/dev/null
    echo -e "${CYAN}${BOLD}Local basemap${NC} (the maps draw from a file on this server instead of OpenFreeMap)"
    echo ""
    echo "  Downloaded (basemaps/):"
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        any=1
        echo "    $f   $(du -h "$BASEMAP_DIR/$f" | cut -f1)"
    done < <(basemap_files)
    [ "$any" = 1 ] || echo "    (none)"
    echo "  Used by:"
    while IFS= read -r d; do
        [ -n "$d" ] || continue
        v=$(basemap_of_db "$d")
        echo "    $d: ${v:-OpenFreeMap}"
    done < <(list_dbs)
    echo ""
    echo "  1) Download a basemap: a country, several countries, or a WHO region"
    echo "  2) Choose the basemap a database uses (or back to OpenFreeMap)"
    echo "  3) Delete a downloaded basemap"
    echo "  b) Back"
    echo "  x) Exit"
    ask_choice "1-3"
    case "$CHOICE" in
        1) basemap_download ;;
        2) basemap_use ;;
        3) basemap_delete ;;
        b) return 0 ;;
        *) invalid_choice ;;
    esac
}

basemap_download() {
    local geo area out box slug detail build url name part C
    local -a zoom=()
    command -v python3 >/dev/null 2>&1 || {
        echo -e "  ${RED}✗${NC} python3 is needed to read the country boundaries: sudo apt install python3"; return 1; }
    if [ ! -w "$BASEMAP_DIR" ]; then
        echo -e "  ${RED}✗${NC} basemaps/ is not writable (docker created it as root?): sudo chown $(id -u):$(id -g) basemaps"
        return 1
    fi
    # The ePHEM clone is a subfolder of the addons parent (ePHEM-core), or the
    # folder itself on a server still on the older layout.
    for geo in "$ADDONS_DIR"/*/eoc_base/static/src/lib/geojson/global_adm0.json \
               "$ADDONS_DIR"/eoc_base/static/src/lib/geojson/global_adm0.json; do
        [ -f "$geo" ] && break
        geo=""
    done
    [ -n "$geo" ] || { echo -e "  ${RED}✗${NC} eoc_base's global_adm0.json is not under $ADDONS_DIR."; return 1; }
    echo ""
    echo "  Area to download:"
    echo "    country codes   YE, or several: YE,SA,OM   (2 or 3 letters)"
    echo "    a WHO region    AFRO  AMRO  EMRO  EURO  SEARO  WPRO"
    echo "    a box           min_lon,min_lat,max_lon,max_lat   e.g. 41.8,12.1,54.6,19.1"
    read -r -p "  Area (empty to cancel): " area
    [ -n "${area:-}" ] || { echo "  Cancelled."; return 0; }
    if ! out=$(python3 -c "$BASEMAP_AREA_PY" "$geo" "$area" 2>&1); then
        echo -e "  ${RED}✗${NC} $out"
        return 1
    fi
    box="${out%%$'\t'*}"
    slug="${out#*$'\t'}"
    echo -e "  ${CYAN}·${NC} Box: $box"
    echo ""
    echo "  Detail:"
    echo "    1) Streets, full detail (zoom 15)"
    echo "    2) Towns and main roads (zoom 12, about an eighth of the size)"
    read -r -p "  Detail [1]: " detail
    case "${detail:-1}" in
        1) ;;
        2) zoom=(--maxzoom=12); slug="$slug-z12" ;;
        *) invalid_choice; return 0 ;;
    esac
    echo -e "  ${CYAN}→${NC} curl $BASEMAP_BUILDS"
    build=$(curl -fsS -m 30 "$BASEMAP_BUILDS" 2>/dev/null | python3 -c \
        'import json, sys; keys = sorted(b["key"] for b in json.load(sys.stdin) if str(b.get("key", "")).endswith(".pmtiles")); print(keys[-1] if keys else "")' \
        2>/dev/null)
    if [ -z "$build" ]; then
        echo -e "  ${RED}✗${NC} Could not read the list of Protomaps builds: is this server online?"
        return 1
    fi
    url="https://build.protomaps.com/$build"
    name="$slug-${build%.pmtiles}.pmtiles"
    part=".$name.part"
    basemap_valid_name "$name" || { echo -e "  ${RED}✗${NC} '$name' is not a usable file name."; return 1; }
    echo -e "  ${CYAN}→${NC} docker run --rm $BASEMAP_IMAGE extract $url $name --bbox=$box ${zoom[*]} --dry-run"
    docker run --rm "$BASEMAP_IMAGE" extract "$url" "/tmp/$name" --bbox="$box" "${zoom[@]}" --dry-run \
        </dev/null 2>&1 | tail -n 1 | sed 's/^/     /'
    echo "  Free space for basemaps/: $(df -h "$BASEMAP_DIR" | awk 'NR == 2 {print $4}')"
    read -r -p "  Download it as basemaps/$name? [y/N]: " C
    [[ "${C:-N}" =~ ^[Yy]$ ]] || { echo "  Cancelled."; return 0; }
    echo -e "  ${CYAN}→${NC} docker run --rm --user $(id -u):$(id -g) -v $BASEMAP_DIR:/data $BASEMAP_IMAGE extract $url /data/$part --bbox=$box ${zoom[*]}"
    if ! run_interruptible docker run --rm --user "$(id -u):$(id -g)" -v "$BASEMAP_DIR:/data" \
            "$BASEMAP_IMAGE" extract "$url" "/data/$part" --bbox="$box" "${zoom[@]}" </dev/null; then
        rm -f "${BASEMAP_DIR:?}/$part"
        echo -e "  ${RED}✗${NC} The download did not finish; nothing was kept."
        return 1
    fi
    # Under its real name only once complete, so no map ever reads half a file.
    mv "$BASEMAP_DIR/$part" "$BASEMAP_DIR/$name" && chmod 644 "$BASEMAP_DIR/$name"
    echo -e "  ${GREEN}✓${NC} basemaps/$name   $(du -h "$BASEMAP_DIR/$name" | cut -f1)"
    read -r -p "  Use it on a database now? [Y/n]: " C
    [[ "${C:-Y}" =~ ^[Nn]$ ]] && return 0
    basemap_use "$name"
}

basemap_use() {  # basemap_use [FILE]
    local file="${1:-}" db svc f N C i=1 current sql
    local -a files=()
    pick_db "Database whose maps change" || return 0
    db="$PICKED_DB"
    db_exists "$db" || { echo -e "  ${RED}✗${NC} No database named '$db'."; return 1; }
    if [ -z "$file" ]; then
        while IFS= read -r f; do [ -n "$f" ] && files+=("$f"); done < <(basemap_files)
        echo "   0) none: back to OpenFreeMap"
        for f in "${files[@]}"; do printf '  %2d) %s\n' "$i" "$f"; i=$((i + 1)); done
        read -r -p "  Basemap for $db (number, empty to cancel): " N
        [ -n "${N:-}" ] || { echo "  Cancelled."; return 0; }
        if ! printf '%s' "$N" | grep -Eq '^[0-9]+$' || [ "$N" -gt "${#files[@]}" ]; then
            invalid_choice; return 0
        fi
        if [ "$N" -eq 0 ]; then file="-"; else file="${files[$((N - 1))]}"; fi
    fi
    if [ "$file" != "-" ] && ! basemap_valid_name "$file"; then
        echo -e "  ${RED}✗${NC} '$file' is not a basemap file name."; return 1
    fi
    current=$(basemap_of_db "$db")
    echo "  $db: ${current:-OpenFreeMap} → $([ "$file" = "-" ] && echo OpenFreeMap || echo "$file")"
    # Odoo caches system parameters in each worker: the restart is what makes
    # every map pick the change up.
    read -r -p "  Apply and restart Odoo? [y/N]: " C
    [[ "${C:-N}" =~ ^[Yy]$ ]] || { echo "  Cancelled."; return 0; }
    if [ "$file" = "-" ]; then
        sql="DELETE FROM ir_config_parameter WHERE key = '$BASEMAP_PARAM';"
    else
        # $file passed basemap_valid_name: letters, digits, dot, dash and underscore only.
        sql="INSERT INTO ir_config_parameter (key, value, create_uid, write_uid, create_date, write_date)
             VALUES ('$BASEMAP_PARAM', '$file', 1, 1, now() at time zone 'UTC', now() at time zone 'UTC')
             ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, write_uid = 1, write_date = EXCLUDED.write_date;"
    fi
    echo -e "  ${CYAN}→${NC} psql -d $db: $([ "$file" = "-" ] && echo "delete $BASEMAP_PARAM" || echo "set $BASEMAP_PARAM = $file")"
    if ! db_exec psql -U "$DB_USER" -d "$db" -v ON_ERROR_STOP=1 -q -c "$sql" </dev/null >/dev/null; then
        echo -e "  ${RED}✗${NC} Could not write $BASEMAP_PARAM in $db: is it an ePHEM database?"
        return 1
    fi
    echo -e "  ${GREEN}✓${NC} Written"
    svc=$(basemap_service_for "$db")
    svc_restart "$svc" && ODOO_SVC="$svc" wait_for_odoo || return 1
    [ "$file" = "-" ] && return 0
    # A container created before basemaps/ was mounted does not see the file,
    # and its maps quietly keep OpenFreeMap.
    if ! compose exec -T "$svc" test -f "/mnt/basemaps/$file" </dev/null >/dev/null 2>&1; then
        echo -e "  ${YELLOW}!${NC} $svc does not see basemaps/ yet (its container predates the mount), so its maps keep OpenFreeMap."
        if [ "$EPHEM_MODE" = dev-multi ]; then
            echo "     Recreate it from the roster: bash old_manage.sh → Stack → Recreate the whole stack."
        else
            echo "     Recreate the containers: bash setup.sh, or $(compose_cmd_text) up -d $svc nginx"
        fi
        return 1
    fi
    echo -e "  ${GREEN}✓${NC} $svc serves basemaps/$file: reload the map pages to see it."
}

basemap_delete() {
    local f N C d i=1 users=""
    local -a files=()
    while IFS= read -r f; do [ -n "$f" ] && files+=("$f"); done < <(basemap_files)
    [ "${#files[@]}" -gt 0 ] || { echo "  No basemap is downloaded."; return 0; }
    for f in "${files[@]}"; do printf '  %2d) %s   %s\n' "$i" "$f" "$(du -h "$BASEMAP_DIR/$f" | cut -f1)"; i=$((i + 1)); done
    read -r -p "  Delete which (number, empty to cancel): " N
    [ -n "${N:-}" ] || { echo "  Cancelled."; return 0; }
    if ! printf '%s' "$N" | grep -Eq '^[0-9]+$' || [ "$N" -lt 1 ] || [ "$N" -gt "${#files[@]}" ]; then
        invalid_choice; return 0
    fi
    f="${files[$((N - 1))]}"
    while IFS= read -r d; do
        [ -n "$d" ] && [ "$(basemap_of_db "$d")" = "$f" ] && users="$users $d"
    done < <(list_dbs)
    if [ -n "$users" ]; then
        echo -e "  ${YELLOW}!${NC} Used by:$users. Their maps go back to OpenFreeMap until they are given another basemap."
    fi
    read -r -p "  Delete basemaps/$f? [y/N]: " C
    [[ "${C:-N}" =~ ^[Yy]$ ]] || { echo "  Cancelled."; return 0; }
    rm -f "${BASEMAP_DIR:?}/$f" && echo -e "  ${GREEN}✓${NC} Deleted basemaps/$f"
}

# ── 11) Security check ────────────────────────
# ── Security check: what the server answers, and the machine under it ──

# One request to the nginx of this server, made on the machine itself the way
# a visitor's would arrive (the real name, so the right server block answers).
# Prints the HTTP status, 000 when nothing answered.
security_ask() {  # security_ask DOMAIN-or-"" METHOD PATH
    if [ -n "$1" ]; then
        curl -sk -m 6 -o /dev/null -w '%{http_code}' -X "$2" --resolve "$1:443:127.0.0.1" "https://$1$3" 2>/dev/null || true
    else
        curl -s -m 6 -o /dev/null -w '%{http_code}' -X "$2" "http://127.0.0.1$3" 2>/dev/null || true
    fi
}

# What nginx really serves right now, which a file on disk cannot tell: a
# config changed by hand, or written and never loaded, reads fine and
# answers otherwise. Asked on the first domains only (they share one render).
security_live() {
    command -v curl >/dev/null 2>&1 || return 0
    [ "$(svc_state nginx)" = running ] || return 0
    local d c shown=0 LDB
    local -a doms=()
    LDB=$(env_get ODOO_LIST_DB)
    while IFS= read -r d; do [ -n "$d" ] && doms+=("$d"); done < <(active_domains)
    [ "${#doms[@]}" -gt 0 ] || doms=("")       # HTTP only: one block for every name
    echo ""
    echo -e "${BOLD}Asked of the running nginx, on this server:${NC}"
    for d in "${doms[@]:0:3}"; do
        # RPC, through the language code that used to go round the block.
        if [ -z "$(rpc_allow 2>/dev/null)" ] && ! rpc_domain_open "$d"; then
            c=$(security_ask "$d" POST /en/xmlrpc/2/common)
            case "$c" in
                403) echo -e "  ${GREEN}✓${NC} ${d:-this server}: /en/xmlrpc/2/common refused (the RPC block holds under a language code)" ;;
                000|"") echo -e "  ${CYAN}→${NC} ${d:-this server}: no answer on this machine's own address, not checked" ; continue ;;
                *)   echo -e "  ${RED}✗${NC} ${d:-this server}: /en/xmlrpc/2/common answered HTTP $c: the RPC endpoints are reachable. Run bash setup.sh" ;;
            esac
        fi
        if [ "${LDB:-True}" = False ]; then
            c=$(security_ask "$d" GET /web/database/manager)
            case "$c" in
                403|429) echo -e "  ${GREEN}✓${NC} ${d:-this server}: the database manager page is refused by nginx as well" ;;
                000|"")  : ;;
                *)   echo -e "  ${YELLOW}!${NC} ${d:-this server}: /web/database/manager still answers (HTTP $c): Odoo refuses its actions, the page shows. Run bash setup.sh" ;;
            esac
        fi
        shown=1
    done
    [ "$shown" -eq 1 ] || echo "  (nothing to ask: the RPC endpoints are open by choice and the database manager is enabled)"
}

# Ports of this stack that other machines can reach. In each mode there is a
# known set; one more (a ports: line added by hand "to test something") is
# raw Odoo or the database on the network, past nginx, and no ufw rule
# applies to a port Docker publishes.
security_ports() {
    local name ports m addr hport want rc=0 project
    project="$(compose_project)"
    while IFS=$'\t' read -r name ports; do
        [ -n "$name" ] || continue
        for m in ${ports//,/ }; do
            case "$m" in *"->"*) ;; *) continue ;; esac
            addr="${m%%->*}"; hport="${addr##*:}"; addr="${addr%:*}"
            case "$addr" in 127.*|"[::1]") continue ;; esac
            want=no
            case "$(server_access):$name" in
                nginx:ephem-nginx)  case "$hport" in 80|443) want=yes ;; esac ;;
                direct:ephem-app)   [ "$hport" = "$(direct_port)" ] && want=yes ;;
                proxy:ephem-app)    case "$hport" in 8069|8072) [ "$addr" = "$(env_get PROXY_BIND_HOST)" ] && want=yes ;; esac ;;
            esac
            if [ "$want" = no ]; then
                echo -e "  ${RED}✗${NC} $name answers other machines on $addr:$hport, which is not part of this setup"
                echo "     (a ports: line added to a compose file?). Remove it, then: docker compose up -d"
                rc=1
            fi
        done
    done < <(docker ps --filter "label=com.docker.compose.project=$project" --format '{{.Names}}\t{{.Ports}}' 2>/dev/null)
    [ "$rc" -eq 0 ] && echo -e "  ${GREEN}✓${NC} no container of this stack is published beyond what this setup uses"
    return 0
}

# Docker itself, and the images that are not ours. Nothing downloads a newer
# nginx, PostgreSQL or certbot by itself: they arrive with Update (u), so an
# image that is months old is months of fixes not installed.
security_docker() {
    local v major img created days cid
    v=$(docker version --format '{{.Server.Version}}' 2>/dev/null) || v=""
    major="${v%%.*}"
    if printf '%s' "$major" | grep -Eq '^[0-9]+$' && [ "$major" -lt 28 ]; then
        case "$(server_access)" in
            proxy)
                if proxy_is_local; then
                    echo -e "  ${YELLOW}!${NC} Docker $v: before version 28 a machine on the same network as this server can reach a"
                    echo "     port published on 127.0.0.1, Odoo's here, past your proxy. Update Docker."
                else
                    echo -e "  ${YELLOW}!${NC} Docker $v: before version 28 a machine on the same network as this server can reach a"
                    echo "     published container port past the address it is published on. The proxy firewall drops"
                    echo "     that for Odoo's ports (bash scripts/proxy-firewall.sh status); update Docker all the same."
                fi ;;
            direct)
                echo -e "  ${YELLOW}!${NC} Docker $v: before version 28 a machine on the same network as this server can reach Odoo's"
                echo "     port past the address it is published on (DIRECT_BIND_HOST). Update Docker." ;;
            *)  echo -e "  ${CYAN}→${NC} Docker $v (version 28 and later close a way round the address a port is published on)" ;;
        esac
    elif [ -n "$v" ]; then
        echo -e "  ${GREEN}✓${NC} Docker $v"
    fi
    for cid in ephem-nginx ephem-db ephem-certbot; do
        img=$(docker inspect -f '{{.Config.Image}}' "$cid" 2>/dev/null) || continue
        created=$(docker inspect -f '{{.Created}}' "$(docker inspect -f '{{.Image}}' "$cid" 2>/dev/null)" 2>/dev/null) || continue
        days=$(( ( $(date +%s) - $(date -d "$created" +%s 2>/dev/null || date +%s) ) / 86400 ))
        if [ "$days" -gt 60 ]; then
            echo -e "  ${YELLOW}!${NC} $img was built $days days ago: its fixes since then are not installed (Update, then the app image, downloads the current one)"
        else
            echo -e "  ${GREEN}✓${NC} $img is $days days old"
        fi
    done
}

# The machine under the containers, as far as an ordinary account can see.
security_host() {
    local v members
    v=$(timedatectl show -p NTPSynchronized --value 2>/dev/null) || v=""
    case "$v" in
        yes) echo -e "  ${GREEN}✓${NC} the clock is kept right by a time server (certificates and two-factor codes depend on it)" ;;
        no)  echo -e "  ${YELLOW}!${NC} the clock is not synchronised: certificates and two-factor codes fail on a wrong clock (timedatectl set-ntp true)" ;;
    esac
    # The first value sshd meets wins; on Debian and Ubuntu the drop-ins are
    # read before the main file. Only said when a file states it.
    v=$(cat /etc/ssh/sshd_config.d/*.conf /etc/ssh/sshd_config 2>/dev/null \
        | awk 'tolower($1) == "passwordauthentication" { print tolower($2); exit }') || v=""
    case "$v" in
        no)  echo -e "  ${GREEN}✓${NC} SSH takes keys only (PasswordAuthentication no)" ;;
        yes) echo -e "  ${YELLOW}!${NC} SSH accepts passwords (PasswordAuthentication yes): keys only, HARDENING.md section 2" ;;
        *)   echo -e "  ${CYAN}→${NC} SSH: no PasswordAuthentication line readable here, so its default (passwords accepted) may apply: HARDENING.md section 2" ;;
    esac
    members=$(getent group docker 2>/dev/null | cut -d: -f4) || members=""
    [ -n "$members" ] && echo -e "  ${CYAN}→${NC} accounts that are root on this machine through Docker (group docker): ${members//,/, }"
    return 0
}

# ── Sign-in to the databases ──────────────────
# The lines of scripts/stack-lib.sh (db_signin_logins, db_signin_rules) in
# the colours of the check. A login that opens with a password everybody
# knows is listed with a warning and where to change it. Nothing is changed
# and nothing is asked here: a password is changed by a person, in Odoo.
signin_show() {  # signin_show DB logins|rules
    local db="$1" what="${2:-logins}" tag a b c open=0
    while IFS=$'\t' read -r tag a b c; do
        case "$tag" in
            ok)   printf '  %b✓%b %s\n' "$GREEN" "$NC" "$a" ;;
            warn) printf '  %b!%b %s\n' "$YELLOW" "$NC" "$a" ;;
            bad)  printf '  %b✗%b %s\n' "$RED" "$NC" "$a" ;;
            note) printf '  %b→%b %s\n' "$CYAN" "$NC" "$a" ;;
            more) printf '     %s\n' "$a" ;;
            open) open=$((open + 1))
                  [ "$b" = "$a" ] && b="$b (the login itself)"
                  [ "$c" = t ] && b="$b, an administrator"
                  printf '       %-22s password: %s\n' "$a" "$b" ;;
        esac
    done < <(if [ "$what" = rules ]; then db_signin_rules "$db"; else db_signin_logins "$db"; fi)
    if [ "$open" -gt 0 ]; then
        echo "     Anyone who can open the sign-in page of this server can sign in with them."
        echo "     Nothing was changed. Give each a new password in Odoo:"
        echo "     Settings, Users, the user, Action, Change Password."
    fi
}

# The part of the Security check about the databases themselves.
security_signin() {
    local d
    local -a dbs=()
    if [ "$(db_state)" != running ]; then
        echo -e "  ${CYAN}→${NC} the database is not running: not looked at"
        return 0
    fi
    while IFS= read -r d; do [ -n "$d" ] && dbs+=("$d"); done < <(list_dbs)
    if [ "${#dbs[@]}" -eq 0 ]; then
        echo -e "  ${CYAN}→${NC} no database yet"
        return 0
    fi
    for d in "${dbs[@]}"; do
        if ! db_is_odoo "$d"; then
            echo -e "  ${CYAN}→${NC} $d: not an Odoo database, nothing to ask"
            continue
        fi
        signin_show "$d" logins
        signin_show "$d" rules
    done
}

# After a restore: the database came from somewhere else, with the logins it
# had there. One that opens with a password everybody knows (a developer's
# admin with the password admin) should not stay on a server people reach
# from outside, so it is said. A developer machine is left alone: there it
# is normal.
restored_logins_check() {  # restored_logins_check DB
    [ "$EPHEM_MODE" = server ] || return 0
    db_is_odoo "$1" || return 0
    echo ""
    echo -e "  ${CYAN}→${NC} Trying the passwords everybody knows on the logins of '$1' (some seconds)"
    signin_show "$1" logins
}

menu_security() {
    echo -e "${CYAN}${BOLD}Security check${NC}"
    echo ""
    echo -e "${BOLD}Database role:${NC}"
    bash scripts/harden-db-role.sh || true
    echo ""
    echo -e "${BOLD}Settings:${NC}"
    local LDB DBF TAG
    LDB=$(env_get ODOO_LIST_DB); DBF=$(env_get ODOO_DBFILTER); TAG=$(env_get EPHEM_IMAGE_TAG)
    [ "${LDB:-True}" = "False" ] \
        && echo -e "  ${GREEN}✓${NC} database manager disabled (ODOO_LIST_DB=False)" \
        || echo -e "  ${YELLOW}!${NC} database manager ENABLED — disable it via Advanced → 3"
    local RPC; RPC=$(rpc_allow 2>/dev/null)
    if [ "$(server_access)" = direct ]; then
        # nginx is what blocks them; without it Odoo answers them itself.
        echo -e "  ${YELLOW}!${NC} RPC endpoints (/xmlrpc, /jsonrpc) OPEN: Odoo is reached directly on port $(direct_port), no nginx to block them"
        echo -e "  ${YELLOW}!${NC} plain HTTP, no SSL: passwords cross the network unencrypted (keep it on a closed network or VPN)"
    elif [ "$(server_access)" = proxy ]; then
        # Blocked or open on the proxy machine, by the config written here;
        # this server cannot see what that nginx loaded.
        local PF; PF="$(proxy_conf_path "$(env_get PROXY_DOMAIN)")"
        echo -e "  ${CYAN}→${NC} RPC endpoints: $(rpc_domain_state "$(env_get PROXY_DOMAIN)"), in force once your proxy runs $PF"
        [ -f "$PF" ] || echo -e "  ${YELLOW}!${NC} $PF is missing: bash setup.sh writes it (or change any setting in Advanced → RPC endpoints)"
        grep -Eq '^proxy_mode *= *True' "$ODOO_CONF" 2>/dev/null \
            && echo -e "  ${GREEN}✓${NC} Odoo reads the proxy's forwarded headers (proxy_mode): real client addresses, HTTPS links" \
            || echo -e "  ${YELLOW}!${NC} proxy_mode is off in odoo.conf: Odoo sees every user as the proxy's address (bash setup.sh fixes it)"
    elif ! rpc_block_present; then
        echo -e "  ${YELLOW}!${NC} nginx config has no RPC block (predates the hardening): apply one via Advanced → 4"
    elif ! rpc_block_current; then
        echo -e "  ${YELLOW}!${NC} RPC endpoints are blocked at /xmlrpc and /jsonrpc only: Odoo answers the same under a language"
        echo "     code (/en/xmlrpc/2/common), so they are OPEN that way. A config from before November 2026:"
        echo "     run bash setup.sh (it writes the config again), or change any nginx setting here"
    elif [ -z "$RPC" ]; then
        echo -e "  ${GREEN}✓${NC} RPC endpoints blocked (/xmlrpc, /jsonrpc)"
    elif [ "$RPC" = all ]; then
        echo -e "  ${YELLOW}!${NC} RPC endpoints OPEN to everyone: restrict them via Advanced → 4"
    else
        echo -e "  ${GREEN}✓${NC} RPC endpoints open to $RPC only"
    fi
    local RPC_OPEN; RPC_OPEN=$(rpc_open_domains 2>/dev/null)
    [ -n "$RPC_OPEN" ] && [ "$(server_access)" = nginx ] && \
        echo -e "  ${YELLOW}!${NC} RPC OPEN to everyone on: $RPC_OPEN (per domain, block again via Advanced → 4)"
    # The key exchange of HTTPS (scripts/nginx-lib.sh): post-quantum for a
    # client that offers it, P-384 for one that does not, a 256-bit curve
    # only for a client that knows nothing else. What this server's nginx
    # can do of that depends on its OpenSSL. Behind a proxy on another
    # machine that machine decides; with no HTTPS here there is nothing to
    # say.
    if [ "$(server_access)" = nginx ] && ssl_is_configured; then
        # ENC_FIX: something below is what scripts/encryption-update.sh
        # applies, and one line at the end says so.
        local TLS_HAS TLS_WANT ENC_FIX=0
        TLS_HAS="$(tls_groups_in_conf)"; TLS_WANT="$(tls_groups)"
        if [ -n "$TLS_HAS" ] && [ "$TLS_HAS" != "$TLS_WANT" ] && ! nginx_takes_groups "$TLS_HAS"; then
            # The config came from a server with a newer nginx, or nginx
            # was put back to an older image: it cannot load this file.
            echo -e "  ${RED}✗${NC} The nginx config names a key exchange list ($TLS_HAS) that this server's nginx does not know:"
            echo "     nginx cannot start with it. The config has to be written again, with a list this nginx knows."
            ENC_FIX=1
        elif [ "$TLS_HAS" != "$TLS_WANT" ]; then
            case "$TLS_HAS|$TLS_WANT" in
                *"$TLS_GROUP_PQ"*"|"*) echo -e "  ${YELLOW}!${NC} HTTPS key exchange: a client without the post-quantum one is still given a 256-bit curve (X25519) where it could have P-384: the nginx config was written before that changed." ;;
                *"|"*"$TLS_GROUP_PQ"*) echo -e "  ${YELLOW}!${NC} HTTPS key exchange is not post-quantum yet: the nginx config was written before it." ;;
                *)                     echo -e "  ${YELLOW}!${NC} HTTPS key exchange: the nginx config was written before P-384 went first." ;;
            esac
            ENC_FIX=1
        elif [ "$TLS_WANT" = "$TLS_GROUPS_BEST" ]; then
            echo -e "  ${GREEN}✓${NC} HTTPS key exchange: post-quantum ($TLS_GROUP_PQ) for browsers that offer it, P-384 for the others, a 256-bit curve only for a client that knows nothing else"
        elif [ "$TLS_WANT" = "$TLS_GROUPS_PQ_PLAIN" ]; then
            echo -e "  ${GREEN}✓${NC} HTTPS key exchange: post-quantum ($TLS_GROUP_PQ) for browsers that offer it"
            echo -e "  ${YELLOW}!${NC} the others keep the curve they ask for first, mostly X25519: this nginx does not know the grouped list that would give them P-384"
        else
            echo -e "  ${YELLOW}!${NC} HTTPS key exchange is not post-quantum, and most clients get a 256-bit curve (X25519): this server's nginx is too old for both (it needs OpenSSL 3.5)."
            ENC_FIX=1
        fi
        # The key of each certificate nginx can serve. The 256-bit curves
        # are the ones the advisories of December 2026 ask to leave
        # (HARDENING.md, section 5f); certbot made P-256 keys by default
        # until its version 5.11.
        # Only the certificates nginx serves: one left behind by a domain
        # that is gone protects nothing, and nothing renews it.
        local CK CK_LE="" CK_OWN="" CK_USED
        certs_ready
        CK_USED=" $(active_certs | cut -f2 | awk '!seen[$0]++' | xargs) "
        for CK in $(cert_lineages); do
            case "$CK_USED" in *" live/$CK "*) ;; *) continue ;; esac
            if cert_key_is_256 "$(cert_key_of "$CK")"; then CK_LE="$CK_LE $CK"; fi
        done
        for CK in $(own_certs); do
            case "$CK_USED" in *" own/$CK "*) ;; *) continue ;; esac
            if cert_key_is_256 "$(own_cert_key_of "$CK")"; then CK_OWN="$CK_OWN $CK"; fi
        done
        if [ -z "$CK_LE$CK_OWN" ]; then
            echo -e "  ${GREEN}✓${NC} certificate keys: none on a 256-bit curve"
        fi
        if [ -n "$CK_LE" ]; then
            echo -e "  ${YELLOW}!${NC} certificate key on a 256-bit curve (P-256):$CK_LE"
            if certbot_loop_asks_p384; then
                echo "     Each gets a P-384 key at its next renewal by itself, or now."
            else
                echo "     The renewal that runs is the one of before, and would renew them as P-256."
            fi
            ENC_FIX=1
        fi
        if [ -n "$CK_OWN" ]; then
            echo -e "  ${YELLOW}!${NC} certificate of your own with a key on a 256-bit curve:$CK_OWN"
            echo "     Ask whoever issues it for one with a P-384 or an RSA 3072 key, then put it in (Web access, o)"
        fi
        if [ "$ENC_FIX" = 1 ]; then
            echo -e "  ${CYAN}→${NC} All of the above that a script can change, in one go and with no restart of Odoo:"
            echo "     bash scripts/encryption-update.sh   (it is update 1 of this server's setup: bash scripts/server-update.sh)"
        fi
    elif [ "$(server_access)" = proxy ]; then
        echo -e "  ${CYAN}→${NC} HTTPS key exchange and the certificate: decided by your proxy. Post-quantum when its OpenSSL is 3.5 or later (there: openssl version); P-384 before the 256-bit curves takes two lines there (HARDENING.md, section 5f)"
    fi
    [ -n "$DBF" ] \
        && echo -e "  ${GREEN}✓${NC} dbfilter set ($DBF)" \
        || echo -e "  ${YELLOW}!${NC} ODOO_DBFILTER not set — required once you have several databases"
    # "latest" is what setup.sh writes when the pin was declined: not a pin.
    { [ -n "$TAG" ] && [ "$TAG" != latest ]; } \
        && echo -e "  ${GREEN}✓${NC} app image pinned (EPHEM_IMAGE_TAG=$TAG)" \
        || echo -e "  ${YELLOW}!${NC} app image not pinned: any download moves this server to the newest release (pin one: Update, then the app image)"
    local BKEY BWHY; BKEY="$(env_get BACKUP_AGE_RECIPIENT)"
    if [ -z "$BKEY" ]; then
        echo -e "  ${YELLOW}!${NC} backups NOT encrypted — set BACKUP_AGE_RECIPIENT (README → Backups)"
    elif ! BWHY="$(backup_key_problem "$BKEY")"; then
        # The next backup would stop on it: said here, before the night does.
        echo -e "  ${RED}✗${NC} backups FAIL as set up now: $(printf '%s\n' "$BWHY" | sed -n 1p)"
        printf '%s\n' "$BWHY" | sed -n '2,$p' | sed 's/^/     /'
    elif age_key_is_pq "$BKEY"; then
        echo -e "  ${GREEN}✓${NC} backups are encrypted, to a post-quantum key (BACKUP_AGE_RECIPIENT, age $(age_version))"
    else
        echo -e "  ${GREEN}✓${NC} backups are encrypted (BACKUP_AGE_RECIPIENT set)"
        echo -e "  ${YELLOW}!${NC} to a classic key, which rests on a 256-bit curve (X25519) alone: one of the curves the advisories of December 2026 ask to leave,"
        echo "     and not closed to a quantum computer later. Move to a post-quantum key (README → Backups, \"A post-quantum key\")"
    fi
    [ -n "$(env_get BACKUP_PING_URL)" ] \
        && echo -e "  ${GREEN}✓${NC} backup monitoring ping configured" \
        || echo -e "  ${YELLOW}!${NC} no backup monitoring — set BACKUP_PING_URL (README → Backups)"
    echo ""
    echo -e "${BOLD}Secrets and files:${NC}"
    local MODE_BITS PGP ADM MST KEYS
    MODE_BITS=$(stat -c %a .env 2>/dev/null || stat -f %Lp .env 2>/dev/null)
    case "$MODE_BITS" in
        600|400) echo -e "  ${GREEN}✓${NC} .env readable by its owner only" ;;
        *)       echo -e "  ${YELLOW}!${NC} .env is readable by other users on this machine (mode ${MODE_BITS:-?}): chmod 600 .env" ;;
    esac
    MODE_BITS=$(stat -c %a backups 2>/dev/null || stat -f %Lp backups 2>/dev/null)
    case "${MODE_BITS:-700}" in
        700|500) echo -e "  ${GREEN}✓${NC} backups/ closed to other users" ;;
        *)       echo -e "  ${YELLOW}!${NC} backups/ is open to other users (mode $MODE_BITS): chmod 700 backups" ;;
    esac
    PGP=$(env_get POSTGRES_PASSWORD); ADM=$(env_get POSTGRES_ADMIN_PASSWORD); MST=$(env_get ODOO_ADMIN_PASSWORD)
    if db_external; then
        # The password that counts is the role's on the other server; that
        # server's superuser is its administrator's, not known here.
        PGP=$(env_get DB_PASSWORD)
    elif [ -z "$ADM" ] || [ "$ADM" = "$PGP" ]; then
        echo -e "  ${YELLOW}!${NC} the database superuser shares the application's password: run bash setup.sh (it sets its own)"
    else
        echo -e "  ${GREEN}✓${NC} the database superuser has a password of its own"
    fi
    if [ "${#PGP}" -ge 16 ] && [ "${#MST}" -ge 12 ]; then
        echo -e "  ${GREEN}✓${NC} database and Odoo master passwords are long (${#PGP} and ${#MST} characters)"
    else
        echo -e "  ${YELLOW}!${NC} a password is short (database ${#PGP}, Odoo master ${#MST}): bash setup.sh offers to replace it"
    fi
    if [ "$EPHEM_MODE" = server ]; then
        if grep -Eq '^admin_passwd *= *\$pbkdf2-' odoo.conf 2>/dev/null; then
            echo -e "  ${GREEN}✓${NC} odoo.conf holds the master password as a hash"
        else
            echo -e "  ${YELLOW}!${NC} odoo.conf holds the master password in clear text: run bash setup.sh"
        fi
        # Read from the running process itself (PID 1 in the container is
        # Odoo). Kept in a variable and only tested, never printed.
        local CMDLINE=""
        if [ "$(svc_state "$ODOO_SVC")" = running ]; then
            CMDLINE=$(compose exec -T "$ODOO_SVC" sh -c 'tr "\0" " " < /proc/1/cmdline' </dev/null 2>/dev/null) || CMDLINE=""
        fi
        if [ -n "$CMDLINE" ]; then
            if grep -q -- '--db_password' <<< "$CMDLINE"; then
                echo -e "  ${YELLOW}!${NC} the database password is on Odoo's command line, where every account on this server can read it (ps): run bash setup.sh"
            else
                echo -e "  ${GREEN}✓${NC} the database password is not on Odoo's command line"
            fi
        fi
    fi
    KEYS=$(grep -ls 'AGE-SECRET-KEY-' ./*-key.txt ./*.age.key 2>/dev/null | tr '\n' ' ')
    [ -z "$KEYS" ] \
        && echo -e "  ${GREEN}✓${NC} no backup decryption key on this server" \
        || echo -e "  ${YELLOW}!${NC} a backup decryption key is on this server (${KEYS% }): move it to a vault, it opens every backup"
    echo ""
    if [ "$EPHEM_MODE" = server ]; then
        # What is inside the databases: a file on this server cannot tell.
        echo -e "${BOLD}Sign-in to the databases (known passwords are tried on each user: some seconds):${NC}"
        security_signin
        echo ""
    fi
    if db_external; then
        # The database is on another server: nothing of it can be read from a
        # container here, so the check asks that server (and changes nothing).
        bash "$EPHEM_ROOT/scripts/external-db.sh" check || true
        echo ""
    fi
    echo -e "${BOLD}Isolation between the containers:${NC}"
    if ! db_external && [ "$(svc_state db)" = running ]; then
        local HBA
        HBA=$(compose exec -T db psql -U postgres -d postgres -Atc \
            "SELECT count(*) FROM pg_hba_file_rules WHERE type = 'host' AND 'postgres' = ANY(user_name) AND auth_method = 'reject'" \
            </dev/null 2>/dev/null | tr -d '[:space:]')
        if [ "${HBA:-0}" -ge 1 ] 2>/dev/null; then
            echo -e "  ${GREEN}✓${NC} the database superuser cannot log in over the network (pg_hba.conf)"
        else
            echo -e "  ${YELLOW}!${NC} the database accepts network logins of the superuser (or runs an older layout): docker compose up -d applies db-config/pg_hba.conf"
        fi
    fi
    if [ "$EPHEM_MODE" != dev-multi ] && [ "$(svc_state office)" = running ]; then
        if compose exec -T office python3 -I -c 'import socket; socket.gethostbyname("odoo")' </dev/null >/dev/null 2>&1; then
            echo -e "  ${YELLOW}!${NC} the office converter can reach Odoo directly (a compose file from before the gate): docker compose up -d"
        else
            echo -e "  ${GREEN}✓${NC} the office converter cannot reach Odoo, the database or nginx"
        fi
        [ "$(svc_state office-gate)" = running ] \
            && echo -e "  ${GREEN}✓${NC} Odoo reaches the converter only through the office gate" \
            || echo -e "  ${YELLOW}!${NC} the office gate is not running: ePHEM AI cannot read old Office files (docker compose up -d office-gate)"
    elif ! office_converter_on; then
        echo -e "  ${GREEN}✓${NC} no office converter installed (OFFICE_CONVERTER=0): ePHEM AI does not read old Office files"
    fi
    if [ "$(server_access)" = proxy ]; then
        bash "$SCRIPT_DIR/scripts/proxy-firewall.sh" check || true
    fi
    if [ "$(server_access)" = nginx ] && grep -Eq '^[^#]*ssl_certificate' nginx/active.conf 2>/dev/null; then
        grep -q 'ssl_reject_handshake on' nginx/active.conf \
            && echo -e "  ${GREEN}✓${NC} nginx answers no one who connects by IP address or with an unknown name" \
            || echo -e "  ${YELLOW}!${NC} nginx has no catch-all HTTPS server (config from before the hardening): run bash setup.sh, or change any nginx setting here"
    fi
    if [ "$EPHEM_MODE" = server ]; then
        security_ports
        [ "$(server_access)" = nginx ] && security_live
        echo ""
        echo -e "${BOLD}Docker and the images that are not ours:${NC}"
        security_docker
        echo ""
        echo -e "${BOLD}This server (updates, coming back after a restart):${NC}"
        bash "$SCRIPT_DIR/scripts/host-updates.sh" check || true
        security_host
    fi
    echo ""
    echo "  Host-level checklist (SSH, firewall, OS updates): see HARDENING.md"
}

# ── 12) nginx upload size limit ───────────────
menu_upload_limit() {
    [ "$(server_access)" = proxy ] || nginx_in_use || return 0
    echo -e "${CYAN}${BOLD}Upload size limit (nginx)${NC}"
    echo ""
    echo "  Uploads bigger than this limit get '413 Request Entity Too Large' —"
    echo "  typically when restoring a large database through the database"
    echo "  manager. The limit applies to every upload (attachments too)."
    echo ""
    local CUR
    if [ "$(server_access)" = proxy ]; then
        # Enforced by the nginx on the proxy machine, from the config file
        # written here; .env is what that file is rendered from.
        CUR=$(max_upload)
    elif [ ! -f nginx/active.conf ]; then
        echo -e "  ${RED}✗${NC} nginx/active.conf not found — run setup.sh first."
        return 1
    else
        CUR=$(grep -m1 -o 'client_max_body_size[[:space:]]*[0-9]*[MmGg]' nginx/active.conf | awk '{print $NF}')
    fi
    echo "  Current limit: ${CUR:-unknown}"
    read -r -p "  New limit (e.g. 300M or 2G), empty to cancel: " VAL
    [ -z "${VAL:-}" ] && { echo "  Cancelled."; return 0; }
    if ! printf '%s' "$VAL" | grep -Eq '^[0-9]+[MmGg]$'; then
        echo -e "  ${RED}✗${NC} '$VAL' is not a valid size — use a number plus M or G (e.g. 500M, 1G)."
        return 1
    fi
    # .env is the source of truth; the renderer writes it into every server
    # block. (An earlier version ran sed -i on active.conf: that renames the
    # file, the container keeps the old inode, and the reload changed nothing
    # until the next restart.)
    nginx_setting_apply NGINX_MAX_UPLOAD "$VAL" && \
        echo -e "  ${GREEN}✓${NC} Upload limit is now $VAL."
}

# Persist one nginx setting in .env, re-render active.conf from .env and
# apply. nginx_apply rolls the config back if nginx rejects it; .env is
# rolled back with it, so the two never disagree about what is in force.
nginx_setting_apply() {  # nginx_setting_apply KEY VALUE
    local KEY="$1" VAL="$2" PREV PF
    PREV=$(env_get "$KEY")
    set_env_key "$KEY" "$VAL"
    # proxy mode: no nginx here. The setting goes into the config file for
    # the proxy machine, and is in force once that nginx loads it.
    if [ "$(server_access)" = proxy ]; then
        PF="$(proxy_conf_path "$(env_get PROXY_DOMAIN)")"
        echo -e "  ${CYAN}→${NC} $KEY=$VAL  (.env), re-rendering $PF"
        if render_proxy_conf; then
            echo -e "  ${GREEN}✓${NC} Written. Copy it into place for your proxy and reload its nginx"
            echo "     (sudo nginx -t && sudo systemctl reload nginx): only then is it in force."
            echo "     An Apache there takes $(proxy_conf_path_apache "$(env_get PROXY_DOMAIN)")"
            echo "     (sudo apachectl configtest && sudo systemctl reload apache2)."
            return 0
        fi
        set_env_key "$KEY" "$PREV"
        echo -e "  ${RED}✗${NC} Not written. .env is back to $KEY=$PREV."
        return 1
    fi
    echo -e "  ${CYAN}→${NC} $KEY=$VAL  (.env), re-rendering nginx/active.conf"
    rerender_active_conf && return 0
    set_env_key "$KEY" "$PREV"
    echo -e "  ${RED}✗${NC} Not applied. .env is back to $KEY=$PREV and nginx"
    echo "     keeps serving what it served before."
    return 1
}

# ── Workers and scheduled jobs ────────────────
# Odoo reads odoo.conf, never .env: like the dbfilter item, this writes both
# (odoo.conf in place, it is a single-file mount) and restarts Odoo, so the
# change applies now and survives the next setup run.
menu_capacity() {
    local W C SW
    W=$(odoo_conf_get_key "$ODOO_CONF" workers)
    C=$(odoo_conf_get_key "$ODOO_CONF" max_cron_threads)
    SW=$(suggest_workers)
    echo -e "${CYAN}${BOLD}Workers and scheduled jobs${NC}"
    echo ""
    echo "  In force (odoo.conf):  workers = ${W:-?}, max_cron_threads = ${C:-?}"
    echo "  This machine:          $(nproc 2>/dev/null || echo '?') CPUs, $(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo 2>/dev/null || echo '?') MB memory"
    if [ "$(server_access)" = direct ]; then
        echo "  Suggested:             workers = 0 (direct access runs threaded), max_cron_threads = 2"
    else
        echo "  Suggested:             workers = $SW, max_cron_threads = 2"
    fi
    echo ""
    echo "  A web worker serves one request at a time: when all of them are busy"
    echo "  (slow reports, AI calls, big exports) every other click waits. A"
    echo "  scheduled job thread runs one job at a time: with one, a long job holds"
    echo "  back the mail queue, EIOS and the rest until it ends. Check the load"
    echo "  first; it reads only, and says which of the two is short."
    echo ""
    echo "  1) Check the load now (scripts/load-check.sh, read only)"
    echo "  2) Change the workers or the scheduled job threads (restarts Odoo)"
    echo "  b) Back"
    echo "  x) Exit"
    ask_choice "1-2"
    case "$CHOICE" in
        1) bash "$SCRIPT_DIR/scripts/load-check.sh" ;;
        2) capacity_change "$W" "$C" "$SW" ;;
        b) return 0 ;;
        *) invalid_choice ;;
    esac
}

# ── Document converter ────────────────────────
# OFFICE_CONVERTER in .env is the scale of the office and office-gate
# services (docker-compose.yml): `up -d office office-gate` creates or
# removes both and touches nothing else. Odoo keeps running throughout; it
# reaches the converter per conversion only.
menu_office() {
    local R
    echo -e "${CYAN}${BOLD}Document converter${NC}"
    echo ""
    echo "  LibreOffice in its own sealed container (borrs/ephem-office, about 600 MB)."
    echo "  It lets ePHEM AI read older Office, OpenDocument and RTF files (.doc, .ppt,"
    echo "  .rtf, .odt). Without it those files are not read; .docx, .pptx, .xlsx and"
    echo "  PDF files are read either way."
    echo ""
    if office_converter_on; then
        echo -e "  Now: ${BOLD}installed${NC}  (converter: $(svc_state office), gate: $(svc_state office-gate))"
        read -r -p "  Remove it? [y/N]: " R
        [[ "${R:-N}" =~ ^[Yy]$ ]] || { echo "  Nothing changed."; return 0; }
        office_converter_set 0
    else
        echo -e "  Now: ${BOLD}not installed${NC}  (OFFICE_CONVERTER=0 in .env)"
        read -r -p "  Install it? [Y/n]: " R
        [[ "${R:-Y}" =~ ^[Nn]$ ]] && { echo "  Nothing changed."; return 0; }
        office_converter_set 1
    fi
    echo -e "  ${CYAN}→${NC} $(compose_cmd_text) up -d office office-gate   (OFFICE_CONVERTER=$(env_get OFFICE_CONVERTER))"
    if compose up -d office office-gate; then
        echo -e "  ${GREEN}✓${NC} converter: $(svc_state office), gate: $(svc_state office-gate)"
    else
        echo -e "  ${RED}✗${NC} See the output above. OFFICE_CONVERTER is saved in .env; run $(compose_cmd_text) up -d office office-gate again once fixed."
        return 1
    fi
}

capacity_change() {  # capacity_change CURRENT_WORKERS CURRENT_CRON SUGGESTED_WORKERS
    local NW NC
    if [ "$(server_access)" = direct ]; then
        echo "  Direct access runs threaded (workers = 0): the live updates need it."
        NW=0
    else
        read -r -p "  Web workers [$3]: " NW
        NW="${NW:-$3}"
        if ! [[ "$NW" =~ ^[0-9]+$ ]] || [ "$NW" -lt 2 ] || [ "$NW" -gt 32 ]; then
            echo -e "  ${RED}✗${NC} '$NW': give a whole number from 2 to 32."; return 1
        fi
    fi
    read -r -p "  Scheduled job threads [2]: " NC
    NC="${NC:-2}"
    if ! [[ "$NC" =~ ^[0-9]+$ ]] || [ "$NC" -lt 1 ] || [ "$NC" -gt 8 ]; then
        echo -e "  ${RED}✗${NC} '$NC': give a whole number from 1 to 8."; return 1
    fi
    if [ "$NW" = "${1:-}" ] && [ "$NC" = "${2:-}" ]; then
        echo "  Nothing to change."; return 0
    fi
    [ "$(server_access)" = direct ] || set_env_key ODOO_WORKERS "$NW"
    set_env_key ODOO_MAX_CRON_THREADS "$NC"
    odoo_conf_set_key "$ODOO_CONF" workers "$NW"
    odoo_conf_set_key "$ODOO_CONF" max_cron_threads "$NC"
    echo -e "  ${GREEN}✓${NC} workers = $NW, max_cron_threads = $NC (odoo.conf and .env)"
    svc_restart "$ODOO_SVC" && wait_for_odoo
}

# ── Automatic updates of the server ───────────
# HOST_AUTO_UPDATES and HOST_REBOOT_TIME in .env, put in force by
# scripts/host-updates.sh (root-owned apt and systemd settings: the system
# never reads .env). When that fails, .env goes back to what it said, so the
# two do not disagree about what the server does.
menu_host_updates() {
    local R T PREV_ON PREV_T
    echo -e "${CYAN}${BOLD}Automatic updates of this server${NC}"
    echo ""
    if ! bash scripts/host-updates.sh supported; then
        echo "  Not set from here: this needs a Debian or Ubuntu server with systemd."
        echo "  Turn on the system's own automatic updates instead (HARDENING.md)."
        return 0
    fi
    echo "  The system installs its security updates by itself every night. When one"
    echo "  needs a restart (a new kernel), the server restarts at the time set here"
    echo "  and ePHEM is back by itself about two minutes later. Other nights: no"
    echo "  restart."
    echo ""
    bash scripts/host-updates.sh check || true
    echo ""
    echo "  1) Turn on, or change the restart time"
    echo "  2) Turn off: take our settings out, the system's own apply again"
    echo "  3) Details: next run, the updater's last log lines"
    echo "  b) Back"
    echo "  x) Exit"
    ask_choice "1-3"
    PREV_ON=$(env_get HOST_AUTO_UPDATES); PREV_T=$(env_get HOST_REBOOT_TIME)
    case "$CHOICE" in
        1)  T="$PREV_T"
            [[ "$T" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || T=04:00
            echo "  The time is on this server's clock, which now shows $(date '+%H:%M %Z')."
            read -r -p "  Restart time [Enter keeps $T]: " R
            R="${R:-$T}"
            if ! [[ "$R" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
                echo -e "  ${RED}✗${NC} '$R': a time on the 24 hour clock, like 04:00."; return 1
            fi
            set_env_key HOST_AUTO_UPDATES 1
            set_env_key HOST_REBOOT_TIME "$R"
            echo -e "  ${CYAN}→${NC} bash scripts/host-updates.sh apply   (HOST_REBOOT_TIME=$R in .env, asks for sudo)"
            if ! bash scripts/host-updates.sh apply; then
                set_env_key HOST_AUTO_UPDATES "$PREV_ON"
                set_env_key HOST_REBOOT_TIME "$PREV_T"
                echo -e "  ${RED}✗${NC} Not applied. .env is back to what it said before."
                return 1
            fi ;;
        2)  read -r -p "  Stop the automatic updates and restarts set from here? [y/N]: " R
            [[ "${R:-N}" =~ ^[Yy]$ ]] || { echo "  Nothing changed."; return 0; }
            echo -e "  ${CYAN}→${NC} bash scripts/host-updates.sh remove   (asks for sudo)"
            bash scripts/host-updates.sh remove || return 1
            set_env_key HOST_AUTO_UPDATES 0 ;;
        3)  bash scripts/host-updates.sh status ;;
        b)  return 0 ;;
        *)  invalid_choice ;;
    esac
}

# ── 13.1) Start / stop / restart services ─────
menu_service() {
    echo -e "${CYAN}${BOLD}Services — start / stop / restart${NC}"
    echo ""
    printf "  Odoo: %s      Database: %s      nginx: %s\n" \
        "$(svc_state "$ODOO_SVC")" "$(db_state)" "$(svc_state nginx)"
    db_external && echo "  The database is on another server ($(db_host)): it is not started or stopped from here."
    echo ""
    echo -e "  ${YELLOW}!${NC} While Odoo is stopped every tenant on this server is offline"
    echo "     (visitors get '502 Bad Gateway' from nginx). Sessions survive a"
    echo "     restart; anything a user was typing does not."
    echo ""
    echo "  1) Restart Odoo            ($(compose_cmd_text) restart $ODOO_SVC)"
    echo "  2) Stop Odoo               ($(compose_cmd_text) stop $ODOO_SVC)"
    echo "  3) Start Odoo              ($(compose_cmd_text) start $ODOO_SVC)"
    echo "  4) Restart nginx           ($(compose_cmd_text) restart nginx, about a second offline)"
    echo "  5) Restart everything      ($(compose_cmd_text) restart)"
    echo "  b) Back"
    echo "  x) Exit"
    ask_choice "1-5"
    case "$CHOICE" in
        1)
            svc_restart "$ODOO_SVC" || {
                echo -e "  ${RED}✗${NC} Restart failed — see the output above."; return 1; }
            wait_for_odoo
            ;;
        2)
            read -r -p "  Really stop Odoo and take every tenant offline? [y/N]: " C
            [[ "${C:-N}" =~ ^[Yy]$ ]] || { echo "  Cancelled."; return 0; }
            echo -e "  ${CYAN}→${NC} $(compose_cmd_text) stop $ODOO_SVC"
            compose stop "$ODOO_SVC" || {
                echo -e "  ${RED}✗${NC} Stop failed — see the output above."; return 1; }
            echo -e "  ${GREEN}✓${NC} Odoo stopped. It stays down across reboots until you start it"
            echo "     again here (option 3) — the database and nginx keep running."
            ;;
        3)
            # Creates the container when it never ran here, recreates it when
            # docker refuses the old one (stale config mount), starts it else.
            svc_start "$ODOO_SVC" || {
                echo -e "  ${RED}✗${NC} Start failed — see the output above."; return 1; }
            wait_for_odoo
            ;;
        4)
            # Picks up a renewed certificate or a config edit at once, and
            # re-attaches the active.conf mount (see nginx_apply). Odoo is
            # not touched; visitors see a blip of about a second.
            if [ "$(svc_state nginx)" = "absent" ]; then
                echo -e "  ${CYAN}→${NC} $(compose_cmd_text) up -d nginx"
                compose up -d nginx || {
                    echo -e "  ${RED}✗${NC} Start failed — see the output above."; return 1; }
            else
                echo -e "  ${CYAN}→${NC} $(compose_cmd_text) restart nginx"
                compose restart nginx || {
                    echo -e "  ${RED}✗${NC} Restart failed — see the output above."; return 1; }
            fi
            sleep 2
            if [ "$(svc_state nginx)" = "running" ]; then
                echo -e "  ${GREEN}✓${NC} nginx is running"
            else
                echo -e "  ${RED}✗${NC} nginx is not running, check: $(compose_cmd_text) logs nginx"
                echo "     (a broken nginx/active.conf is the usual cause)"
                return 1
            fi
            ;;
        5)
            read -r -p "  Restart Odoo, the database and nginx together? [y/N]: " C
            [[ "${C:-N}" =~ ^[Yy]$ ]] || { echo "  Cancelled."; return 0; }
            echo -e "  ${CYAN}→${NC} $(compose_cmd_text) restart"
            compose restart || {
                echo -e "  ${RED}✗${NC} Restart failed — see the output above."; return 1; }
            wait_for_odoo
            ;;
        b) return 0 ;;
        *) invalid_choice; return 0 ;;
    esac
    echo ""
    echo "  Now: Odoo $(svc_state "$ODOO_SVC"), database $(db_state), nginx $(svc_state nginx)"
}

# ── 13.2) Databases — backup / restore / delete ─
menu_db_admin() {
    echo -e "${CYAN}${BOLD}Databases${NC}"
    echo ""
    if [ "$(db_state)" != "running" ]; then
        echo -e "  ${RED}✗${NC} $(db_down_text "$(services_hint)")"
        return 1
    fi
    echo -e "  ${BOLD}In PostgreSQL:${NC}"
    list_dbs_sized | sed 's/^/    • /' | grep . || echo "    (none)"
    echo ""
    echo -e "  ${BOLD}Filestores on disk:${NC}"
    list_filestores | sed 's/^/    • /' | grep . || echo "    (none)"
    echo ""
    echo "  A tenant is BOTH: the database holds the records, the filestore"
    echo "  holds the attachments. A snapshot always carries the pair."
    echo ""
    echo "  1) Backup     — save a database + filestore into backups/"
    echo "  2) Restore    — put a snapshot back"
    echo "  3) Delete     — remove a database and/or its filestore"
    echo "  4) Duplicate  — copy one database into new ones (training copies)"
    echo "  5) Create     — fresh empty database(s) for a domain"
    echo "  b) Back"
    echo "  x) Exit"
    ask_choice "1-5"
    case "$CHOICE" in
        1) menu_db_backup ;;
        2) menu_db_restore ;;
        3) menu_db_delete ;;
        4) menu_duplicate_db ;;
        5) menu_db_create ;;
        b) return 0 ;;
        *) invalid_choice ;;
    esac
}

# A database made from the command line starts with the login admin and the
# password admin, and it answers on its domain the moment Odoo is back. These
# two give admin a random password before that, while Odoo is still stopped.
# The statement goes to the Odoo shell on stdin, never on a command line.
# The fingerprint (never the stored value itself) tells whether it changed.
db_admin_fingerprint() {  # db_admin_fingerprint DB
    db_exec psql -U "$DB_USER" -d "$1" -Atc \
        "SELECT md5(password) FROM res_users WHERE login = 'admin'" </dev/null 2>/dev/null | tr -d '[:space:]' || true
}

# Prints the new password; returns 1, printing nothing, when it was not set.
db_randomize_admin() {  # db_randomize_admin DB
    local pw before after
    pw=$(openssl rand -hex 12 2>/dev/null || head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')
    [ "${#pw}" -ge 24 ] || return 1
    before=$(db_admin_fingerprint "$1")
    printf '%s\n' "env.ref('base.user_admin').password = '$pw'" "env.cr.commit()" \
        | compose run --rm -T --no-deps "$ODOO_SVC" odoo shell -d "$1" --no-http >/dev/null 2>&1 || return 1
    after=$(db_admin_fingerprint "$1")
    { [ -n "$after" ] && [ "$after" != "$before" ]; } || return 1
    printf '%s' "$pw"
}

# ── 13.2.5) Create empty database(s) ──────────
# Adding a domain deliberately creates nothing; this is where an empty tenant
# comes from when it is not being restored or duplicated.
menu_db_create() {
    echo -e "${CYAN}${BOLD}Create empty database(s)${NC}"
    echo ""
    echo "  A fresh Odoo database, no demo data. Its first login is admin with a"
    echo "  random password, shown once when the database is ready."
    echo "  Name it after the domain's first label so dbfilter routes to it:"
    echo "  training.pheoc.com → 'training'."
    echo ""
    echo "  Existing:"
    list_dbs | sed 's/^/    • /' | grep . || echo "    (none)"
    echo ""
    read -r -a NAMES -p "  New database name(s), space-separated (empty to cancel): "
    [ "${#NAMES[@]}" -eq 0 ] && { echo "  Cancelled."; return 0; }

    local n GOOD=()
    for n in "${NAMES[@]}"; do
        if ! valid_db_name "$n"; then
            echo -e "  ${RED}✗${NC} '$n' is not a valid database name — skipping"; continue
        fi
        if db_exists "$n"; then
            echo -e "  ${RED}✗${NC} '$n' already exists — skipping"; continue
        fi
        printf '%s\n' "${GOOD[@]:-}" | grep -qx "$n" && continue   # typed twice
        GOOD+=("$n")
    done
    [ "${#GOOD[@]}" -eq 0 ] && { echo "  Nothing to create."; return 1; }

    echo ""
    echo "  Will create: ${GOOD[*]}"
    echo -e "  ${YELLOW}!${NC} Odoo is stopped while they are created (a minute or two each),"
    echo "     so no web request can race the creation. Every tenant is offline"
    echo "     for that time."
    read -r -p "  Continue? [y/N]: " OK
    [[ "${OK:-N}" =~ ^[Yy]$ ]] || { echo "  Cancelled."; return 0; }

    compose stop "$ODOO_SVC" >/dev/null
    local FAILED=() MADE=() LOGINS=() DEFAULT_PW=() PW
    for n in "${GOOD[@]}"; do
        echo ""
        echo -e "  ${CYAN}→${NC} $(compose_cmd_text) run --rm $ODOO_SVC odoo -d $n -i base --without-demo=all"
        if compose run --rm -T --no-deps "$ODOO_SVC" odoo -d "$n" -i base --without-demo=all --stop-after-init </dev/null; then
            echo -e "  ${GREEN}✓${NC} '$n' created"
            MADE+=("$n")
            # Before Odoo is back: the database must never answer with admin/admin.
            if PW=$(db_randomize_admin "$n"); then
                LOGINS+=("$n|$PW")
            else
                DEFAULT_PW+=("$n")
            fi
        else
            echo -e "  ${RED}✗${NC} '$n' failed — see the output above."
            FAILED+=("$n")
        fi
    done
    if [ "$EPHEM_MODE" = dev-multi ]; then
        compose up -d "$ODOO_SVC" >/dev/null     # only this instance, not ones stopped on purpose
    else
        compose up -d >/dev/null
    fi
    wait_for_odoo

    echo ""
    [ "${#MADE[@]}" -gt 0 ] && echo -e "  ${GREEN}✓ Created:${NC} ${MADE[*]}"
    [ "${#FAILED[@]}" -gt 0 ] && echo -e "  ${RED}✗ Failed:${NC} ${FAILED[*]}"
    [ "${#MADE[@]}" -eq 0 ] && return 1
    if [ "${#LOGINS[@]}" -gt 0 ]; then
        echo ""
        echo "  First login of each new database. Shown here once and kept nowhere:"
        local row
        for row in "${LOGINS[@]}"; do
            printf '    %-24s login %badmin%b   password %b%s%b\n' "${row%%|*}" "$BOLD" "$NC" "$BOLD$GREEN" "${row#*|}" "$NC"
        done
    fi
    if [ "${#DEFAULT_PW[@]}" -gt 0 ]; then
        echo ""
        echo -e "  ${RED}✗ Still on the password admin:${NC} ${DEFAULT_PW[*]}"
        echo "     The random password could not be set, and the database already"
        echo "     answers on its domain: log in as admin / admin NOW and change it."
    fi
    echo ""
    echo "  Secure each one at first login:"
    echo "    • change the admin password to one of your own"
    echo "    • enable two-factor authentication for admin"
    echo "    • Settings → General Settings → Customer Account: 'On invitation'"
    # The server now has a database, and this menu made it: the manager in the
    # browser is not needed for it, and while it is open it lists every
    # database to anyone and takes the master password from the internet.
    # setup.sh asks the same thing, but only the next time someone runs it.
    if [ "$EPHEM_MODE" = server ] && [ "$(env_get ODOO_LIST_DB)" != False ]; then
        echo ""
        echo -e "  ${YELLOW}!${NC} The database manager in the browser (/web/database/manager) is still open:"
        echo "     it lists the databases of this server to anyone, and can create, drop and"
        echo "     download them with the master password alone."
        local LOCK
        read -r -p "  Disable it now (recommended)? [Y/n]: " LOCK
        if [[ "${LOCK:-Y}" =~ ^[Nn]$ ]]; then
            echo "  Left enabled. Disable it later from the Database manager item of this menu."
        else
            db_manager_set False
            echo -e "  ${GREEN}✓${NC} Disabled."
        fi
    fi
}

# ── 13.2.1) Backup ────────────────────────────
menu_db_backup() {
    echo -e "${CYAN}${BOLD}Backup${NC}"
    echo ""
    echo "  Each snapshot is its own folder: backups/<database>_<timestamp>/,"
    echo "  holding database.sql.gz + filestore.tar.gz. The Restore menu reads"
    echo "  these folders back."
    echo ""
    echo "  (Menu item $(backup_item) is the different, whole-server job: every database at"
    echo "   once, encrypted, with retention — that is the one for cron.)"
    echo ""
    echo "  Keeping the newest $(env_get SNAPSHOT_KEEP | grep . || echo 10) snapshot(s) per database;"
    echo "  older ones are pruned automatically (SNAPSHOT_KEEP in .env, 0 = off)."
    echo ""
    echo "  1) Back up one database (+ its filestore)"
    echo "  2) Back up every database"
    echo "  b) Back"
    echo "  x) Exit"
    ask_choice "1-2"
    case "$CHOICE" in
        1)
            pick_db "Database to snapshot" || return 0
            local DB="$PICKED_DB"
            echo ""
            snapshot_create "$DB"
            ;;
        2)
            local DBS OK=0 BAD=0 d
            DBS=$(list_dbs)
            [ -z "$DBS" ] && { echo "  No databases to back up."; return 0; }
            for d in $DBS; do
                echo ""
                if snapshot_create "$d"; then OK=$((OK + 1)); else BAD=$((BAD + 1)); fi
            done
            echo ""
            echo -e "  ${GREEN}✓${NC} $OK snapshot(s) written to backups/"
            [ "$BAD" -gt 0 ] && echo -e "  ${RED}✗${NC} $BAD failed — see the output above."
            ;;
        b) return 0 ;;
        *) invalid_choice ;;
    esac
}

# ── 13.2.2) Restore ───────────────────────────
menu_db_restore() {
    # Wrapper so the decrypted plaintext of an encrypted run is removed on
    # EVERY exit path, including a cancel half way through.
    AGE_STAGE=""
    local rc=0
    _menu_db_restore_body || rc=$?
    if [ -n "${AGE_STAGE:-}" ] && [ -d "$AGE_STAGE" ]; then
        rm -rf "$AGE_STAGE"
        echo "  (decrypted files removed from backups/)"
    fi
    return "$rc"
}

_menu_db_restore_body() {
    echo -e "${CYAN}${BOLD}Restore${NC}"
    echo ""
    # A run killed with Ctrl-C can strand decrypted dumps. Sweep anything left
    # over from more than an hour ago before showing the list.
    find "$BACKUP_DIR" -maxdepth 1 -type d -name '.age_unpack_*' -mmin +60 \
        -exec rm -rf {} + 2>/dev/null

    local -a ROWS=()
    local line
    while IFS= read -r line; do [ -n "$line" ] && ROWS+=("$line"); done \
        < <(restore_sources | sort -t'|' -k1,1nr | head -100)

    local i n kind db created size sqlf tarf what C
    if [ "${#ROWS[@]}" -eq 0 ]; then
        echo "  Nothing restorable in backups/ yet."
    else
        printf "  %3s  %-22s %-17s %7s  %s\n" "#" "DATABASE" "CREATED" "SIZE" "SOURCE"
    fi
    for i in "${!ROWS[@]}"; do
        IFS='|' read -r n kind db created size sqlf tarf <<< "${ROWS[$i]}"
        case "$kind" in
            snap) what="snapshot"
                  [ -n "$sqlf" ] && [ -n "$tarf" ] && what="snapshot · database + filestore"
                  [ -n "$sqlf" ] && [ -z "$tarf" ] && what="snapshot · database only"
                  [ -z "$sqlf" ] && what="snapshot · filestore only" ;;
            auto) what="automated backup"
                  [ -n "$tarf" ] && what="automated backup · + filestore"
                  [ -z "$tarf" ] && what="automated backup · database only" ;;
            age)  what="encrypted run · needs your key file" ;;
        esac
        printf "  %3d) %-22s %-17s %7s  %s\n" "$((i + 1))" "$db" "$created" "$size" "$what"
    done
    echo ""
    [ "${#ROWS[@]}" -gt 0 ] && echo "  Newest first (100 max)."
    echo "  Or paste a PATH to restore from somewhere else — a snapshot folder"
    echo "  copied off another server, a folder of dumps, or a single .sql.gz."
    echo ""
    read -r -p "  Number or path (empty to cancel): " N
    [ -z "${N:-}" ] && { echo "  Cancelled."; return 0; }

    local SQLF TARF SRC TGT FROM
    if printf '%s' "$N" | grep -Eq '^[0-9]+$'; then
        if [ "$N" -lt 1 ] || [ "$N" -gt "${#ROWS[@]}" ]; then
            echo -e "  ${RED}✗${NC} Pick a number between 1 and ${#ROWS[@]}, or paste a path."
            return 1
        fi
        IFS='|' read -r n kind db created size sqlf tarf <<< "${ROWS[$((N - 1))]}"
        echo ""
        if [ "$kind" = age ]; then
            age_unpack "$sqlf" || return 1
            SQLF="$RS_SQL"; TARF="$RS_TAR"; SRC="$RS_DB"
            FROM="$(basename "$sqlf") (decrypted)"
        else
            SQLF="$sqlf"; TARF="$tarf"; SRC="$db"
            FROM="backups/$(basename "${sqlf:-$tarf}")"
            [ "$kind" = snap ] && FROM="backups/$(basename "$(dirname "$sqlf")")"
        fi
    else
        echo ""
        resolve_external_path "$N" || return 1
        SQLF="$RS_SQL"; TARF="$RS_TAR"; SRC="$RS_DB"
        FROM="$N"
        echo -e "  ${GREEN}✓${NC} Found:"
        [ -n "$SQLF" ] && echo "     database:  $SQLF" || echo "     database:  (none)"
        [ -n "$TARF" ] && echo "     filestore: $TARF" || echo "     filestore: (none)"
    fi

    echo ""
    echo "  Restoring from: $FROM"
    if [ -n "$SRC" ]; then
        read -r -p "  Restore into database name [$SRC]: " TGT
        TGT="${TGT:-$SRC}"
    else
        read -r -p "  Restore into database name (required): " TGT
        [ -z "${TGT:-}" ] && { echo "  Cancelled."; return 0; }
    fi
    if ! valid_db_name "$TGT"; then
        echo -e "  ${RED}✗${NC} '$TGT' is not a valid database name (letters, digits, . _ -)."
        return 1
    fi

    # Is anything already sitting at the target? That turns a restore into an
    # overwrite, which gets the full destructive gate.
    local EX_DB=no EX_FS=no MODE="" ODOO_SH_SVC
    ODOO_SH_SVC=$(fs_svc_for "$TGT")
    db_exists "$TGT" && EX_DB=yes
    odoo_sh "test -d $FILESTORE/$TGT" >/dev/null 2>&1 && EX_FS=yes

    if [ "$EX_DB" = no ] && [ "$EX_FS" = no ]; then
        echo ""
        echo "  Nothing exists at '$TGT' yet — this creates it."
        read -r -p "  Restore now? [y/N]: " C
        [[ "${C:-N}" =~ ^[Yy]$ ]] || { echo "  Cancelled."; return 0; }
    else
        echo ""
        echo -e "  ${YELLOW}!${NC} '$TGT' already exists — restoring REPLACES it."
        if   [ "$EX_DB" = yes ] && [ "$EX_FS" = yes ]; then MODE=both
        elif [ "$EX_DB" = yes ];                       then MODE=db
        else                                                MODE=filestore; fi
        confirm_destructive "$TGT" "$MODE" overwrite || return 0
    fi

    echo ""
    snapshot_restore "$SQLF" "$TARF" "$SRC" "$TGT" || return 1
    echo ""
    echo -e "  ${GREEN}✓${NC} Restore complete: '$TGT'"
    echo -e "  ${YELLOW}!${NC} This is a MOVE, not a copy: the database keeps its original"
    echo "     identity (database.uuid) and everything in it — scheduled actions,"
    echo "     outgoing mail servers, payment credentials. If the source server"
    echo "     is still running this tenant, both will now act as the same"
    echo "     database. Shut the old one down, or expect duplicate emails."
    restored_logins_check "$TGT"
    offer_odoo_restart
}

# ── 13.2.3) Delete ────────────────────────────
menu_db_delete() {
    echo -e "${CYAN}${BOLD}Delete${NC}"
    echo ""
    echo -e "  ${RED}!${NC} Nothing is deleted here without a snapshot being written first."
    echo "     If the snapshot fails, the delete is refused."
    echo ""
    echo "  1) Delete a database AND its filestore"
    echo "  2) Delete a database only (leaves the filestore)"
    echo "  3) Delete a filestore only (leaves the database)"
    echo "  b) Back"
    echo "  x) Exit"
    ask_choice "1-3"
    local A="$CHOICE"
    case "$A" in 1|2|3) ;; b) return 0 ;; *) invalid_choice; return 0 ;; esac

    echo ""
    pick_db "Database to delete" || return 0
    local DB="$PICKED_DB"

    # Snapshot BEFORE the warnings: the operator should be looking at a
    # written, verified backup while deciding, not at a promise of one.
    echo -e "  ${CYAN}→${NC} Taking a snapshot first..."
    if ! snapshot_create "$DB"; then
        echo ""
        echo -e "  ${RED}✗${NC} Snapshot failed — refusing to delete. Nothing was changed."
        return 1
    fi
    echo ""
    echo "  Recoverable from: backups/${SNAPSHOT_DIR##*/}  (Restore menu, option 2)"

    case "$A" in
        1)
            confirm_destructive "$DB" both || return 0
            drop_database "$DB" || return 1
            delete_filestore "$DB"
            offer_odoo_restart
            ;;
        2)
            confirm_destructive "$DB" db || return 0
            drop_database "$DB" || return 1
            echo -e "  ${YELLOW}!${NC} The filestore for '$DB' is still on disk — option 3 removes it."
            offer_odoo_restart
            ;;
        3)
            confirm_destructive "$DB" filestore || return 0
            delete_filestore "$DB" || return 1
            ;;
    esac
}

# Odoo caches a registry per database; after dropping one, a restart clears
# the stale entry (and any worker still holding it).
offer_odoo_restart() {
    [ "$(svc_state "$ODOO_SVC")" = "running" ] || return 0
    echo ""
    read -r -p "  Restart Odoo to clear its cached registry? [Y/n]: " R
    [[ "${R:-Y}" =~ ^[Nn]$ ]] && return 0
    svc_restart "$ODOO_SVC" && wait_for_odoo
}

# ── 13.4) RPC endpoints ───────────────────────
# /xmlrpc and /jsonrpc take a password straight from the request: no login
# page, no CSRF, no second factor, and the web client never uses them. They
# stay blocked at nginx unless a system has to call in. Two settings in
# .env, both rendered into the server blocks so they survive adding or
# removing domains (a hand edit to active.conf does not):
#   NGINX_RPC_OPEN    domains whose RPC is open to everyone (per tenant)
#   NGINX_RPC_ALLOW   the server-wide default for every other domain
menu_rpc() {
    if [ "$(server_access)" = proxy ]; then
        # One domain, served by the nginx on the proxy machine: the
        # server-wide default is the whole choice, rendered into its config.
        echo -e "${CYAN}${BOLD}RPC endpoints${NC} (/xmlrpc, /jsonrpc), on your proxy"
        echo ""
        echo "  $(env_get PROXY_DOMAIN): $(rpc_domain_state "$(env_get PROXY_DOMAIN)")"
        echo "  Written into $(proxy_conf_path "$(env_get PROXY_DOMAIN)") (nginx)"
        echo "  and its .apache.conf twin, in force once your proxy loads it."
        echo ""
        menu_rpc_default
        return 0
    fi
    nginx_in_use || return 0
    echo -e "${CYAN}${BOLD}RPC endpoints${NC} (/xmlrpc, /jsonrpc)"
    echo ""
    if [ ! -f nginx/active.conf ]; then
        echo -e "  ${RED}✗${NC} nginx/active.conf not found, run setup.sh first."
        return 1
    fi
    local d OPEN; OPEN=$(rpc_open_domains 2>/dev/null)
    if ssl_is_configured; then
        echo -e "  ${BOLD}Per domain:${NC}"
        while IFS= read -r d; do
            [ -n "$d" ] && printf '    %-40s %s\n' "$d" "$(rpc_domain_state "$d")"
        done < <(active_domains)
        local SERVED=(); mapfile -t SERVED < <(active_domains)
        for d in $OPEN; do
            in_list "$d" "${SERVED[@]:-}" || printf '    %-40s %s\n' "$d" "in NGINX_RPC_OPEN but not served here"
        done
    else
        echo "  HTTP-only server: one server block answers for every hostname, so"
        echo "  only the server-wide setting applies."
    fi
    echo ""
    echo "  Server-wide default: $(rpc_state_text)"
    if ! rpc_block_present; then
        echo -e "  ${YELLOW}!${NC} The live nginx config has no RPC block yet (it predates the"
        echo "     hardening), so nothing is blocked right now. Any choice below"
        echo "     re-renders it."
    fi
    echo ""
    echo "  Odoo's own web client never calls these, so blocking them costs"
    echo "  browser users nothing. They accept a password straight from the"
    echo "  request (no login page, no CSRF, no second factor), which makes"
    echo "  them the first target for password guessing. Open a domain only"
    echo "  while something has to call in, and block it again afterwards."
    echo ""
    echo "  1) Open RPC for domain(s)        everyone may call that tenant's RPC"
    echo "  2) Block RPC for domain(s)       back to the server-wide default"
    echo "  3) Server-wide default           block / allow addresses / allow everyone"
    echo "  b) Back"
    echo "  x) Exit"
    ask_choice "1-3"
    case "$CHOICE" in
        1) menu_rpc_open ;;
        2) menu_rpc_close ;;
        3) menu_rpc_default ;;
        b) return 0 ;;
        *) invalid_choice ;;
    esac
}

menu_rpc_open() {
    if ! ssl_is_configured; then
        echo -e "  ${RED}✗${NC} Per-domain RPC needs HTTPS (one server block per domain)."
        echo "     On this HTTP-only server use 3) Server-wide default."
        return 1
    fi
    local d SERVED=() NEW=() ADDED=()
    mapfile -t SERVED < <(active_domains)
    for d in $(rpc_open_domains 2>/dev/null); do NEW+=("$d"); done
    echo "  Served now:"
    printf '    • %s\n' "${SERVED[@]}"
    echo ""
    echo -e "  ${YELLOW}!${NC} On an open domain every address on the internet can try passwords"
    echo "     against that tenant's /xmlrpc/2/common, throttled only by the"
    echo "     general rate limit. Block it again when the job is done."
    echo ""
    read -r -a DOMS -p "  Domain(s) to open, space separated (empty to cancel): "
    [ "${#DOMS[@]}" -eq 0 ] && { echo "  Cancelled."; return 0; }
    for d in "${DOMS[@]}"; do
        d="${d%,}"; [ -z "$d" ] && continue
        if ! in_list "$d" "${SERVED[@]}"; then
            echo -e "  ${RED}✗${NC} $d is not served here, skipping"; continue
        fi
        if in_list "$d" "${NEW[@]:-}"; then
            echo -e "  ${YELLOW}!${NC} $d is already open"; continue
        fi
        NEW+=("$d"); ADDED+=("$d")
    done
    [ "${#ADDED[@]}" -eq 0 ] && { echo "  Nothing to open."; return 0; }
    rpc_apply NGINX_RPC_OPEN "${NEW[*]}"
}

menu_rpc_close() {
    local d OPEN=() KEEP=() DROPPED=()
    for d in $(rpc_open_domains 2>/dev/null); do OPEN+=("$d"); done
    if [ "${#OPEN[@]}" -eq 0 ]; then
        echo "  No domain is open per domain; the server-wide default applies everywhere."
        return 0
    fi
    echo "  Open per domain now:"
    printf '    • %s\n' "${OPEN[@]}"
    echo ""
    read -r -a DOMS -p "  Domain(s) to block again, or 'all' (empty to cancel): "
    [ "${#DOMS[@]}" -eq 0 ] && { echo "  Cancelled."; return 0; }
    local WANT=()
    for d in "${DOMS[@]}"; do d="${d%,}"; [ -n "$d" ] && WANT+=("$d"); done
    if [ "${WANT[0]:-}" = all ]; then
        DROPPED=("${OPEN[@]}")
    else
        for d in "${OPEN[@]}"; do
            if in_list "$d" "${WANT[@]:-}"; then DROPPED+=("$d"); else KEEP+=("$d"); fi
        done
        for d in "${WANT[@]:-}"; do
            [ -n "$d" ] && ! in_list "$d" "${OPEN[@]}" \
                && echo -e "  ${YELLOW}!${NC} $d is not open per domain, skipping"
        done
    fi
    [ "${#DROPPED[@]}" -eq 0 ] && { echo "  Nothing to change."; return 0; }
    rpc_apply NGINX_RPC_OPEN "${KEEP[*]:-}"
}

menu_rpc_default() {
    echo -e "${BOLD}Server-wide default${NC} (every domain not listed as open)"
    echo ""
    echo "  Current: $(rpc_state_text)"
    echo ""
    echo "  1) Block for everyone (recommended)"
    echo "  2) Allow specific addresses only"
    echo "  3) Allow everyone"
    echo "  b) Back"
    echo "  x) Exit"
    ask_choice "1-3"
    local NEW a ADDRS=() GOOD=()
    case "$CHOICE" in
        1) NEW="" ;;
        2)
            echo "  IPv4 or IPv6 addresses, or CIDR ranges, space separated:"
            echo "    203.0.113.55 10.20.0.0/16"
            read -r -a ADDRS -p "  Addresses (empty to cancel): "
            [ "${#ADDRS[@]}" -eq 0 ] && { echo "  Cancelled."; return 0; }
            for a in "${ADDRS[@]}"; do
                a="${a%,}"
                [ -z "$a" ] && continue
                if valid_rpc_addr "$a"; then
                    in_list "$a" "${GOOD[@]:-}" || GOOD+=("$a")
                else
                    echo -e "  ${RED}✗${NC} '$a' is not an IP address or CIDR range, skipping"
                fi
            done
            [ "${#GOOD[@]}" -eq 0 ] && { echo "  No valid address given, nothing changed."; return 1; }
            NEW="${GOOD[*]}"
            ;;
        3)
            echo -e "  ${YELLOW}!${NC} Every address on the internet can then try passwords against"
            echo "     /xmlrpc/2/common on every domain, throttled only by the general"
            echo "     rate limit. To open one tenant, use 1) Open RPC for domain(s)."
            read -r -p "  Open the RPC endpoints to everyone, on every domain? [y/N]: " C
            [[ "${C:-N}" =~ ^[Yy]$ ]] || { echo "  Cancelled."; return 0; }
            NEW="all"
            ;;
        b) return 0 ;;
        *) invalid_choice; return 0 ;;
    esac
    rpc_apply NGINX_RPC_ALLOW "$NEW"
}

rpc_apply() {  # rpc_apply KEY VALUE — nginx_setting_apply, then the RPC state
    local OPEN
    nginx_setting_apply "$1" "$2" || return 1
    echo -e "  ${GREEN}✓${NC} Server-wide default: $(rpc_state_text)"
    OPEN=$(rpc_open_domains 2>/dev/null)
    [ -n "$OPEN" ] && echo -e "  ${GREEN}✓${NC} Open per domain: $OPEN"
    return 0
}

# ── 13) Advanced ──────────────────────────────
menu_advanced() {
    echo -e "${CYAN}${BOLD}Advanced${NC}"
    echo ""
    echo -e "  ${YELLOW}!${NC} These act on the whole server, and the database tools delete data"
    echo "     permanently. Everything routine lives in the main menu."
    echo ""
    echo "  1) Services — Odoo start / stop / restart, nginx restart"
    echo "  2) Databases — backup / restore / delete / duplicate"
    echo "  3) Web database manager — enable/disable"
    echo "  4) RPC endpoints (/xmlrpc, /jsonrpc): block / allow"
    echo "  5) Database routing — which database answers which domain (dbfilter)"
    echo "  6) Local basemap: the maps draw from a file on this server"
    echo "  7) Workers and scheduled jobs: check the load, change them"
    echo "  8) Document converter (ePHEM AI's reader of old Office files): install / remove"
    echo "  9) Automatic updates of this server: security updates, restart time"
    echo "  b) Back"
    echo "  x) Exit"
    ask_choice "1-9"
    case "$CHOICE" in
        1) menu_service ;;
        2) menu_db_admin ;;
        3) menu_db_manager ;;
        4) menu_rpc ;;
        5) menu_dbfilter ;;
        6) menu_basemap ;;
        7) menu_capacity ;;
        8) menu_office ;;
        9) menu_host_updates ;;
        b) return 0 ;;
        *) invalid_choice ;;
    esac
}

# ══════════════════════════════════════════════
# Developer menus (demo, dev, dev-multi)
# ══════════════════════════════════════════════

# One line per instance: state, port, branch of the ePHEM clone (+N = other
# sources in the folder), uncommitted work, last commit.
instances_table() {
    local n st dirty
    printf "  %-5s %-14s %-6s %-34s %-10s %s\n" "NAME" "STATE" "PORT" "BRANCH" "CHANGES" "LAST COMMIT"
    for n in "${INSTANCES[@]}"; do
        st=$(svc_detail "odoo_$n")
        dirty=$(inst_dirty_count "$n")
        if [ "$dirty" -gt 0 ]; then dirty="$dirty file(s)"; else dirty="clean"; fi
        printf "  %-5s %-14s %-6s %-34s %-10s %s\n" "$n" "$st" "$(inst_port "$n")" "$(inst_branch_label "$n")" "$dirty" "$(inst_last_commit "$n")"
    done
}

image_summary() {  # "abc123def456, built 2026-09-01" or "(not pulled yet)"
    docker image inspect -f '{{.Id}} created {{.Created}}' "$(stack_image)" 2>/dev/null \
        | sed 's/^sha256:\([0-9a-f]\{12\}\)[0-9a-f]* created \(..........\).*/\1, built \2/' \
        || echo "(not pulled yet)"
}

# Single modes: the ePHEM clone, or the folder itself while it is still the
# old layout, so the header reads right before the move.
single_core_dir() {
    if [ -d "$CORE_DIR" ]; then echo "$CORE_DIR"
    elif [ -d "$ADDONS_DIR" ]; then echo "$ADDONS_DIR"
    else echo "$EPHEM_ROOT/custom-addons"; fi
}
# "addons/ePHEM-core", or where the clone still is before the move.
single_core_label() {
    if [ -d "$CORE_DIR" ]; then echo "$ADDONS_NAME/$CORE_NAME"
    elif [ -d "$ADDONS_DIR" ]; then echo "$ADDONS_NAME (old layout)"
    else echo "custom-addons (old layout)"; fi
}
inst_core_label() {  # inst_core_label N
    if [ -d "$EPHEM_ROOT/odca$1/$CORE_NAME" ]; then echo "odca$1/$CORE_NAME"; else echo "odca$1 (old layout)"; fi
}
single_extra_sources() {
    local n; n=$(addons_source_count "$ADDONS_DIR")
    [ "${n:-0}" -gt 1 ] && echo " (+$((n - 1)) more source(s))"
    return 0
}

# ── 1) Status (developer) ─────────────────────
menu_status_local() {
    echo -e "${CYAN}${BOLD}Status${NC}   $(ephem_mode_label)"
    echo ""
    if [ "$EPHEM_MODE" = dev-multi ]; then
        instances_table
        echo ""
        echo "  Pinned: instance $EPHEM_INSTANCE  ($ADDONS_NAME, $ODOO_URL, database $ODOO_DB)"
    else
        echo "  Odoo:    $(svc_detail "$ODOO_SVC")   $ODOO_URL"
        echo "  Addons:  $ADDONS_NAME/"
        sources_table "$ADDONS_DIR"
    fi
    echo "  Postgres: $(svc_detail db)"
    echo ""
    echo -e "${BOLD}Databases:${NC}"
    local dbs; dbs=$(list_dbs)
    if [ -n "$dbs" ]; then echo "$dbs" | sed 's/^/  • /'; else echo "  (none, or database not running)"; fi
    echo ""
    echo -e "${BOLD}App image:${NC}  $(stack_image)  $(image_summary)"
    echo -e "${BOLD}Disk:${NC}"
    df -h / | tail -1 | awk '{printf "  root: %s used of %s (%s)\n", $3, $2, $5}'
    echo ""
    local LEFT; LEFT=$(stack_leftovers)
    if [ -n "$LEFT" ]; then
        echo -e "${BOLD}Leftovers from another mode:${NC}"
        echo "$LEFT" | sed 's/^/  ! /'
        [ "$EPHEM_MODE" = dev-multi ] && echo "  Remove them from the Stack menu (6)."
        echo ""
    fi
    echo -e "${BOLD}Last backup:${NC}"
    # shellcheck disable=SC2012
    ls -t backups/*.age backups/*.gz 2>/dev/null | head -1 | xargs -r ls -lh | awk '{print "  " $NF " (" $5 ", " $6 " " $7 " " $8 ")"}'
    [ -z "$(ls backups/*.age backups/*.gz 2>/dev/null)" ] && echo "  no whole-server backup yet (menu 10)"
    local snap; snap=$(snapshot_list | head -1)
    if [ -n "$snap" ]; then
        echo "  newest snapshot: ${snap##*/} ($(manifest_get "$snap" created))"
    else
        echo "  no per-database snapshots yet (Databases → Backup)"
    fi
    echo ""
    echo -e "${BOLD}Docs:${NC}  README.md here   ·   https://github.com/borse/ephem_deployment_docker#readme   ·   https://github.com/borse/ePHEM"
}

# ── 2) Switch instance (dev-multi) ────────────
menu_switch_instance() {
    echo -e "${CYAN}${BOLD}Switch instance${NC}"
    echo ""
    instances_table
    echo ""
    read -r -p "  Instance to work on [${INSTANCES[*]}] (empty to keep $EPHEM_INSTANCE): " N
    [ -z "${N:-}" ] && return 0
    if ! inst_index "$N" >/dev/null; then
        echo -e "  ${RED}✗${NC} No instance named '$N'. Configured: ${INSTANCES[*]}"
        return 1
    fi
    stack_use_instance "$N"
    stack_pin_instance "$N"
    FS_SVC_CACHE=()
    echo -e "  ${GREEN}✓${NC} Instance $N: $ADDONS_NAME on $(inst_branch "$N"), $ODOO_URL, database $ODOO_DB (remembered in .env)"
}

# ── 12) PyCharm ───────────────────────────
# The same handoff setup.sh prints once at the end, reachable any time and
# with today's roster. The Git-root step is the one people miss: each
# odcaN/$CORE_NAME is its own clone, and PyCharm registers only the folder
# that was opened, so the others stay invisible to Git.
menu_pycharm() {
    echo -e "${CYAN}${BOLD}PyCharm${NC}"
    echo ""
    if is_wsl; then
        echo "  PyCharm runs on Windows and reaches these files over \\\\wsl.localhost,"
        echo "  so the paths below are the Windows spelling of the same folders."
        echo ""
    fi
    echo -e "  ${BOLD}Open the project${NC}   (File → Open)"
    echo "     $(host_path "$EPHEM_ROOT")"
    echo ""
    if [ "$EPHEM_MODE" = dev-multi ]; then
        echo -e "  ${BOLD}Register each instance's clone as its own Git root${NC}"
        echo "     Settings (Ctrl+Alt+S) → Version Control → Directory Mappings → +"
        echo "     one per line below, VCS = Git:"
        echo ""
        local n
        for n in "${INSTANCES[@]}"; do
            printf '       %b%s%b\n' "$BOLD$GREEN" "$(host_path "$EPHEM_ROOT/odca$n/$CORE_NAME")" "$NC"
        done
        echo ""
        echo "     An 'Unregistered VCS roots detected' banner does the same in one"
        echo "     click. The path ends in $CORE_NAME — the clone sits one level below"
        echo "     the folder the container mounts."
        echo ""
        echo "     The Git widget in the status bar then lists every clone. Switching"
        echo "     a branch or committing in one instance leaves the others alone, and"
        echo "     leaves this deploy repo alone too: odca*/ is in its .gitignore."
        echo ""
        echo "     Indexing all of them is heavy. To keep one instance fast, right-click"
        echo "     the others → Mark Directory as → Excluded: still full Git roots, just"
        echo "     not indexed."
    else
        echo -e "  ${BOLD}Register the ePHEM clone as a Git root${NC}"
        echo "     $ADDONS_NAME/ is ignored by this deploy repo, so PyCharm shows no Git"
        echo "     for it until the clone inside is mapped:"
        echo ""
        echo "     Settings (Ctrl+Alt+S) → Version Control → Directory Mappings → +"
        echo ""
        printf '       %b%s%b\n' "$BOLD$GREEN" "$(host_path "$ADDONS_DIR/$CORE_NAME")" "$NC"
        echo ""
        echo "     Commits there go to the ePHEM repository, never to this one."
    fi
    echo ""
    echo -e "  ${BOLD}Restart + logs as a run configuration${NC}"
    echo "     Run → Edit Configurations → + → Shell Script → 'Script path':"
    echo ""
    printf '       %b%s%b\n' "$BOLD$GREEN" "$(host_path "$EPHEM_ROOT/scripts/dev-logs.sh")" "$NC"
    echo ""
    if [ "$EPHEM_MODE" = dev-multi ]; then
        echo "     'Script options' is what differs per instance — the first word is the"
        echo "     instance, the rest is forwarded to Odoo:"
        echo ""
        for n in "${INSTANCES[@]}"; do
            printf "       odca%-4s →  Script options:  ${BOLD}%s -u eoc_signals${NC}\n" "$n" "$n"
        done
    else
        echo "     'Script options' is forwarded to Odoo, e.g. ${BOLD}-u eoc_signals${NC}, or empty"
        echo "     for a plain restart + log tail."
    fi
    echo ""
}

# ── 4) Restart + follow the log ───────────────
# scripts/dev-logs.sh is the same script PyCharm run configs use. Its tail
# ends with Ctrl-C, which brings the menu back.
menu_restart_logs_local() {
    echo -e "  ${CYAN}→${NC} bash scripts/dev-logs.sh ${EPHEM_INSTANCE:-}   (Ctrl-C ends the log tail and returns here)"
    echo ""
    run_interruptible bash scripts/dev-logs.sh ${EPHEM_INSTANCE:+"$EPHEM_INSTANCE"} || true
}

# ── 5) Update or install modules ──────────────
# Through scripts/dev-logs.sh: it stops the server, runs the one-shot
# odoo -u/-i, starts the server again and tails the log, which is where a
# failed update shows.
menu_modules_local() {
    echo -e "${CYAN}${BOLD}Update or install modules${NC}   ($ODOO_SVC, code from $ADDONS_NAME)"
    echo ""
    local db="$ODOO_DB" MODS="" FLAG="-u" n
    if [ -z "$db" ]; then
        echo "  Databases:"
        list_dbs | sed 's/^/    • /' | grep . || echo "    (none, or database not running)"
        read -r -p "  Database (empty to cancel): " db
        [ -z "${db:-}" ] && { echo "  Cancelled."; return 0; }
        valid_db_name "$db" || { echo -e "  ${RED}✗${NC} '$db' is not a valid database name."; return 1; }
    fi
    echo "  Database: $db"
    echo ""
    echo "  1) Update every module of $ADDONS_NAME/ installed on $db (ePHEM's eoc_*, ephem_*, cmp_*, and all of every other source)"
    echo "  2) Update specific modules"
    echo "  3) Install a module"
    echo "  b) Back"
    echo "  x) Exit"
    ask_choice "1-3"
    case "$CHOICE" in
        1)
            # The modules on disk (stack-lib addons_update_modules: ePHEM's
            # prefixed ones, everything of the other sources), kept to the
            # ones this database has installed. Names are letters, digits and
            # underscores only, so they go into the SQL as they are.
            local names; names=$(addons_update_modules "$ADDONS_DIR" | sort -u | sed "s/.*/'&'/" | paste -sd, -)
            if [ -z "$names" ]; then
                echo -e "  ${RED}✗${NC} No module found under $ADDONS_NAME/."
                return 1
            fi
            MODS=$(db_exec psql -U "$DB_USER" -d "$db" -t -A -c \
                "SELECT string_agg(name, ',' ORDER BY name) FROM ir_module_module
                  WHERE state = 'installed' AND name IN ($names);" \
                </dev/null 2>/dev/null | tr -d '\r')
            if [ -z "$MODS" ]; then
                echo -e "  ${RED}✗${NC} None of the modules of $ADDONS_NAME/ is installed on '$db', or the database is not reachable."
                return 1
            fi
            n=$(printf '%s' "$MODS" | tr ',' '\n' | grep -c .)
            echo "  $n module(s): $MODS" | fold -s -w 96 | sed '2,$s/^/     /'
            ;;
        2) read -r -p "  Modules to update, comma-separated: " MODS ;;
        3) read -r -p "  Module(s) to install, comma-separated: " MODS; FLAG="-i" ;;
        b) return 0 ;;
        *) invalid_choice; return 0 ;;
    esac
    MODS=$(printf '%s' "${MODS:-}" | tr -d ' ')
    [ -z "$MODS" ] && { echo "  Cancelled."; return 0; }
    if ! printf '%s' "$MODS" | grep -Eq '^[A-Za-z0-9_]+(,[A-Za-z0-9_]+)*$'; then
        echo -e "  ${RED}✗${NC} Module names: letters, digits and underscores, separated by commas."
        return 1
    fi
    echo ""
    echo -e "  ${CYAN}→${NC} bash scripts/dev-logs.sh ${EPHEM_INSTANCE:-} $FLAG $MODS -d $db   (Ctrl-C ends the log tail)"
    echo ""
    run_interruptible bash scripts/dev-logs.sh ${EPHEM_INSTANCE:+"$EPHEM_INSTANCE"} "$FLAG" "$MODS" -d "$db" || true
}

# ── 6) Stack: start / stop / recreate ─────────
menu_stack_local() {
    local what="Odoo"
    [ "$EPHEM_MODE" = dev-multi ] && what="instance $EPHEM_INSTANCE"
    echo -e "${CYAN}${BOLD}Stack${NC}"
    echo ""
    if [ "$EPHEM_MODE" = dev-multi ]; then
        instances_table
        echo ""
        echo "  Postgres (shared): $(svc_detail db)"
    else
        echo "  Odoo: $(svc_detail "$ODOO_SVC")      Postgres: $(svc_detail db)"
    fi
    echo ""
    echo "  1) Start $what                ($(compose_cmd_text) start $ODOO_SVC)"
    echo "  2) Stop $what                 ($(compose_cmd_text) stop $ODOO_SVC)"
    echo "  3) Restart $what, no log tail ($(compose_cmd_text) restart $ODOO_SVC)"
    if [ "$EPHEM_MODE" = dev-multi ]; then
        echo "  4) Recreate the whole stack from the roster   (bash scripts/dev-instances.sh up ${INSTANCES[*]})"
        echo "  5) Stop the whole stack, keep data            (bash scripts/dev-instances.sh down)"
        echo "  6) Clean up leftovers from single-instance mode"
        echo "  7) Change the roster: add or remove instances (bash scripts/dev-instances.sh up <names>)"
        echo "  8) Full reset: wipe every database and filestore, keep addons   (dev-instances.sh down -v)"
        echo "  b) Back"
        echo "  x) Exit"
        ask_choice "1-8"
    else
        echo "  4) Start everything                           ($(compose_cmd_text) up -d)"
        echo "  5) Stop everything, keep data                 ($(compose_cmd_text) down)"
        echo "  6) Full reset: wipe the database and filestore, keep addons   ($(compose_cmd_text) down -v)"
        echo "  b) Back"
        echo "  x) Exit"
        ask_choice "1-6"
    fi
    case "$CHOICE" in
        1)
            svc_start "$ODOO_SVC" || return 1
            wait_for_odoo
            ;;
        2)
            compose stop "$ODOO_SVC" && echo -e "  ${GREEN}✓${NC} $ODOO_SVC stopped (start it again with option 1)."
            ;;
        3)
            svc_restart "$ODOO_SVC" || return 1
            wait_for_odoo
            ;;
        4)
            if [ "$EPHEM_MODE" = dev-multi ]; then
                echo "  Regenerates docker-compose.dev-multi.yml and the odoo-N.conf files, then"
                echo "  recreates every container in the roster (the shared Postgres restarts"
                echo "  too). Databases, filestores and addons folders are kept."
                read -r -p "  Continue? [y/N]: " C
                [[ "${C:-N}" =~ ^[Yy]$ ]] || { echo "  Cancelled."; return 0; }
                bash scripts/dev-instances.sh up "${INSTANCES[@]}"
            else
                compose up -d && wait_for_odoo
            fi
            ;;
        5)
            read -r -p "  Stop every container (data is kept)? [y/N]: " C
            [[ "${C:-N}" =~ ^[Yy]$ ]] || { echo "  Cancelled."; return 0; }
            if [ "$EPHEM_MODE" = dev-multi ]; then
                bash scripts/dev-instances.sh down
            else
                compose down
            fi
            ;;
        6)
            if [ "$EPHEM_MODE" = dev-multi ]; then menu_stack_leftovers; else menu_stack_wipe; fi
            ;;
        7)
            [ "$EPHEM_MODE" = dev-multi ] || { invalid_choice; return 0; }
            menu_stack_roster
            ;;
        8)
            [ "$EPHEM_MODE" = dev-multi ] || { invalid_choice; return 0; }
            menu_stack_wipe
            ;;
        b) return 0 ;;
        *) invalid_choice ;;
    esac
}

# dev-multi: the single-instance override file and the ephem-app container
# from before the switch. Harmless until a plain `docker compose` loads them.
menu_stack_leftovers() {
    local LEFT; LEFT=$(stack_leftovers)
    if [ -z "$LEFT" ]; then echo -e "  ${GREEN}✓${NC} Nothing left over."; return 0; fi
    echo "$LEFT" | sed 's/^/  ! /'
    echo ""
    echo "  Removing them: the override file goes (setup.sh writes it again if you"
    echo "  ever go back to single-instance mode) and the ephem-app container is"
    echo "  deleted. Its data volume (odoo-data) is NOT touched."
    read -r -p "  Remove them? [y/N]: " C
    [[ "${C:-N}" =~ ^[Yy]$ ]] || { echo "  Cancelled."; return 0; }
    retire_single_override || true
    if docker container inspect ephem-app >/dev/null 2>&1; then
        docker rm -f ephem-app >/dev/null && echo -e "  ${GREEN}✓${NC} removed container ephem-app"
    fi
}

# dev-multi: the roster is whatever scripts/dev-instances.sh up was last
# given. A new list regenerates the compose file and the odoo-N.conf files
# and recreates the containers. An instance left out loses its container
# only: its database, data volume and odcaN/ folder stay on disk.
menu_stack_roster() {
    echo -e "${CYAN}${BOLD}Change the roster${NC}"
    echo ""
    instances_table
    echo ""
    echo "  Give the complete new list. Keep the existing names in their current"
    echo "  order: the position in the list gives the ports. A new name gets an"
    echo "  odcaN/ folder; add :branch to clone ePHEM into odcaN/$CORE_NAME"
    echo "  (4:$CORE_BRANCH), otherwise it starts empty. A name left out keeps its database, data"
    echo "  volume and folder, it just stops being part of the stack."
    echo ""
    read -r -p "  New roster [${INSTANCES[*]}] (Enter = cancel): " NEW
    [ -z "${NEW:-}" ] && { echo "  Cancelled."; return 0; }
    read -r -p "  Recreate the stack as: $NEW ? [y/N]: " C
    [[ "${C:-N}" =~ ^[Yy]$ ]] || { echo "  Cancelled."; return 0; }
    # shellcheck disable=SC2086  # the roster is a word list on purpose
    bash scripts/dev-instances.sh up $NEW || return 1
    # dev-instances.sh re-pins when the pinned instance left the roster.
    stack_init "$(env_get EPHEM_INSTANCE)" || echo -e "  ${YELLOW}!${NC} $STACK_ERROR"
    FS_SVC_CACHE=()
    echo -e "  ${GREEN}✓${NC} Roster is now: ${INSTANCES[*]}   (pinned: instance $EPHEM_INSTANCE)"
}

# The one place here that deletes data wholesale. Every other Stack item
# keeps the volumes; this drops all of them: every database and every
# filestore of this checkout. Addons folders are host folders and stay.
menu_stack_wipe() {
    local addons="addons/" dbs CONF
    [ "$EPHEM_MODE" = dev-multi ] && addons="The odcaN/ folders"
    echo -e "${CYAN}${BOLD}Full reset${NC}"
    echo ""
    echo -e "  ${RED}Deletes every database and filestore of this checkout${NC} (the postgres-data"
    echo "  and odoo-data volumes). $addons stay as they are, and so does .env."
    echo ""
    echo -e "${BOLD}Databases that go:${NC}"
    dbs=$(list_dbs)
    if [ -n "$dbs" ]; then echo "$dbs" | sed 's/^/  • /'; else echo "  (none listed, or the database is not running)"; fi
    echo ""
    echo "  Take a backup first if any of them matters: main menu $(backup_item), or Databases → Backup."
    read -r -p "  Type RESET to continue, anything else cancels: " CONF
    [ "${CONF:-}" = RESET ] || { echo "  Cancelled."; return 0; }
    if [ "$EPHEM_MODE" = dev-multi ]; then
        bash scripts/dev-instances.sh down -v || return 1
    else
        compose down -v || return 1
    fi
    echo -e "  ${GREEN}✓${NC} Volumes wiped, addons untouched. Start fresh: Stack → 4, then create the databases again."
}

# ── 7) Pull the app image ─────────────────────
menu_image_local() {
    echo -e "${CYAN}${BOLD}Update the app image${NC}   $(stack_image)"
    echo ""
    echo "  Now:  $(image_summary)"
    echo ""
    echo "  Pulls the newest image and recreates the Odoo container(s) on it."
    echo "  Databases, filestores and addons folders are untouched."
    [ "$EPHEM_MODE" = dev-multi ] && \
        echo "  Every instance in the roster is recreated and started, including ones stopped on purpose."
    read -r -p "  Continue? [y/N]: " C
    [[ "${C:-N}" =~ ^[Yy]$ ]] || { echo "  Cancelled."; return 0; }
    # A wrong-architecture image (Apple Silicon) is fixed before the pull, and
    # a failed pull is explained (WSL credential helper, registry, network).
    ensure_native_image_arch
    echo -e "  ${CYAN}→${NC} $(compose_cmd_text) pull && $(compose_cmd_text) up -d"
    # shellcheck disable=SC2046  # one service name per word (none = every service)
    docker_pull_with_diagnosis $(pull_services) || return 1
    compose up -d || { echo -e "  ${RED}✗${NC} See the output above."; return 1; }
    echo "  Now:  $(image_summary)"
    wait_for_odoo
    echo "  If the release includes module changes, run menu 5 next."
}

# ── 8) Doctor ─────────────────────────────────
# The tools first: a missing docker, compose, git or ssh, or a stopped
# daemon, explains most "nothing works" reports before any log is worth
# reading.
check_prereqs() {
    local ok=1
    echo -e "${CYAN}${BOLD}Prerequisites${NC}"
    if command -v docker >/dev/null 2>&1; then
        echo -e "  ${GREEN}✓${NC} docker     $(docker --version 2>/dev/null | awk '{print $3}' | tr -d ',')"
    else
        echo -e "  ${RED}✗${NC} docker not found: install Docker Engine or Docker Desktop"; ok=0
    fi
    if docker compose version >/dev/null 2>&1; then
        echo -e "  ${GREEN}✓${NC} compose    $(docker compose version --short 2>/dev/null)"
    else
        echo -e "  ${RED}✗${NC} docker compose v2 not found"; ok=0
    fi
    if command -v git >/dev/null 2>&1; then
        echo -e "  ${GREEN}✓${NC} git        $(git --version 2>/dev/null | awk '{print $3}')"
    else
        echo -e "  ${RED}✗${NC} git not found"; ok=0
    fi
    if command -v ssh >/dev/null 2>&1; then
        echo -e "  ${GREEN}✓${NC} ssh        present"
    else
        echo -e "  ${RED}✗${NC} ssh not found"; ok=0
    fi
    if docker info >/dev/null 2>&1; then
        echo -e "  ${GREEN}✓${NC} daemon     responding"
    else
        echo -e "  ${RED}✗${NC} Docker daemon not responding: is Docker running?"; ok=0
    fi
    echo ""
    [ "$ok" -eq 1 ]
}

menu_doctor_local() {
    check_prereqs || echo -e "  ${YELLOW}!${NC} Fix the missing prerequisite first; the log scan below may be empty."
    stack_doctor "$ODOO_SVC"
}

# ── Main menu, developer ──────────────────────
menu_main_local() {
    local st what
    while true; do
        echo ""
        st=$(svc_detail "$ODOO_SVC")
        case "$st" in
            running)       st="${GREEN}running${NC}" ;;
            "not created") st="${YELLOW}not created${NC}" ;;
            *)             st="${RED}$st${NC}" ;;
        esac
        echo -e "${BOLD}ePHEM developer menu${NC}   $(ephem_mode_label)"
        if [ "$EPHEM_MODE" = dev-multi ]; then
            what="instance $EPHEM_INSTANCE"
            echo -e "  Instance ${BOLD}$EPHEM_INSTANCE${NC}: $(inst_core_label "$EPHEM_INSTANCE") on $(inst_branch_label "$EPHEM_INSTANCE")   $ODOO_URL   ($st)"
        else
            what="Odoo"
            echo -e "  $(single_core_label) on $(src_branch "$(single_core_dir)")$(single_extra_sources)   $ODOO_URL   ($st)"
        fi
        echo ""
        printf "  1) %s\n" "Status"
        [ "$EPHEM_MODE" = dev-multi ] && \
        printf "  2) %-44s (%s)\n" "Switch instance" "bash old_manage.sh <name> does the same"
        if [ "$EPHEM_MODE" = dev-multi ]; then
        printf "  3) %-44s (%s)\n" "Addons: pull, switch branch, add a repository" "asks which odcaN/ first"
        else
        printf "  3) %s\n" "Addons ($ADDONS_NAME/): pull, switch branch, add a repository"
        fi
        printf "  4) %-44s (%s)\n" "Restart $what and follow the log" "scripts/dev-logs.sh ${EPHEM_INSTANCE:-}"
        printf "  5) %-44s (%s)\n" "Update or install modules" "scripts/dev-logs.sh ${EPHEM_INSTANCE:-} -u ..."
        printf "  6) %s\n" "Stack: start, stop, recreate, leftovers"
        printf "  7) %s\n" "Pull the latest app image and recreate"
        printf "  8) %s\n" "Doctor: prerequisites, then scan the log for known errors"
        printf "  9) %s\n" "Databases: backup, restore, delete, duplicate, create"
        printf " 10) %-44s (%s)\n" "Back up everything now" "scripts/backup.sh"
        printf " 11) %s\n" "Local basemap: the maps draw from a file here, offline too"
        printf " 12) %-44s (%s)\n" "PyCharm: paths, Git roots, run configurations" "copy/paste ready"
        printf "  x) %s\n" "Exit"
        echo ""
        ask_choice "1-12" "x"
        case "$CHOICE" in
            1)  menu_status_local ;;
            2)  if [ "$EPHEM_MODE" = dev-multi ]; then menu_switch_instance; else invalid_choice; fi ;;
            3)  menu_addons ;;
            4)  menu_restart_logs_local ;;
            5)  menu_modules_local ;;
            6)  menu_stack_local ;;
            7)  menu_image_local ;;
            8)  menu_doctor_local ;;
            9)  menu_db_admin ;;
            10) bash scripts/backup.sh; echo ""; ls -lht backups/ 2>/dev/null | head -5 ;;
            11) menu_basemap ;;
            12) menu_pycharm ;;
            b)  ;;
            *)  echo -e "${YELLOW}!${NC} Invalid choice: pick 1-12, or x to exit." ;;
        esac
    done
}

# ── Main menu, server ─────────────────────────
menu_main_server() {
    while true; do
        echo ""
        case "$(svc_state "$ODOO_SVC")" in
            running) STATE="${GREEN}running${NC}" ;;
            stopped) STATE="${RED}stopped${NC}" ;;
            *)       STATE="${YELLOW}not created${NC}" ;;
        esac
        echo -e "${BOLD}ePHEM production menu${NC}   ($STATE)"
        [ "$(server_access)" = direct ] && \
            echo "  Odoo on port $(direct_port), no nginx: items 2, 3 and 10 need nginx (bash setup.sh to switch or change the port)"
        [ "$(server_access)" = proxy ] && \
            echo "  Behind $(proxy_where): domains and SSL live there; 10 and Advanced → RPC rewrite its config file"
        echo "  1) Status & health"
        echo "  2) Manage domains — add / remove / certificates"
        echo "  3) SSL — set up HTTPS / show status"
        echo "  4) Update the ePHEM app image"
        echo "  5) Addons — pull / switch branch / add a repository"
        echo "  6) Update modules across databases"
        echo "  7) Back up now"
        echo "  8) Follow Odoo logs (Ctrl-C to stop)"
        echo "  9) Security check"
        echo " 10) Upload size limit (fix '413 Request Entity Too Large')"
        echo " 11) Advanced — service, databases, database manager, RPC endpoints, workers, document converter, server updates"
        echo "  x) Exit"
        echo ""
        ask_choice "1-11" "x"
        case "$CHOICE" in
            1)  menu_status ;;
            2)  menu_domains ;;
            3)  menu_ssl ;;
            4)  menu_update_app ;;
            5)  menu_addons ;;
            6)  bash scripts/update-modules.sh ;;
            7)  bash scripts/backup.sh; echo ""; ls -lht backups/ 2>/dev/null | head -5 ;;
            8)  run_interruptible compose logs -f --tail=100 "$ODOO_SVC" || true ;;
            9)  menu_security ;;
            10) menu_upload_limit ;;
            11) menu_advanced ;;
            0)  echo "Bye. Re-open anytime:  bash old_manage.sh"; exit 0 ;;   # old habit, still works
            b)  ;;
            *)  echo -e "${YELLOW}!${NC} Invalid choice: pick 1-11, or x to exit." ;;
        esac
    done
}

# ── Menu loop ─────────────────────────────────
if local_mode; then
    menu_main_local
else
    menu_main_server
fi
