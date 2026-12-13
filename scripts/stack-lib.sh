#!/bin/bash
# ──────────────────────────────────────────────
# ePHEM stack helpers (sourced by setup.sh, manage.sh and scripts/, never run)
#
# One checkout of this repo runs in exactly ONE of four modes, recorded in
# .env so every tool agrees on what it is managing:
#
#   EPHEM_MODE=server     production or staging: nginx + certbot + one Odoo
#   EPHEM_MODE=demo       local evaluation: one Odoo on :8069, no nginx
#   EPHEM_MODE=dev        one Odoo on :8069, addons/ mounted read-write
#   EPHEM_MODE=dev-multi  several Odoos (odca1/, odca2/, ...) on one Postgres
#
# setup.sh writes the key at the end of every successful run, and
# scripts/dev-instances.sh writes dev-multi whenever it brings a stack up.
# Installs made before the key existed are recognised from the files they
# left behind (ephem_mode_detect), so nothing has to be re-run.
#
# What the mode changes:
#
#   compose        which compose files are loaded. dev-multi adds the
#                  generated docker-compose.dev-multi.yml; the other modes add
#                  docker-compose.override.yml when it exists, which is what
#                  a plain `docker compose` picks up on its own.
#   ODOO_SVC etc.  the Odoo service, container, addons folder, config file,
#                  database, data volume and URL a tool acts on. In dev-multi
#                  these describe ONE instance (stack_use_instance); in every
#                  other mode they are the single 'odoo' service.
#
# Usage, from a script in the repo root or in scripts/:
#
#     source "$(dirname "$0")/scripts/stack-lib.sh"      # or ../scripts/stack-lib.sh
#     stack_init [instance] || echo "$STACK_ERROR"
#
# Every function here is safe under `set -euo pipefail`: the ones that can
# legitimately fail (inst_index, stack_init, retire_single_override,
# filestore_archive) are meant to be called inside `if` or with `|| ...`.
# ──────────────────────────────────────────────

EPHEM_ROOT="${EPHEM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

# SSH host keys (known_host_add): github.com is trusted only by its published fingerprints.
# shellcheck source=scripts/ssh-hostkeys-lib.sh
source "$EPHEM_ROOT/scripts/ssh-hostkeys-lib.sh"

# Only define colours the sourcing script has not defined already.
RED="${RED:-\033[0;31m}"
GREEN="${GREEN:-\033[0;32m}"
YELLOW="${YELLOW:-\033[1;33m}"
CYAN="${CYAN:-\033[0;36m}"
BOLD="${BOLD:-\033[1m}"
NC="${NC:-\033[0m}"

# ── .env ──────────────────────────────────────
# `|| true`: a key absent from .env must yield "", not kill a set -e script
# (grep exits 1 on no match).
env_get() { grep "^$1=" "$EPHEM_ROOT/.env" 2>/dev/null | cut -d'=' -f2- | xargs || true; }

# Without sed -i, which macOS's sed reads differently (it wants -i ''). The
# value goes through ENVIRON, not awk -v, so backslashes stay as typed; awk
# also ends a last line that had no newline. Rewritten in place (cat >) to
# keep the file's permissions.
set_env_key() {  # set_env_key KEY VALUE: update or append KEY=VALUE in .env
    local f="$EPHEM_ROOT/.env" tmp
    [ -f "$f" ] || touch "$f"
    tmp="$(mktemp)"
    K="$1" V="$2" awk '
        index($0, ENVIRON["K"] "=") == 1 { print ENVIRON["K"] "=" ENVIRON["V"]; done = 1; next }
        { print }
        END { if (!done) print ENVIRON["K"] "=" ENVIRON["V"] }' "$f" > "$tmp" && cat "$tmp" > "$f"
    rm -f "$tmp"
}

# ── Office converter ──────────────────────────
# OFFICE_CONVERTER in .env: 1 = the office converter (services office and
# office-gate) runs, 0 = it does not. Empty or absent means 1, so a server
# set up before the key keeps its converter. docker-compose.yml uses it as
# the scale of both services, which takes a number only.
office_converter_on() { [ "$(env_get OFFICE_CONVERTER)" != 0 ]; }

# A value docker compose cannot read ("off", "yes") stops every compose
# command with a cast error. Rewrite it as 0 or 1, and say so.
office_converter_normalize() {
    local v; v=$(env_get OFFICE_CONVERTER)
    case "$(printf '%s' "$v" | tr '[:upper:]' '[:lower:]')" in
        ""|0|1) ;;
        off|no|n|false|none)
            set_env_key OFFICE_CONVERTER 0
            echo -e "  ${YELLOW}!${NC} OFFICE_CONVERTER=$v in .env is not 1 or 0: now 0" ;;
        *)
            set_env_key OFFICE_CONVERTER 1
            echo -e "  ${YELLOW}!${NC} OFFICE_CONVERTER=$v in .env is not 1 or 0: now 1" ;;
    esac
    office_pull_policy_sync
}

# docker compose wants the image of a service even at scale 0: `up -d`
# downloads the office image (about 600 MB) on a server that said no to the
# converter, and when it cannot (no internet, a release without an office
# image) the whole command fails and nothing starts. OFFICE_PULL_POLICY=never,
# which docker-compose.yml reads, stops it looking for the image. Kept in
# step with OFFICE_CONVERTER here: never while the converter is off, empty
# (compose's own default) while it is on. Writes only when the two disagree.
office_pull_policy_sync() {
    local p; p=$(env_get OFFICE_PULL_POLICY)
    if office_converter_on; then
        [ "$p" != never ] || set_env_key OFFICE_PULL_POLICY ""
    else
        [ "$p" = never ] || set_env_key OFFICE_PULL_POLICY never
    fi
    return 0
}

# Turn the converter on (1) or off (0): both keys, never one without the other.
office_converter_set() {  # office_converter_set 0|1
    set_env_key OFFICE_CONVERTER "$1"
    office_pull_policy_sync
}

# The services to pull: none named (= every service) while the office
# converter runs, else every service but the converter and its gate (at
# scale 0 a plain `docker compose pull` would still download the image).
# Usage: docker compose pull $(pull_services [-f FILE …])   (compose files of
# the current mode when none are given)
pull_services() {
    office_converter_on && return 0
    if [ $# -gt 0 ]; then
        docker compose "$@" config --services 2>/dev/null
    else
        docker compose ${COMPOSE_FILES[@]+"${COMPOSE_FILES[@]}"} config --services 2>/dev/null
    fi | grep -vxE 'office|office-gate' || true
}

DB_USER="$(env_get POSTGRES_USER)"; DB_USER="${DB_USER:-odoo}"

# ── Host paths ────────────────────────────────
# True inside WSL (Docker is Docker Desktop on the Windows host).
is_wsl() {
    grep -qiE "microsoft|wsl" /proc/version 2>/dev/null || [ -n "${WSL_DISTRO_NAME:-}" ]
}

# A path as the host GUI (PyCharm) must type it. Under WSL the IDE runs on
# Windows and reaches WSL files over a \\wsl.localhost UNC path; elsewhere it
# sees the same POSIX path these scripts use.
host_path() {
    if is_wsl; then
        printf '\\\\wsl.localhost\\%s%s' "${WSL_DISTRO_NAME:-Ubuntu}" "$(printf '%s' "$1" | tr '/' '\\')"
    else
        printf '%s' "$1"
    fi
}

# ── Mode ──────────────────────────────────────
EPHEM_MODE="${EPHEM_MODE:-}"
EPHEM_MODE_SOURCE=""          # env | detected

ephem_mode_valid() { case "${1:-}" in server|demo|dev|dev-multi) return 0 ;; esac; return 1; }

# Accept the words people type or older scripts wrote.
ephem_mode_normalise() {
    case "${1:-}" in
        production|prod)                   echo server ;;
        developer|development|single)      echo dev ;;
        multi|multi-instance|dev-multi-instance|developer-multi) echo dev-multi ;;
        *)                                 echo "${1:-}" ;;
    esac
}

ephem_mode_label() {
    case "${1:-$EPHEM_MODE}" in
        server)    echo "server (production or staging)" ;;
        demo)      echo "demo (local evaluation)" ;;
        dev)       echo "developer, single instance" ;;
        dev-multi) echo "developer, multi-instance" ;;
        *)         echo "unknown" ;;
    esac
}

# Recognise an install that predates EPHEM_MODE from the files setup.sh and
# dev-instances.sh leave behind. dev-multi wins when both kinds are present:
# the multi stack is what actually runs, the single-instance override is a
# leftover (see stack_leftovers).
ephem_mode_detect() {
    local ov="$EPHEM_ROOT/docker-compose.override.yml"
    if [ -s "$EPHEM_ROOT/.dev-instances" ] && [ -f "$EPHEM_ROOT/docker-compose.dev-multi.yml" ]; then
        echo dev-multi
    elif [ -f "$ov" ] && grep -q 'Developer override' "$ov"; then
        echo dev
    elif [ -f "$ov" ] && grep -q 'Demo override' "$ov"; then
        echo demo
    else
        echo server
    fi
}

# Sets EPHEM_MODE from .env, else from the files on disk (EPHEM_MODE_SOURCE
# says which). Always succeeds.
ephem_mode() {
    local m; m=$(ephem_mode_normalise "$(env_get EPHEM_MODE)")
    if ephem_mode_valid "$m"; then
        EPHEM_MODE="$m"; EPHEM_MODE_SOURCE=env
    else
        EPHEM_MODE=$(ephem_mode_detect); EPHEM_MODE_SOURCE=detected
    fi
    return 0
}

ephem_mode_save() {  # ephem_mode_save MODE
    local m; m=$(ephem_mode_normalise "$1")
    ephem_mode_valid "$m" || { echo "ephem_mode_save: '$1' is not a mode" >&2; return 1; }
    set_env_key EPHEM_MODE "$m"
    EPHEM_MODE="$m"; EPHEM_MODE_SOURCE=env
}

# ── Setup version ─────────────────────────────
# A git pull changes these scripts, not the server: what was set up before
# stays as it was. Whatever a server has to do once to be as these scripts
# set one up today is a numbered update, one file in scripts/updates/:
#
#     scripts/updates/001-encryption.sh
#
# The number of the newest file is the setup version of these scripts. The
# number of the last update a server has applied is its own:
# EPHEM_SETUP_VERSION in .env. A server from before the numbers has none,
# which counts as 0; a new server starts at the version of the scripts that
# set it up (setup.sh). scripts/server-update.sh applies what lies between
# the two, in order, and writes the number after each one. The first screen
# of manage.sh says when there is something to apply: two numbers are
# compared, no container is asked.
#
# An update file is run with bash from the repo root. It must be safe to run
# on a server that needs nothing of it, and to run twice. It ends with 0
# when the server is as it should be, with anything else when it is not: the
# server then stays at the version before, and later updates wait. Its first
# lines tell people what it is:
#
#     # title: one line, what the update is
#     # does:  what it changes on the server
#     # stops: what is interrupted, and for how long
SETUP_UPDATES_DIR="$EPHEM_ROOT/scripts/updates"

setup_updates() {  # → "NUMBER <TAB> FILE", one line for each update, lowest number first
    local f n
    for f in "$SETUP_UPDATES_DIR"/[0-9][0-9][0-9]-*.sh; do
        [ -f "$f" ] || continue
        n="${f##*/}"; n="${n%%-*}"
        printf '%d\t%s\n' "$((10#$n))" "$f"
    done | sort -n
}

setup_version_scripts() { setup_updates | tail -n 1 | cut -f1 | grep . || echo 0; }

setup_version_server() {
    local v; v="$(env_get EPHEM_SETUP_VERSION)"
    case "$v" in
        ''|*[!0-9]*) echo 0 ;;
        *)           echo "$((10#$v))" ;;
    esac
}

setup_updates_pending() {  # the lines of setup_updates this server has not applied
    setup_updates | awk -F'\t' -v here="$(setup_version_server)" '$1 > here'
}

setup_update_field() {  # setup_update_field FILE title|does|stops → that line of its head
    awk -v k="# $2:" 'index($0, k) == 1 { v = substr($0, length(k) + 1); sub(/^[ \t]+/, "", v); print v; exit }' "$1" 2>/dev/null
}

# Production only: how people reach Odoo (SERVER_ACCESS in .env, chosen in
# setup.sh → Server deploy, switched by running setup.sh again):
#   nginx   nginx on 80/443 in front of Odoo, domains and HTTPS (the default,
#           and what every server installed before the choice existed runs)
#   direct  Odoo itself on a port of the server (DIRECT_PORT, 8069 by
#           default), plain HTTP, no nginx
#   proxy   a reverse proxy we do not run holds the domain and HTTPS and
#           reaches Odoo on PROXY_BIND_HOST, ports 8069 and 8072; no nginx
#           of ours. Odoo runs workers with proxy_mode, and
#           nginx/proxy/PROXY_DOMAIN.conf is the config for that nginx
#           (PROXY_DOMAIN.apache.conf for an Apache). Either on ANOTHER
#           machine, where scripts/proxy-firewall.sh lets only PROXY_FROM
#           reach the two ports, or installed on this same server outside
#           Docker: PROXY_BIND_HOST is then 127.0.0.1 (proxy_is_local), which
#           no other machine reaches, so there is no firewall and no PROXY_FROM
server_access() {
    case "$(env_get SERVER_ACCESS)" in
        direct) echo direct ;;
        proxy)  echo proxy ;;
        *)      echo nginx ;;
    esac
}

# proxy only: the reverse proxy runs on this server itself (installed outside
# Docker, setup.sh choice 2 then a). Odoo is then published on loopback.
proxy_is_local() {
    case "$(env_get PROXY_BIND_HOST)" in 127.*) return 0 ;; esac
    return 1
}

# proxy only: where that proxy is, in a few words for the menus.
proxy_where() {
    local from
    if proxy_is_local; then
        echo "your own reverse proxy on this server"
        return 0
    fi
    from="$(env_get PROXY_FROM)"
    if [ -n "$from" ]; then
        echo "the reverse proxy on $from"
    else
        echo "a reverse proxy on another machine"
    fi
}

# direct only: the port of the SERVER Odoo is published on (DIRECT_PORT in
# .env, asked by setup.sh → Server deploy → direct; 8069 when unset). Inside
# the container Odoo always listens on 8069: the image's health check,
# wait_for_odoo and dev-logs.sh probe that port, so odoo.conf keeps
# xmlrpc_port = 8069 and only the published side moves
# ("DIRECT_PORT:8069" in docker-compose.override.yml).
direct_port() {
    local p; p=$(env_get DIRECT_PORT)
    case "$p" in ''|*[!0-9]*) echo 8069 ;; *) echo "$p" ;; esac
}

# Production only: where the database is (SERVER_DATABASE in .env, chosen in
# setup.sh → Server deploy, switched by running setup.sh again). It does not
# depend on SERVER_ACCESS: each of the three ways in works with either.
#   local     PostgreSQL in ePHEM's own container on this server (the default,
#             and what every server installed before the choice existed runs)
#   external  PostgreSQL on another server, DB_HOST:DB_PORT, protected as
#             DB_SSLMODE says (db_sslmode, below): by default over TLS with
#             the server's certificate checked against db-client/ca.crt. The
#             db container is off, and every database command (psql, pg_dump)
#             runs inside the Odoo container, the one place that holds the
#             address, the password and the certificate authority (db_exec).
# Demo and developer modes always have their own container.
server_database() {
    case "$(ephem_mode_normalise "$(env_get EPHEM_MODE)")" in
        demo|dev|dev-multi) echo local; return 0 ;;
    esac
    if [ "$(env_get SERVER_DATABASE)" = external ]; then echo external; else echo local; fi
}
db_external() { [ "$(server_database)" = external ]; }

# external only: the name the database server's certificate is issued to (a
# host name, or an address when the certificate names the address), and its
# port. DB_HOST_IP is the address of a name that no DNS knows. The role and
# its password there are DB_ROLE and DB_PASSWORD: settings of their own, so
# POSTGRES_USER and POSTGRES_PASSWORD keep describing this server's own
# container, and going back to it (or a refused move) finds them as they were.
db_host() { env_get DB_HOST; }
# external only: how the connection is protected (DB_SSLMODE in .env, asked by
# setup.sh; the words are PostgreSQL's own, used as they are for PGSSLMODE and
# for db_sslmode in odoo.conf).
#   verify-full  encrypted, and the server's certificate checked against
#                db-client/ca.crt: the recommended one, and what an empty or
#                unknown value means, so a typing mistake never weakens it
#   require      encrypted, certificate not checked: no file needed, but a
#                machine that takes the server's address is not told apart
#   disable      not encrypted: only between two servers on a network nobody
#                else is on
# Never "prefer" or "allow": those fall back to no encryption without a word.
db_sslmode() {
    case "$(env_get DB_SSLMODE)" in
        require) echo require ;;
        disable) echo disable ;;
        *)       echo verify-full ;;
    esac
}
db_protection_text() {  # db_protection_text [MODE]: for a status line
    case "${1:-$(db_sslmode)}" in
        require) echo "encrypted, certificate not checked" ;;
        disable) echo "not encrypted" ;;
        *)       echo "encrypted, certificate checked" ;;
    esac
}
db_role_external() { local r; r=$(env_get DB_ROLE); printf '%s' "${r:-odoo}"; }
db_port() {
    local p; p=$(env_get DB_PORT)
    case "$p" in ''|*[!0-9]*) echo 5432 ;; *) echo "$p" ;; esac
}
# The role every database command logs in with: the one of the place the
# database is in. (Set at the top of this file from POSTGRES_USER, before
# these functions exist.)
if db_external; then DB_USER="$(db_role_external)"; fi

# Where the certificate authority of the database server is kept: the folder
# is mounted read only into the Odoo container. A folder, not the file, so a
# replaced certificate is seen without recreating the container.
DB_CLIENT_DIR="db-client"
DB_CA_FILE="$DB_CLIENT_DIR/ca.crt"

# A name or address that can go into a compose file and a command line.
valid_db_host() {
    printf '%s' "${1:-}" | grep -Eq '^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$'
}

# The compose override of a server, from the two choices of setup.sh: the way
# in (nginx, direct, proxy) and where the database is (local, external). One
# writer for the six combinations, so no combination has a file of its own to
# forget. nginx with the local database needs no override: the file is
# removed. A file somebody wrote by hand is kept beside it as .bak first.
server_override_write() {  # server_override_write ACCESS DATABASE
    local access="$1" database="$2" ov="$EPHEM_ROOT/docker-compose.override.yml" ip sslmode
    if [ "$access" = nginx ] && [ "$database" != external ]; then
        retire_single_override
        return
    fi
    if [ -f "$ov" ] && ! grep -q 'generated by setup.sh' "$ov"; then
        cp -p "$ov" "$ov.bak" || return 1
        echo -e "  ${YELLOW}!${NC} docker-compose.override.yml was written by hand: kept as docker-compose.override.yml.bak"
    fi
    ip=$(env_get DB_HOST_IP)
    sslmode=$(db_sslmode)
    {
        echo "# Server override, generated by setup.sh"
        echo "# SERVER_ACCESS=$access and SERVER_DATABASE=$database in .env. Written again at every"
        echo "# bash setup.sh: change the answers there, not this file."
        case "$access" in
            direct)
                echo "#"
                echo "# Direct: Odoo answers itself on port DIRECT_PORT of the server (.env, 8069"
                echo "# when unset), nginx and certbot are off. Inside the container Odoo always"
                echo "# listens on 8069 (health check, restart waits): change the published port"
                echo "# through .env, never xmlrpc_port in odoo.conf." ;;
            proxy)
                echo "#"
                echo "# Behind a proxy: a reverse proxy this stack does not run holds the domain"
                echo "# and HTTPS and connects to Odoo on PROXY_BIND_HOST (.env): 8069 for the web,"
                echo "# 8072 for the live updates (Odoo runs workers, which serve the websocket on"
                echo "# that port only). Published on that one address, never on every interface."
                echo "# 127.0.0.1 when the proxy runs on this server; for one on another machine,"
                echo "# scripts/proxy-firewall.sh lets only PROXY_FROM reach the two ports. nginx"
                echo "# and certbot are off." ;;
        esac
        if [ "$database" = external ]; then
            echo "#"
            echo "# Database on another server: DB_HOST and DB_PORT in .env, the role and its"
            echo "# password there DB_ROLE and DB_PASSWORD. The db container is off."
            case "$sslmode" in
                require)
                    echo "# DB_SSLMODE=require: every connection is encrypted, the server's certificate"
                    echo "# is not checked (for Odoo through db_sslmode in odoo.conf, for psql and"
                    echo "# pg_dump through PGSSLMODE here)." ;;
                disable)
                    echo "# DB_SSLMODE=disable: the connections are NOT encrypted (for Odoo through"
                    echo "# db_sslmode in odoo.conf, for psql and pg_dump through PGSSLMODE here)." ;;
                *)
                    echo "# Every connection is encrypted and the server's certificate is checked"
                    echo "# against $DB_CA_FILE (verify-full, for Odoo through db_sslmode in"
                    echo "# odoo.conf, for psql and pg_dump through PGSSLMODE here)." ;;
            esac
            echo "# To change how it is protected: bash setup.sh, never this file. The keepalive"
            echo "# settings make Odoo's idle connections send a packet every minute: the one"
            echo "# that listens for live updates (chat, notifications) stays silent for"
            echo "# hours, and a firewall between the servers would drop it without a word."
        fi
        echo "services:"
        echo "  odoo:"
        case "$access" in
            direct)
                echo "    ports:"
                echo "      # DIRECT_BIND_HOST in .env: 0.0.0.0 = every interface (the default),"
                echo "      # a single address (a VPN or LAN interface) or 127.0.0.1 to keep it local."
                echo '      - "${DIRECT_BIND_HOST:-0.0.0.0}:${DIRECT_PORT:-8069}:8069"' ;;
            proxy)
                echo "    ports:"
                echo '      - "${PROXY_BIND_HOST:?Set PROXY_BIND_HOST in .env (bash setup.sh)}:8069:8069"'
                echo '      - "${PROXY_BIND_HOST:?Set PROXY_BIND_HOST in .env (bash setup.sh)}:8072:8072"' ;;
        esac
        if [ "$database" = external ]; then
            echo "    depends_on: !reset []"
            echo "    environment:"
            echo '      HOST: ${DB_HOST:?Set DB_HOST in .env (bash setup.sh)}'
            echo '      PORT: ${DB_PORT:-5432}'
            echo '      USER: ${DB_ROLE:-odoo}'
            echo '      PASSWORD: ${DB_PASSWORD:?Set DB_PASSWORD in .env (bash setup.sh)}'
            echo '      PGHOST: ${DB_HOST:?Set DB_HOST in .env (bash setup.sh)}'
            echo '      PGPORT: ${DB_PORT:-5432}'
            echo '      PGUSER: ${DB_ROLE:-odoo}'
            echo '      PGPASSWORD: ${DB_PASSWORD:?Set DB_PASSWORD in .env (bash setup.sh)}'
            echo "      PGSSLMODE: $sslmode"
            if [ "$sslmode" = verify-full ]; then
                echo "      PGSSLROOTCERT: /etc/ephem-db-client/ca.crt"
                echo "    volumes:"
                echo "      - ./$DB_CLIENT_DIR:/etc/ephem-db-client:ro"
            fi
            echo "    sysctls:"
            echo "      net.ipv4.tcp_keepalive_time: 60"
            echo "      net.ipv4.tcp_keepalive_intvl: 10"
            echo "      net.ipv4.tcp_keepalive_probes: 6"
            if [ -n "$ip" ]; then
                echo "    # DB_HOST is a name no DNS knows: DB_HOST_IP in .env is its address."
                echo "    extra_hosts:"
                echo '      - "${DB_HOST}:${DB_HOST_IP}"'
            fi
        fi
        if [ "$access" != nginx ]; then
            echo ""
            echo "  nginx:"
            echo "    profiles:"
            echo "      - disabled"
            echo ""
            echo "  certbot:"
            echo "    profiles:"
            echo "      - disabled"
        fi
        if [ "$database" = external ]; then
            echo ""
            echo "  db:"
            echo "    profiles:"
            echo "      - disabled"
        fi
    } > "$ov.tmp" || return 1
    mv "$ov.tmp" "$ov"
}

# ── Compose ───────────────────────────────────
COMPOSE_FILES=()

compose_files_init() {
    COMPOSE_FILES=(-f "$EPHEM_ROOT/docker-compose.yml")
    if [ "$EPHEM_MODE" = dev-multi ]; then
        COMPOSE_FILES+=(-f "$EPHEM_ROOT/docker-compose.dev-multi.yml")
    elif [ -f "$EPHEM_ROOT/docker-compose.override.yml" ]; then
        COMPOSE_FILES+=(-f "$EPHEM_ROOT/docker-compose.override.yml")
    fi
}

# The compose call for this mode. Absolute -f paths make the repo root the
# project directory, so this works from cron and from any cwd.
compose() { docker compose "${COMPOSE_FILES[@]}" "$@"; }

# How to type the same thing by hand (for the commands the menus print).
compose_cmd_text() {
    if [ "$EPHEM_MODE" = dev-multi ]; then
        echo "docker compose -f docker-compose.yml -f docker-compose.dev-multi.yml"
    else
        echo "docker compose"
    fi
}

# Project name compose derived for this checkout: volumes are named
# <project>_<volume>. Read off the db container (present in every mode once
# the stack has run), else off the Odoo container (a server whose database is
# on another machine has no db container), falling back to compose's own
# default.
compose_project() {
    local c p
    for c in ephem-db ephem-app; do
        p=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$c" 2>/dev/null) || p=""
        if [ -n "$p" ]; then echo "$p"; return 0; fi
    done
    basename "$EPHEM_ROOT" | tr '[:upper:]' '[:lower:]'
}

# Container state for one compose service, without parsing `docker compose
# ps` output (its columns move between compose versions).
svc_state() {  # svc_state SERVICE → running | stopped | absent
    local cid; cid=$(compose ps -aq "$1" 2>/dev/null | head -1)
    [ -z "$cid" ] && { echo "absent"; return 0; }
    case "$(docker inspect -f '{{.State.Status}}' "$cid" 2>/dev/null)" in
        running) echo "running" ;;
        "")      echo "absent" ;;
        *)       echo "stopped" ;;
    esac
}

# Same, with the exit code when it is not running: "exited (127)".
svc_detail() {  # svc_detail SERVICE
    local cid st; cid=$(compose ps -aq "$1" 2>/dev/null | head -1)
    [ -z "$cid" ] && { echo "not created"; return 0; }
    st=$(docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' "$cid" 2>/dev/null)
    case "${st%% *}" in
        running) echo "running" ;;
        "")      echo "not created" ;;
        exited)  echo "exited (${st#* })" ;;
        *)       echo "${st%% *}" ;;
    esac
}

# Docker's own reason a container could not start ("" when there is none),
# a single-file bind mount (odoo.conf, odoo-N.conf, active.conf) failing with
# "not a directory". Two causes, told apart only by trying:
#   - Docker Desktop on WSL started the container before Ubuntu shared the
#     project files (Windows start, Docker Desktop restart). The error stays on
#     record, but a plain start works once Ubuntu is up.
#   - The file was replaced (new inode), so the recorded mount no longer
#     resolves. Only recreating the container re-resolves it.
svc_start_error() {  # svc_start_error SERVICE
    local cid; cid=$(compose ps -aq "$1" 2>/dev/null | head -1)
    [ -z "$cid" ] && return 0
    docker inspect -f '{{.State.Error}}' "$cid" 2>/dev/null || true
}

# Start one service the way that actually works: create it when it has never
# run, plain start else, and recreate it only when docker still refuses the
# old container. A plain start first keeps the container as it is: recreating
# rebuilds it from the compose files checked out now, which on another branch
# may not be the ones it was made from.
svc_start() {  # svc_start SERVICE
    local err
    if [ "$(svc_state "$1")" = absent ]; then
        echo -e "  ${CYAN}→${NC} $(compose_cmd_text) up -d $1"
        compose up -d "$1"
        return
    fi
    err=$(svc_start_error "$1")
    if [ -n "$err" ]; then
        echo -e "  ${YELLOW}!${NC} Docker could not start the container last time: ${err:0:140}"
        echo -e "  ${CYAN}→${NC} $(compose_cmd_text) start $1"
        compose start "$1" >/dev/null 2>&1 && return 0
        local before; before=$(odoo_cid "$1")
        echo -e "  ${YELLOW}!${NC} Still refused, most likely because the mounted file was replaced."
        echo -e "  ${CYAN}→${NC} $(compose_cmd_text) up -d --force-recreate $1   (data volumes are kept)"
        compose up -d --force-recreate "$1" || return 1
        [ "$1" = "$ODOO_SVC" ] && nginx_follow_odoo "$before" "$1"
        return 0
    fi
    echo -e "  ${CYAN}→${NC} $(compose_cmd_text) start $1"
    compose start "$1"
}

# ── nginx after a recreated Odoo ──────────────
# nginx names Odoo in a static upstream block and resolves that name ONCE,
# when it starts. A recreated Odoo container has a new address, so nginx
# keeps sending requests to the old one and every page is a 502 until nginx
# restarts (about a second offline). Take odoo_cid before anything that may
# recreate the container and call nginx_follow_odoo after it; it does
# nothing when the container is the same one, or when nginx is not running
# (every developer mode).
odoo_cid() { compose ps -aq "${1:-$ODOO_SVC}" 2>/dev/null | head -1; }

nginx_follow_odoo() {  # nginx_follow_odoo PREVIOUS-CID [SERVICE]
    local now; now=$(odoo_cid "${2:-$ODOO_SVC}")
    { [ -n "$now" ] && [ "$now" != "${1:-}" ]; } || return 0
    [ "$(svc_state nginx)" = running ] || return 0
    echo -e "  ${CYAN}→${NC} $(compose_cmd_text) restart nginx   (Odoo was recreated, nginx must re-resolve its address)"
    if compose restart nginx >/dev/null 2>&1; then
        echo -e "  ${GREEN}✓${NC} nginx restarted"
    else
        echo -e "  ${YELLOW}!${NC} nginx restart failed: run  $(compose_cmd_text) restart nginx  or the site stays on 502"
    fi
}

# Restart, and when the old container cannot come back, recreate it.
svc_restart() {  # svc_restart SERVICE
    echo -e "  ${CYAN}→${NC} $(compose_cmd_text) restart $1"
    compose restart "$1" && return 0
    echo -e "  ${YELLOW}!${NC} Restart failed, trying to recreate the container."
    svc_start "$1"
}

# The app image this mode runs. The generated multi file always tracks latest.
stack_image() {
    local t; t=$(env_get EPHEM_IMAGE_TAG)
    [ "$EPHEM_MODE" = dev-multi ] && t=""
    echo "borrs/ephem:${t:-latest}"
}

# The release the Odoo container actually runs, read from the image label the
# build stamps (org.opencontainers.image.version, since 1.0.5). Not .env: a tag
# can be pinned and never pulled, or "latest" can be any release. Prints
# "1.0.6", "before 1.0.5" (older images carry Ubuntu's own label), "a local
# build", or nothing when the container does not exist.
running_image_version() {
    local v
    v=$(docker inspect -f '{{index .Config.Labels "org.opencontainers.image.version"}}' "${1:-$ODOO_CTN}" 2>/dev/null) || return 0
    case "$v" in
        [0-9]*.[0-9]*.[0-9]*) echo "$v" ;;
        dev)                  echo "a local build" ;;
        *)                    echo "before 1.0.5" ;;
    esac
}

# The newest app image releases on Docker Hub, newest first, at most $1 (5):
# version numbers only, so latest and the per-architecture tags stay out.
# Prints nothing when Docker Hub cannot be reached.
image_releases() {
    curl -fsS --max-time 10 "https://hub.docker.com/v2/repositories/borrs/ephem/tags?page_size=100" 2>/dev/null \
        | grep -o '"name":"[^"]*"' | sed 's/^"name":"//; s/"$//' \
        | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -t. -k1,1nr -k2,2nr -k3,3nr | head -n "${1:-5}"
}

# "running 1.0.6", plus a warning when it is not the pinned tag (the container
# was not recreated after the pin, or the pull failed).
running_image_text() {
    local run pin
    run=$(running_image_version "${1:-}")
    [ -n "$run" ] || { echo "not running"; return 0; }
    pin=$(env_get EPHEM_IMAGE_TAG)
    if [ -n "$pin" ] && [ "$run" != "$pin" ]; then
        echo -e "${YELLOW}running $run, not the pinned $pin: Update, then the app image${NC}"
    else
        echo "running $run"
    fi
}

# ── App image: architecture and pulls ─────────
# Shared by setup.sh (install) and manage.sh (Update the app image).

# Apple Silicon and other arm64 hosts: a forced DOCKER_DEFAULT_PLATFORM or a
# cached amd64 image makes Docker run the app under emulation, and it never
# re-selects the native build on its own. Asks before changing anything.
ensure_native_image_arch() {
    local image machine host_arch img_arch R
    image=$(stack_image)
    machine=$(uname -m 2>/dev/null || echo unknown)
    case "$machine" in
        arm64|aarch64) host_arch="arm64" ;;
        x86_64|amd64)  host_arch="amd64" ;;
        *) return 0 ;;   # unknown host arch: do not guess
    esac
    if [ -n "${DOCKER_DEFAULT_PLATFORM:-}" ] && [ "${DOCKER_DEFAULT_PLATFORM##*/}" != "$host_arch" ]; then
        echo -e "${YELLOW}!${NC} DOCKER_DEFAULT_PLATFORM=${DOCKER_DEFAULT_PLATFORM} forces non-native images on this $host_arch machine."
        read -r -p "  Ignore it for this run so the native $host_arch image is used? [Y/n]: " R
        if [[ ! "${R:-Y}" =~ ^[Nn]$ ]]; then
            unset DOCKER_DEFAULT_PLATFORM
            echo -e "  ${GREEN}✓${NC} Unset for this run. Make it permanent by removing it from your"
            echo "     shell profile (e.g. ~/.zshrc) and Docker Desktop → Settings → Docker Engine."
        else
            echo "  Keeping it: the app will run under emulation."
        fi
    fi
    img_arch=$(docker image inspect "$image" --format '{{.Architecture}}' 2>/dev/null || echo "")
    if [ -n "$img_arch" ] && [ "$img_arch" != "$host_arch" ]; then
        echo -e "${YELLOW}!${NC} Cached $image is ${BOLD}$img_arch${NC} but this machine is ${BOLD}$host_arch${NC}: Docker will not switch it on its own."
        read -r -p "  Remove it and re-pull the native $host_arch build? [Y/n]: " R
        if [[ ! "${R:-Y}" =~ ^[Nn]$ ]]; then
            docker rmi "$image" >/dev/null 2>&1 || true
            echo "  Pulling the native $host_arch image…"
            docker pull "$image" || true
            echo -e "  ${GREEN}✓${NC} Native image pulled"
        else
            echo "  Keeping the $img_arch image: it will run under emulation."
        fi
    fi
    return 0
}

# Pull compose service image(s) and, on failure, explain the ACTUAL cause
# instead of blaming "docker login". Handles the classic WSL breakage where
# ~/.docker/config.json points 'credsStore' at a Windows .exe that cannot run
# in Linux: for a public image that is not an auth problem, so it offers to
# fix it. Uses the compose files of the current mode when they are set
# (manage.sh) and a plain `docker compose` otherwise (setup.sh).
# Usage: docker_pull_with_diagnosis [service…]   (no argument: every service)
docker_pull_with_diagnosis() {
    local tmp rc=0 out cfg R
    tmp="$(mktemp 2>/dev/null || echo "/tmp/ephem-pull.$$")"
    docker compose ${COMPOSE_FILES[@]+"${COMPOSE_FILES[@]}"} pull "$@" 2>&1 | tee "$tmp" || rc=$?
    out="$(cat "$tmp" 2>/dev/null)"; rm -f "$tmp"
    [ "$rc" -eq 0 ] && return 0

    echo ""
    # Broken credential helper (not an auth problem for a public image).
    if printf '%s' "$out" | grep -qiE "error getting credentials|resolve credential|docker-credential-[a-z.]*: (exec format error|not found|no such file|executable file not found)|exec format error"; then
        echo -e "  ${YELLOW}!${NC} This is NOT a login problem: borrs/ephem is public. Docker's"
        echo "    credential helper is misconfigured (common in WSL: ~/.docker/config.json"
        echo "    sets 'credsStore' to a Windows .exe that cannot run inside Linux)."
        cfg="$HOME/.docker/config.json"
        if [ -f "$cfg" ] && grep -qE '"credsStore"|"credHelpers"' "$cfg" 2>/dev/null; then
            read -r -p "    Fix it now (back up config.json, drop the credential helper, retry)? [Y/n]: " R
            if [[ ! "${R:-Y}" =~ ^[Nn]$ ]]; then
                cp "$cfg" "$cfg.bak" 2>/dev/null || true
                if command -v python3 >/dev/null 2>&1; then
                    python3 - "$cfg" <<'PYFIX'
import json, sys
p = sys.argv[1]
try:
    d = json.load(open(p))
except Exception:
    d = {}
d.pop('credsStore', None); d.pop('credHelpers', None)
json.dump(d, open(p, 'w'), indent=2)
PYFIX
                else
                    sed -i.sedbak '/"credsStore"/d; /"credHelpers"/d' "$cfg" 2>/dev/null || true
                fi
                echo -e "    ${GREEN}✓${NC} Credential helper removed (backup: $cfg.bak). Retrying…"
                if docker compose ${COMPOSE_FILES[@]+"${COMPOSE_FILES[@]}"} pull "$@"; then
                    return 0
                fi
                echo -e "    ${RED}✗${NC} Still failing after the fix: see the output above."
                return 1
            fi
        fi
        echo "    Manual fix: remove the \"credsStore\" line from ~/.docker/config.json"
        echo "    (or re-enable WSL interop), then try again."
        return 1
    fi
    # Genuine auth failure: THIS is when to log in (private image).
    if printf '%s' "$out" | grep -qiE "unauthorized|authentication required|access to the resource is denied|denied: |forbidden|pull access denied"; then
        echo -e "  ${YELLOW}!${NC} The registry denied access. If the image is private, log in first:"
        echo "        docker login"
        echo "    then try again. (The public borrs/ephem image needs no login.)"
        return 1
    fi
    # Network / DNS.
    if printf '%s' "$out" | grep -qiE "no such host|lookup .*: | timeout|temporary failure|connection refused|network is unreachable|TLS handshake|i/o timeout"; then
        echo -e "  ${YELLOW}!${NC} Looks like a network problem reaching Docker Hub: check your"
        echo "    internet connection / proxy / VPN, then try again."
        return 1
    fi
    echo -e "  ${YELLOW}!${NC} Pull failed: see the output above for the cause."
    return 1
}

# ── Addons sources ────────────────────────────
# Every Odoo mounts ONE host folder at /mnt/extra-addons, and that folder is
# a PARENT holding one subfolder per source: the ePHEM clone setup.sh makes
# ($CORE_NAME, ePHEM-core by default) and any repository added later from
# manage.sh (+, Add a repository). Single modes mount addons/, dev-multi
# mounts odcaN/. The generated odoo config lists every subfolder in its
# addons_path, so a source is nothing more than a subfolder with Odoo modules
# in it; each clone keeps its own remote (and ssh alias), so pull and switch
# work per source with plain git.
#
# Installs made before this layout mounted the ePHEM clone ITSELF
# (custom-addons/, or odcaN/). addons_migrate_legacy moves such a clone one
# level down into <parent>/$CORE_NAME; nothing is deleted. The container
# must then be recreated: its bind mount still shows the moved folder
# (odoo_mount_stale tells).
ADDONS_MOUNT="/mnt/extra-addons"
ODOO_STOCK_ADDONS="/usr/lib/python3/dist-packages/odoo/addons"
CORE_NAME="$(env_get EPHEM_CORE_NAME)"; CORE_NAME="${CORE_NAME:-ePHEM-core}"
CORE_REPO="borse/ePHEM"                    # owner/name, GitHub
# The branch of $CORE_NAME that setup.sh and manage.sh recommend, and fall
# back to when none is chosen.
CORE_BRANCH="18_ephem_2"

# DIR directly holds Odoo modules (name/__manifest__.py).
dir_has_modules() { local m; for m in "$1"/*/__manifest__.py; do [ -f "$m" ] && return 0; done; return 1; }

# The mounted folder is still the clone itself (layout before $CORE_NAME/).
addons_is_legacy() { [ -d "$1/.git" ] || dir_has_modules "$1"; }

# One source name per line: $CORE_NAME first (even while still empty, it is
# the clone target), then every other subfolder that holds modules, sorted.
# Hidden folders and folders without modules are not sources.
addons_sources() {  # addons_sources PARENT
    local p="$1" d n
    [ -d "$p" ] || return 0
    [ -d "$p/$CORE_NAME" ] && echo "$CORE_NAME"
    for d in "$p"/*/; do
        [ -d "$d" ] || continue
        n=$(basename "$d")
        [ "$n" = "$CORE_NAME" ] && continue
        dir_has_modules "$d" && echo "$n"
    done
    return 0
}

addons_source_count() { addons_sources "$1" | grep -c . || true; }

# The folders update-modules.sh and the doctor scan for modules: every
# source, or the parent itself while it is still the legacy clone.
addons_module_dirs() {  # addons_module_dirs PARENT → one host path per line
    local p="$1" s
    if addons_is_legacy "$p"; then echo "$p"; return 0; fi
    while IFS= read -r s; do [ -n "$s" ] && echo "$p/$s"; done < <(addons_sources "$p")
    return 0
}

# The modules a routine update covers, one name per line, from every source
# under PARENT. ePHEM-core (or the parent itself while it is the legacy
# clone) contributes its eoc_*, ephem_* and cmp_* modules: its other folders
# are not modules, and its OCA dependencies are listed by hand in
# update-modules.sh where their order matters. Every other source (a
# country's own repository, an OCA repository added from manage.sh)
# contributes every module it holds, whatever its name. Safe to
# hand to -u on any database: Odoo skips names that are not installed there.
addons_update_modules() {  # addons_update_modules PARENT
    local p="$1" src dir name
    while IFS= read -r src; do
        [ -n "$src" ] || continue
        if [ "$src" = "$p" ] || [ "$(basename "$src")" = "$CORE_NAME" ]; then
            set -- "$src"/eoc_*/ "$src"/ephem_*/ "$src"/cmp_*/
        else
            set -- "$src"/*/
        fi
        for dir in "$@"; do
            [ -f "$dir/__manifest__.py" ] || continue
            name=$(basename "$dir")
            [[ "$name" =~ ^[A-Za-z0-9_]+$ ]] && echo "$name"
        done
    done < <(addons_module_dirs "$p")
    return 0
}

# The value of the addons_path option inside the container. A parent with no
# source yet (deploy key not granted) lists the mount itself, which exists.
addons_path_value() {  # addons_path_value PARENT
    local s out=""
    while IFS= read -r s; do
        [ -n "$s" ] && out="$out,$ADDONS_MOUNT/$s"
    done < <(addons_sources "$1")
    [ -z "$out" ] && out=",$ADDONS_MOUNT"
    echo "${out#,},$ODOO_STOCK_ADDONS"
}

# Set one option of a generated odoo config IN PLACE: the file is a
# single-file bind mount, so `sed -i` or an editor that writes a new file
# would leave the running container reading the old inode until it is
# recreated (see svc_start_error). Replaces the line when the key exists,
# appends it otherwise; an empty VALUE removes the line.
odoo_conf_set_key() {  # odoo_conf_set_key CONF KEY VALUE
    local conf="$1" key="$2" val="${3:-}" content
    [ -f "$conf" ] || return 1
    content=$(awk -v k="$key" -v v="$val" '
        $0 ~ "^" k " *=" { if (v != "" && !done) print k " = " v; done = 1; next }
        { print }
        END { if (v != "" && !done) print k " = " v }' "$conf")
    printf '%s\n' "$content" > "$conf"
}

# The addons_path line, from what is on disk under PARENT.
odoo_conf_set_addons_path() {  # odoo_conf_set_addons_path CONF PARENT
    odoo_conf_set_key "$1" addons_path "$(addons_path_value "$2")"
}

# The value of one option in a generated odoo config ("" when absent).
odoo_conf_get_key() {  # odoo_conf_get_key CONF KEY
    sed -n "s/^$2 *= *//p" "$1" 2>/dev/null | head -1
}

# Web workers for this machine, by Odoo's rule of thumb: (2 x CPUs) + 1,
# fewer when memory is short (about 325 MB a worker, 2 GB kept for
# Postgres, the office sidecar and the system), never under 2 and never
# over 16 (Postgres allows 100 connections by default). Each worker
# serves one request at a time, so a request waiting on a slow outside call
# (an AI provider, a fetch) holds one for as long as it waits.
suggest_workers() {
    local cpus mem n byram
    cpus=$(nproc 2>/dev/null || echo 2)
    mem=$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo 2>/dev/null || echo 4096)
    n=$((cpus * 2 + 1))
    byram=$(((mem - 2048) / 325))
    [ "$byram" -lt "$n" ] && n=$byram
    [ "$n" -gt 16 ] && n=16
    [ "$n" -lt 2 ] && n=2
    echo "$n"
}

# Move the legacy clone one level down: PARENT → PARENT/$CORE_NAME. Returns
# 0 when it moved, 1 when the layout was already right, 2 on failure (the
# folder is put back). Prints what it did.
addons_migrate_legacy() {  # addons_migrate_legacy PARENT
    local p="${1%/}" tmp
    addons_is_legacy "$p" || return 1
    tmp="$p.migrating.$$"
    if ! mv "$p" "$tmp"; then
        echo -e "  ${RED}✗${NC} Could not rename $p (permissions?)." >&2
        return 2
    fi
    if ! mkdir "$p" || ! mv "$tmp" "$p/$CORE_NAME"; then
        rmdir "$p" 2>/dev/null || true
        [ -e "$p" ] || mv "$tmp" "$p"
        echo -e "  ${RED}✗${NC} Could not move $p into $p/$CORE_NAME; put back as it was." >&2
        return 2
    fi
    echo -e "  ${GREEN}✓${NC} $(basename "$p")/ was the ePHEM clone itself: moved into $(basename "$p")/$CORE_NAME/ (nothing deleted)"
    return 0
}

# Single modes: the folder used to be custom-addons/. Adopt it as addons/
# (a docker-created empty addons/ gives way), then move the clone down.
# Returns 0 when anything moved.
addons_adopt_single_legacy() {
    local old="$EPHEM_ROOT/custom-addons" new="$EPHEM_ROOT/addons" moved=1
    if [ -d "$old" ] && { [ ! -e "$new" ] || { [ -d "$new" ] && [ -z "$(ls -A "$new" 2>/dev/null)" ]; }; }; then
        [ -d "$new" ] && rmdir "$new"
        mv "$old" "$new" || return 2
        echo -e "  ${GREEN}✓${NC} custom-addons/ renamed to addons/"
        moved=0
    elif [ -d "$old" ] && [ -d "$new" ]; then
        echo -e "  ${YELLOW}!${NC} Both custom-addons/ and addons/ exist. addons/ is the folder in use;"
        echo "     custom-addons/ is ignored from now on (move or delete it yourself)."
    fi
    addons_migrate_legacy "$new" && moved=0
    return $moved
}

# The container still shows the folder that was moved: it runs, the host has
# PARENT/$CORE_NAME, the container does not see it under the mount.
odoo_mount_stale() {  # odoo_mount_stale SERVICE PARENT
    [ "$(svc_state "$1")" = running ] || return 1
    [ -d "$2/$CORE_NAME" ] || return 1
    ! compose exec -T "$1" test -d "$ADDONS_MOUNT/$CORE_NAME" </dev/null >/dev/null 2>&1
}

# Modules present in more than one source: "module: src1 src2" per line.
# Odoo loads the first one in addons_path order (the order of addons_sources).
addons_duplicates() {  # addons_duplicates PARENT
    local p="$1" s m
    while IFS= read -r s; do
        [ -n "$s" ] || continue
        for m in "$p/$s"/*/__manifest__.py; do
            [ -f "$m" ] && printf '%s %s\n' "$(basename "$(dirname "$m")")" "$s"
        done
    done < <(addons_sources "$p") \
    | awk '{ n[$1]++; w[$1] = w[$1] " " $2 } END { for (k in n) if (n[k] > 1) print k ":" w[k] }' | sort
}

addons_warn_duplicates() {  # addons_warn_duplicates PARENT → prints, returns 1 when any
    local d; d=$(addons_duplicates "$1")
    [ -z "$d" ] && return 0
    echo -e "  ${YELLOW}!${NC} The same module exists in more than one source. Odoo loads the FIRST"
    echo "     one in addons path order and ignores the other silently:"
    echo "$d" | sed 's/^/       /'
    return 1
}

# Per-source git facts (DIR = one source folder). Safe on a plain folder.
src_branch() {
    local b
    [ -d "$1/.git" ] || { echo "not a git clone"; return 0; }
    b=$(git -C "$1" branch --show-current 2>/dev/null) || b=""
    echo "${b:-(detached)}"
}
src_last_commit() { git -C "$1" log -1 --format='%h %ad' --date=short 2>/dev/null || echo "-"; }
# grep -c reads to the end, so this is safe under pipefail.
src_dirty_count() {
    local n
    n=$(git -C "$1" status --porcelain --untracked-files=no 2>/dev/null | grep -c .) || n=0
    echo "${n:-0}"
}
src_module_count() { local c=0 m; for m in "$1"/*/__manifest__.py; do [ -f "$m" ] && c=$((c + 1)); done; echo "$c"; }

# A valid source folder name: what a path segment and an Odoo addons_path
# entry both accept, no leading dot.
valid_source_name() { printf '%s' "${1:-}" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._-]*$'; }

# ── Git remotes and deploy keys ───────────────
# owner/repo, git@host:owner/repo.git, ssh://git@host/owner/repo.git and
# https://host/owner/repo(.git) name the same repository. Parsed into
# GIT_HOST and GIT_PATH so the access method chosen by the operator decides
# the URL actually used. A local path (/… or ./…) leaves GIT_HOST empty.
GIT_HOST=""; GIT_PATH=""
git_url_parse() {  # git_url_parse URL → 0 and GIT_HOST/GIT_PATH, 1 when unreadable
    local u="${1:-}"
    GIT_HOST=""; GIT_PATH=""
    [ -n "$u" ] || return 1
    case "$u" in
        /*|./*|../*|file://*) GIT_PATH="${u#file://}"; return 0 ;;
    esac
    u="${u%/}"; u="${u%.git}"
    case "$u" in
        ssh://*)   u="${u#ssh://}"; u="${u#*@}"; GIT_HOST="${u%%/*}"; GIT_PATH="${u#*/}" ;;
        https://*|http://*) u="${u#*://}"; GIT_HOST="${u%%/*}"; GIT_PATH="${u#*/}" ;;
        *@*:*)     u="${u#*@}"; GIT_HOST="${u%%:*}"; GIT_PATH="${u#*:}" ;;
        */*)       GIT_HOST="github.com"; GIT_PATH="$u" ;;
        *)         return 1 ;;
    esac
    [ -n "$GIT_HOST" ] && [ -n "$GIT_PATH" ] && [[ "$GIT_PATH" == */* ]]
}
git_url_ssh()   { echo "git@$1:$2.git"; }      # git_url_ssh HOST-OR-ALIAS PATH
git_url_https() { echo "https://$1/$2.git"; }

# Can git reach URL without prompting? (BatchMode: a prompt could not be
# answered under a timeout anyway.)
repo_reachable() {  # repo_reachable URL
    GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=15" GIT_TERMINAL_PROMPT=0 \
        timeout 40 git ls-remote --exit-code -h "$1" >/dev/null 2>&1
}

# A GitHub deploy key opens ONE repository, so every private source gets its
# own key and ssh alias: ~/.ssh/ephem_addons_<name>, reached as
# git@ephem-addons-<name>:owner/repo.git. The core keeps the key and alias
# setup.sh has always used (ephem_addons_deploy, github-ephem-addons).
deploy_slug()      { printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9' '-'; }
deploy_key_for()   { if [ "$1" = "$CORE_NAME" ]; then echo "$HOME/.ssh/ephem_addons_deploy"; else echo "$HOME/.ssh/ephem_addons_$(deploy_slug "$1")"; fi; }
deploy_alias_for() { if [ "$1" = "$CORE_NAME" ]; then echo "github-ephem-addons"; else echo "ephem-addons-$(deploy_slug "$1")"; fi; }

# Key file and ssh alias for a source, created when missing. Prints nothing.
ensure_deploy_key() {  # ensure_deploy_key NAME HOST
    local key alias cfg="$HOME/.ssh/config"
    key=$(deploy_key_for "$1"); alias=$(deploy_alias_for "$1")
    mkdir -p "$HOME/.ssh"; chmod 700 "$HOME/.ssh"
    if [ ! -f "$key" ]; then
        # RSA 4096, not Ed25519: the 256-bit curves are the ones the
        # advisories of December 2026 ask to leave (HARDENING.md, 5f).
        ssh-keygen -t rsa -b 4096 -f "$key" -C "ephem-addons-$(hostname 2>/dev/null || echo unknown)-$1" -N "" -q
        chmod 600 "$key"; chmod 644 "$key.pub"
    fi
    if ! grep -q "^Host $alias\$" "$cfg" 2>/dev/null; then
        printf '\nHost %s\n    HostName %s\n    User git\n    IdentityFile %s\n    IdentitiesOnly yes\n' "$alias" "$2" "$key" >> "$cfg"
        chmod 600 "$cfg"
    fi
    # The way that works from here (port 22, or the host's port 443), and its
    # host keys: GitHub's only with GitHub's published fingerprints.
    deploy_route_apply "$1" "$2" || true
}

# ── The way to a git host: port 22, or its port 443 ──
# A network that lets nothing out on port 22 cannot clone over SSH the usual
# way. GitHub, GitLab and Bitbucket answer on port 443 too, under another name
# (ssh_alt_route, scripts/ssh-hostkeys-lib.sh). An ssh alias of ours carries
# the way in its own block of ~/.ssh/config (HostName, and Port when it is
# not 22), so everything that goes through the alias (clone, fetch, pull)
# follows without knowing.

# "HOSTNAME PORT" of an alias, from its block; nothing when it has none.
ssh_alias_route() {  # ssh_alias_route ALIAS
    awk -v a="$1" '
        $1 == "Host" { inb = (NF == 2 && $2 == a); next }
        inb && tolower($1) == "hostname" { h = $2 }
        inb && tolower($1) == "port" { p = $2 }
        END { if (h != "") print h, (p == "" ? 22 : p) }' "$HOME/.ssh/config" 2>/dev/null
}

# Write the way into the alias's block, and leave every other line of the
# file as it is.
ssh_alias_set_route() {  # ssh_alias_set_route ALIAS HOSTNAME PORT
    local cfg="$HOME/.ssh/config" content
    [ -f "$cfg" ] || return 1
    content=$(awk -v a="$1" -v h="$2" -v p="$3" '
        $1 == "Host" { inb = (NF == 2 && $2 == a); print; next }
        inb && tolower($1) == "hostname" { print "    HostName " h; if (p != 22) print "    Port " p; next }
        inb && tolower($1) == "port" { next }
        { print }' "$cfg") || return 1
    [ -n "$content" ] || return 1
    printf '%s\n' "$content" > "$cfg"
}

ssh_route_note() {  # ssh_route_note ALIAS HOST NAME PORT
    if [ "$4" = 22 ]; then
        echo -e "  ${CYAN}→${NC} $2 answers on port 22 again: $1 goes there." >&2
    else
        echo -e "  ${CYAN}→${NC} Port 22 to $2 does not answer from here: $1 goes through port $4 ($3) instead." >&2
    fi
}

# Make the alias of a source go the way that works from here, and trust the
# host keys of that way. DEPLOY_ROUTE holds the way afterwards ("NAME PORT"),
# empty when the host answers on none. Returns 1 then, and when the keys
# could not be trusted. Before the alias exists it only settles the way and
# the keys: ensure_deploy_key calls it again once the block is written.
DEPLOY_ROUTE=""
deploy_route_apply() {  # deploy_route_apply NAME HOST
    local alias host cur route
    alias=$(deploy_alias_for "$1"); host=$(ssh_base_host "$2")
    cur=$(ssh_alias_route "$alias")
    DEPLOY_ROUTE=""
    # shellcheck disable=SC2086  # $cur is two words on purpose: name and port
    route=$(ssh_route_pick "$host" $cur) || return 1
    DEPLOY_ROUTE="$route"
    # shellcheck disable=SC2086
    known_host_add $route || return 1
    if [ -n "$cur" ] && [ "$cur" != "$route" ]; then
        # shellcheck disable=SC2086
        ssh_alias_set_route "$alias" $route || return 1
        # shellcheck disable=SC2086
        ssh_route_note "$alias" "$host" $route
    fi
    return 0
}

# A fetch or a pull from the origin of a clone failed. When it goes through
# an alias of ours and the way that alias uses no longer answers (a firewall
# that closed port 22 since the clone, or port 443 since), switch the alias
# to the host's other way when that one answers. Returns 0 only when the
# alias was switched: the caller then tries once more. A way that still
# answers is left alone, whatever stopped the fetch.
deploy_route_repair() {  # deploy_route_repair CLONE-DIR
    local url alias cur host route
    # The address as it is written in the clone, before any rewriting by git.
    url=$(git -C "$1" config --get remote.origin.url 2>/dev/null) || return 1
    case "$url" in git@*:*) alias="${url#git@}"; alias="${alias%%:*}" ;; *) return 1 ;; esac
    cur=$(ssh_alias_route "$alias"); [ -n "$cur" ] || return 1
    # shellcheck disable=SC2086  # two words on purpose: name and port
    if ssh_answers $cur; then return 1; fi
    host=$(ssh_base_host "${cur%% *}")
    if [ "$cur" = "$host 22" ]; then route=$(ssh_alt_route "$host"); else route="$host 22"; fi
    # shellcheck disable=SC2086
    [ -n "$route" ] && ssh_answers $route || return 1
    # shellcheck disable=SC2086
    known_host_add $route || return 1
    # shellcheck disable=SC2086
    ssh_alias_set_route "$alias" $route || return 1
    # shellcheck disable=SC2086
    ssh_route_note "$alias" "$host" $route
    return 0
}

# The box operators copy into an email or into the repository settings.
print_deploy_key_notice() {  # print_deploy_key_notice NAME PUBKEY-FILE REPO-PATH
    echo ""
    echo -e "${YELLOW}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo -e "${YELLOW}  DEPLOY KEY FOR $3 — ACTION REQUIRED${NC}"
    echo -e "${YELLOW}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo ""
    echo "  This key opens only that repository, read-only. Give it access:"
    echo "    • an ePHEM repository:  email the key to ephem@pheoc.com, with your"
    echo "      country or server name and the repository name in the subject"
    echo "    • your own repository:  Settings → Deploy keys → Add deploy key"
    echo ""
    echo -e "  ${GREEN}╔══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "  ${GREEN}║  COPY EVERYTHING BETWEEN THE LINES                          ║${NC}"
    echo -e "  ${GREEN}╚══════════════════════════════════════════════════════════════╝${NC}"
    echo ""
    echo -e "  ${CYAN}$(cat "$2")${NC}"
    echo ""
    echo -e "  ${GREEN}╔══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "  ${GREEN}║  END OF KEY                                                 ║${NC}"
    echo -e "  ${GREEN}╚══════════════════════════════════════════════════════════════╝${NC}"
    echo ""
}

# ── Instances (dev-multi) ─────────────────────
# The roster is .dev-instances, one name per line, written by
# scripts/dev-instances.sh. A name's position gives its ports: the first
# instance listens on 8010/8012, the next on 8020/8022, and so on.
INSTANCES_FILE="$EPHEM_ROOT/.dev-instances"
INSTANCES=()
INST_WEB_BASE=8010
INST_LONG_BASE=8012
INST_STEP=10

instances_load() {
    local n
    INSTANCES=()
    [ -f "$INSTANCES_FILE" ] || return 0
    while IFS= read -r n; do
        [ -n "$n" ] && INSTANCES+=("$n")
    done < "$INSTANCES_FILE"
    return 0
}

inst_index() {  # inst_index NAME → position, or 1 when unknown
    local i=0 n
    for n in "${INSTANCES[@]}"; do
        [ "$n" = "${1:-}" ] && { echo "$i"; return 0; }
        i=$((i + 1))
    done
    return 1
}

inst_port()      { local i; i=$(inst_index "$1") || return 1; echo $(( INST_WEB_BASE + INST_STEP * i )); }
inst_long_port() { local i; i=$(inst_index "$1") || return 1; echo $(( INST_LONG_BASE + INST_STEP * i )); }
inst_service()   { echo "odoo_$1"; }
inst_container() { echo "ephem-$1"; }
inst_addons()    { echo "odca$1"; }
inst_conf()      { echo "odoo-$1.conf"; }
inst_db()        { echo "ephem_$1"; }
inst_volume()    { echo "odoo-data-$1"; }

# The ePHEM clone of instance N: odcaN/$CORE_NAME, or odcaN itself while it
# is still the legacy layout (so the roster reads right before the move).
inst_core_dir() {
    local p="$EPHEM_ROOT/odca$1"
    if [ -d "$p/$CORE_NAME" ]; then echo "$p/$CORE_NAME"; else echo "$p"; fi
}
inst_branch()       { src_branch "$(inst_core_dir "$1")"; }          # of the core clone
inst_last_commit()  { src_last_commit "$(inst_core_dir "$1")"; }
inst_dirty_count()  { src_dirty_count "$(inst_core_dir "$1")"; }
inst_source_count() { addons_source_count "$EPHEM_ROOT/odca$1"; }
# "18_ephem_2 +2": the core branch, and how many other sources there are.
inst_branch_label() {
    local n; n=$(inst_source_count "$1")
    if [ "${n:-0}" -gt 1 ]; then echo "$(inst_branch "$1") +$((n - 1))"; else inst_branch "$1"; fi
}

# ── The Odoo a tool acts on ───────────────────
EPHEM_INSTANCE=""
ODOO_SVC=odoo
ODOO_CTN=ephem-app
ADDONS_DIR=""            # the mounted parent folder (host path)
ADDONS_NAME=addons       # its name, for messages
CORE_DIR=""              # the ePHEM clone inside it: $ADDONS_DIR/$CORE_NAME
ODOO_CONF=""
ODOO_DB=""
ODOO_VOL=odoo-data
ODOO_PORT=8069
ODOO_URL=""

stack_use_single() {
    EPHEM_INSTANCE=""
    ODOO_SVC=odoo; ODOO_CTN=ephem-app
    ADDONS_DIR="$EPHEM_ROOT/addons"; ADDONS_NAME=addons
    CORE_DIR="$ADDONS_DIR/$CORE_NAME"
    ODOO_CONF="$EPHEM_ROOT/odoo.conf"
    ODOO_DB=""; ODOO_VOL=odoo-data; ODOO_PORT=8069
    case "$EPHEM_MODE" in
        server) ODOO_URL=""; ODOO_PORT=$(direct_port) ;;
        *)      ODOO_URL="http://localhost:8069" ;;
    esac
}

stack_use_instance() {  # stack_use_instance NAME (must be in the roster)
    inst_index "$1" >/dev/null || return 1
    EPHEM_INSTANCE="$1"
    ODOO_SVC="odoo_$1"; ODOO_CTN="ephem-$1"
    ADDONS_DIR="$EPHEM_ROOT/odca$1"; ADDONS_NAME="odca$1"
    CORE_DIR="$ADDONS_DIR/$CORE_NAME"
    ODOO_CONF="$EPHEM_ROOT/odoo-$1.conf"
    ODOO_DB="ephem_$1"; ODOO_VOL="odoo-data-$1"
    ODOO_PORT=$(inst_port "$1"); ODOO_URL="http://localhost:$ODOO_PORT"
}

# Remember the instance for the next run (EPHEM_INSTANCE in .env).
stack_pin_instance() { set_env_key EPHEM_INSTANCE "$1"; }

# Mode, compose files, roster, and the Odoo to act on. In dev-multi the
# instance is the argument, else EPHEM_INSTANCE from .env, else the first in
# the roster. Returns 1 with STACK_ERROR set when the request cannot be met;
# the variables are still filled with the best available choice so a caller
# can print the error and carry on.
STACK_ERROR=""
stack_init() {  # stack_init [INSTANCE]
    local want="${1:-}"
    STACK_ERROR=""
    ephem_mode
    compose_files_init
    instances_load
    if [ "$EPHEM_MODE" != dev-multi ]; then
        stack_use_single
        [ -n "$want" ] && STACK_ERROR="This checkout is in $(ephem_mode_label) mode: there are no instances to choose from."
        [ -z "$STACK_ERROR" ]
        return
    fi
    if [ "${#INSTANCES[@]}" -eq 0 ]; then
        stack_use_single
        STACK_ERROR=".dev-instances is empty. Bring the stack up first:  bash scripts/dev-instances.sh up 1 2 3"
        return 1
    fi
    if [ ! -f "$EPHEM_ROOT/docker-compose.dev-multi.yml" ]; then
        STACK_ERROR="docker-compose.dev-multi.yml is missing. Regenerate it:  bash scripts/dev-instances.sh up ${INSTANCES[*]}"
    fi
    if [ -n "$want" ]; then
        if ! inst_index "$want" >/dev/null; then
            STACK_ERROR="No instance named '$want'. Configured: ${INSTANCES[*]}"
            want="${INSTANCES[0]}"
        fi
    else
        want=$(env_get EPHEM_INSTANCE)
        inst_index "$want" >/dev/null 2>&1 || want="${INSTANCES[0]}"
    fi
    stack_use_instance "$want"
    [ -z "$STACK_ERROR" ]
}

# ── Reaching a filestore ──────────────────────
FILESTORE="/var/lib/odoo/.local/share/Odoo/filestore"
FS_PARENT="/var/lib/odoo/.local/share/Odoo"

# Run a shell command against one Odoo service's data volume. Prefers the
# running container; falls back to a throwaway one (same volumes, no
# dependencies started) so the filestore stays reachable while Odoo is
# stopped. stdin is closed: a stray exec must never swallow a menu's own
# keyboard input.
odoo_sh_on() {  # odoo_sh_on SERVICE 'shell command'
    if [ "$(svc_state "$1")" = "running" ]; then
        compose exec -T "$1" sh -c "$2" </dev/null
    else
        compose run --rm -T --no-deps --entrypoint sh "$1" -c "$2" </dev/null
    fi
}

# Same, but stdin IS passed through (a restore streams an archive in). Kept
# separate so no ordinary call can eat menu input by accident.
odoo_pipe_on() {  # odoo_pipe_on SERVICE 'shell command' < file
    if [ "$(svc_state "$1")" = "running" ]; then
        compose exec -T "$1" sh -c "$2"
    else
        compose run --rm -T --no-deps --entrypoint sh "$1" -c "$2"
    fi
}

# The service a filestore operation should go to. A caller sets ODOO_SH_SVC
# (fs_svc_for gives the right one per database); otherwise the pinned Odoo.
odoo_sh()   { odoo_sh_on   "${ODOO_SH_SVC:-$ODOO_SVC}" "$1"; }
odoo_pipe() { odoo_pipe_on "${ODOO_SH_SVC:-$ODOO_SVC}" "$1"; }

# Which instance's volume holds (or should hold) the filestore of a database.
# Postgres is shared in dev-multi, filestores are not: ephem_2's attachments
# live in odoo-data-2 whichever instance the menu is pinned to. Order:
#   1. the instance the name points at (ephem_2, ephem_2_copy → instance 2)
#      when that instance's volume has the folder. A stale copy left in
#      another volume (instance 1 once ran ephem_2) must not win.
#   2. the pinned instance, then any other instance, that has the folder.
#   3. for a folder that does not exist yet: the instance the name points
#      at, else the pinned instance.
declare -A FS_SVC_CACHE=()
fs_svc_for() {  # fs_svc_for DBNAME → service
    [ "$EPHEM_MODE" = dev-multi ] || { echo "$ODOO_SVC"; return 0; }
    local hit="${FS_SVC_CACHE[$1]:-}"
    [ -n "$hit" ] && { echo "$hit"; return 0; }
    local n svc="" named=""
    for n in "${INSTANCES[@]}"; do
        case "$1" in "ephem_$n"|"ephem_${n}_"*) named="odoo_$n"; break ;; esac
    done
    if [ -n "$named" ] && odoo_sh_on "$named" "test -d $FILESTORE/$1" >/dev/null 2>&1; then
        svc="$named"
    elif odoo_sh_on "$ODOO_SVC" "test -d $FILESTORE/$1" >/dev/null 2>&1; then
        svc="$ODOO_SVC"
    else
        for n in "${INSTANCES[@]}"; do
            [ "odoo_$n" = "$ODOO_SVC" ] || [ "odoo_$n" = "$named" ] && continue
            if odoo_sh_on "odoo_$n" "test -d $FILESTORE/$1" >/dev/null 2>&1; then
                svc="odoo_$n"; break
            fi
        done
    fi
    [ -z "$svc" ] && svc="${named:-$ODOO_SVC}"
    FS_SVC_CACHE[$1]="$svc"
    echo "$svc"
}

# The instance name behind a service ("odoo_2" → "2"), "" for the single odoo.
svc_instance() { case "$1" in odoo_*) echo "${1#odoo_}" ;; *) echo "" ;; esac; }

# ── age, and the key backups are encrypted to ──
# BACKUP_AGE_RECIPIENT in .env holds a public key of age. There are two
# kinds: the classic one (age1..., 62 characters) and the post-quantum one
# (age1pq1..., about 2000 characters). A backup encrypted to a classic key
# can be opened one day by whoever kept a copy and has a quantum computer by
# then; one encrypted to a post-quantum key cannot.
#
# The post-quantum kind needs age 1.3 or later, on this server and wherever
# a backup is opened again. The age Ubuntu packages is older (1.1 on 24.04,
# 1.2 on 26.04) and refuses such a key. A newer age put in /usr/local/bin by
# hand is found here from cron too, whose PATH leaves that folder out.

# age_bin → the newest age on this server (every one on PATH, and
# /usr/local/bin), or nothing. Of two with the same version, the first.
# Always 0: a script under set -e reads the answer, not the code.
age_bin() {
    local c v best="" bv=""
    while IFS= read -r c; do
        { [ -n "$c" ] && [ -x "$c" ]; } || continue
        v="$("$c" --version 2>/dev/null | head -n1 | sed 's/^v//' || true)"
        printf '%s' "$v" | grep -Eq '^[0-9]+(\.[0-9]+)*$' || v=0
        if [ -z "$best" ] || { [ "$v" != "$bv" ] && [ "$(printf '%s\n%s\n' "$bv" "$v" | sort -V | tail -n1)" = "$v" ]; }; then
            best="$c"; bv="$v"
        fi
    done < <(type -aP age 2>/dev/null || true; echo /usr/local/bin/age)
    [ -z "$best" ] || printf '%s\n' "$best"
}
age_version() {  # age_version [BINARY] → 1.1.1, or nothing
    local b="${1:-$(age_bin)}"
    [ -n "$b" ] || return 0
    "$b" --version 2>/dev/null | head -n1 | sed 's/^v//' || true
}
age_key_is_pq() { case "$1" in age1pq1*) return 0 ;; *) return 1 ;; esac; }
# Does this age open what a post-quantum key encrypted? (1.3 or later)
age_opens_pq() {  # age_opens_pq [BINARY]
    local v; v="$(age_version "${1:-}")"
    printf '%s' "$v" | grep -Eq '^[0-9]+(\.[0-9]+)*$' || return 1
    [ "$(printf '1.3\n%s\n' "$v" | sort -V | head -n1)" = 1.3 ]
}

# backup_key_problem KEY → nothing and 0 when this server's age encrypts to
# that key; else the reason in lines for a person, and 1. The key is tried
# on one byte, so age itself decides, whatever its version.
backup_key_problem() {
    local key="$1" bin err
    bin="$(age_bin)"
    if [ -z "$bin" ]; then
        echo "BACKUP_AGE_RECIPIENT is set but 'age' is not installed."
        echo "Install it with: sudo apt install -y age"
        return 1
    fi
    err="$(printf 'x' | "$bin" -r "$key" 2>&1 >/dev/null)" && return 0
    if age_key_is_pq "$key" && ! age_opens_pq "$bin"; then
        echo "BACKUP_AGE_RECIPIENT holds a post-quantum key (age1pq1...), and the age on this"
        echo "server ($(age_version "$bin"), $bin) is too old for it: such a key needs age 1.3 or later."
        echo "Ubuntu's own package is older. README, Backups, \"A post-quantum key\" says what to do."
    else
        echo "age does not take the key in BACKUP_AGE_RECIPIENT: $(age_reason "$err")"
        if age_key_is_pq "$key"; then
            echo "A post-quantum key is one line of about 2000 characters: was it cut short when pasted?"
        else
            echo "It is the one line starting with age1 that age-keygen printed: whole, with nothing around it."
        fi
    fi
    return 1
}
# What age said, for a person: its error line (not a warning before it),
# without its prefix, and without the key it repeats (2000 characters long
# when it is a post-quantum one).
age_reason() {  # age_reason STDERR-TEXT
    { printf '%s\n' "$1" | grep -m1 '^age: error: ' || printf '%s\n' "$1" | head -n1; } \
        | sed -e 's/^age: error: //' -e 's/ "age1[a-z0-9]*"//' | tr -cd '[:print:]' | cut -c1-160
}

# One tar.gz of every filestore this checkout owns, to stdout: one directory
# per database at the top level, the layout scripts/backup.sh has always
# written and the restore menu reads. Mounts the data volumes directly, so it
# works while Odoo is stopped and, in dev-multi, gathers every instance's
# volume into a single archive. Exit 3 = no filestore exists yet.
filestore_archive() {
    local proj n vol tag
    local -a mounts=()
    proj=$(compose_project)
    if [ "$EPHEM_MODE" = dev-multi ]; then
        for n in "${INSTANCES[@]}"; do
            vol="${proj}_odoo-data-$n"
            if docker volume inspect "$vol" >/dev/null 2>&1; then
                mounts+=(-v "$vol:/fs/$n:ro")
            else
                echo "  note: instance $n has no data volume yet ($vol), nothing to archive" >&2
            fi
        done
    else
        vol="${proj}_odoo-data"
        docker volume inspect "$vol" >/dev/null 2>&1 && mounts+=(-v "$vol:/fs/single:ro")
    fi
    [ "${#mounts[@]}" -eq 0 ] && return 3
    # The sh inside collects only the filestore folders that exist, so an
    # instance that has never created a database cannot fail the whole run.
    docker run --rm "${mounts[@]}" --entrypoint sh "$(stack_image)" -c '
        set --
        for d in /fs/*/.local/share/Odoo/filestore; do
            [ -d "$d" ] && set -- "$@" -C "$d" .
        done
        [ $# -eq 0 ] && exit 3
        exec tar -czf - "$@"'
}

# ── Databases (shared Postgres) ───────────────
# Run a PostgreSQL client program (psql, pg_dump, pg_isready) against the
# database server, wherever it is. Every script goes through here, so none of
# them knows where the database lives.
#   local     inside the db container, over its socket (no password)
#   external  inside the Odoo container, whose environment holds the address
#             (PGHOST, PGPORT), the password (PGPASSWORD) and the TLS settings
#             (PGSSLMODE, and PGSSLROOTCERT when the certificate is checked); a
#             throwaway container of the same service while Odoo is stopped
# stdin is passed through (a restore streams a dump in): close it with
# </dev/null on every call that sends none.
db_exec() {  # db_exec PROGRAM [ARG...]
    local svc="${ODOO_SVC:-odoo}"
    if db_external; then
        # LC_ALL: the image's psql and pg_dump are wrappers that complain on
        # every call about a locale the image does not have.
        if [ "$(svc_state "$svc")" = running ]; then
            compose exec -T -e LC_ALL=C.UTF-8 "$svc" "$@"
        else
            compose run --rm -T --no-deps -e LC_ALL=C.UTF-8 --entrypoint "$1" "$svc" "${@:2}"
        fi
    else
        compose exec -T db "$@"
    fi
}

# running, or why not: stopped | absent for ePHEM's own container, unreachable
# for a database on another server (no answer on its port within 5 seconds).
db_state() {
    if db_external; then
        # -d postgres: with no database named, the client asks for one named
        # after the role, and the other server writes a FATAL line into its
        # log at every look ("database ... does not exist"), for its
        # administrator to wonder about.
        if db_exec pg_isready -q -t 5 -d postgres </dev/null >/dev/null 2>&1; then echo running; else echo unreachable; fi
    else
        svc_state db
    fi
}

# ── The database server's certificate: how long it has left ──
# With the certificate checked (DB_SSLMODE=verify-full) an expired one stops
# Odoo altogether: no connection is made any more. The check says how long it
# has left, but only to somebody who runs it. So the end of its validity is
# kept in a small file next to the authority file, and read from there with
# no network: the menu shows a line once fewer than DB_CERT_WARN_DAYS days
# are left, and the nightly backup writes one into its log. The file is
# written by the check, by the status screen, by the backup and, at most once
# a day and in the background, when the menu opens.
DB_CERT_STAMP="$DB_CLIENT_DIR/server-cert.expires"    # one line: seconds since 1970
DB_CERT_WARN_DAYS=30

db_cert_tracked() { db_external && [ "$(db_sslmode)" = verify-full ]; }

# Ask the server, through the running Odoo container (it holds the address
# and the authority file), and write the answer down. Quiet, and never the
# reason a caller fails: no answer leaves the file as it is.
db_cert_refresh() {
    local svc="${ODOO_SVC:-odoo}" answer when host port
    if ! db_cert_tracked; then rm -f "$EPHEM_ROOT/$DB_CERT_STAMP" 2>/dev/null; return 0; fi
    [ "$(svc_state "$svc")" = running ] || return 0
    answer=$(compose exec -T "$svc" python3 -I - < "$EPHEM_ROOT/scripts/db-cert-expiry.py" 2>/dev/null | tr -d '\r') || answer=""
    read -r when host port <<< "$answer" || true
    [[ "${when:-}" =~ ^[0-9]+$ ]] || return 0
    # A container that was started for an earlier server (setup is on its way
    # to another one) answers for that one: not what .env names now.
    [ "${host:-}" = "$(db_host)" ] && [ "${port:-}" = "$(db_port)" ] || return 0
    printf '%s\n' "$when" > "$EPHEM_ROOT/$DB_CERT_STAMP" 2>/dev/null || true
    return 0
}

# The end of validity as the file has it; nothing when it is not known.
db_cert_end() {
    local when
    db_cert_tracked || return 0
    when=$(head -1 "$EPHEM_ROOT/$DB_CERT_STAMP" 2>/dev/null) || return 0
    if [[ "$when" =~ ^[0-9]+$ ]]; then echo "$when"; fi
    return 0
}

# Whole days left (0 on its last day, negative once it has expired); nothing
# when the end is not known.
db_cert_days() {
    local when left
    when=$(db_cert_end); [ -n "$when" ] || return 0
    left=$(( when - $(date +%s) ))
    if [ "$left" -ge 0 ]; then echo $(( left / 86400 )); else echo $(( -((-left + 86399) / 86400) )); fi
}

db_cert_date() {  # db_cert_date EPOCH → 2027-01-31
    date -u -d "@$1" +%F 2>/dev/null || date -u -r "$1" +%F 2>/dev/null || echo "?"
}

# For a status row: "valid until 2027-01-31 (364 days)". Nothing when the
# end is not known.
db_cert_status_text() {
    local when days
    when=$(db_cert_end); [ -n "$when" ] || return 0
    days=$(db_cert_days)
    if [ "$days" -lt 0 ]; then
        echo "EXPIRED on $(db_cert_date "$when"): Odoo cannot connect until it is renewed"
    elif [ "$days" -lt "$DB_CERT_WARN_DAYS" ]; then
        echo "expires in $days day(s), on $(db_cert_date "$when"): to be renewed now"
    else
        echo "valid until $(db_cert_date "$when") ($days days)"
    fi
}

# The warning, as plain lines (the caller adds its own mark and indent).
# Nothing while there is time left, or while the end is not known.
db_cert_warning() {
    local when days
    when=$(db_cert_end); [ -n "$when" ] || return 0
    days=$(db_cert_days)
    [ "$days" -lt "$DB_CERT_WARN_DAYS" ] || return 0
    if [ "$days" -lt 0 ]; then
        echo "The certificate of the database server ($(db_host)) expired on $(db_cert_date "$when")."
        echo "Odoo cannot connect to it until its administrator has renewed it."
    else
        echo "The certificate of the database server ($(db_host)) expires in $days day(s), on $(db_cert_date "$when")."
        echo "Once it has expired Odoo cannot connect at all: ask its administrator to renew it now."
    fi
    echo "A new certificate from the same authority needs nothing here. A new self signed one:"
    echo "bash setup.sh, with its file. To look again: bash scripts/external-db.sh check"
}

# What to tell someone when db_state is not "running".
db_down_text() {  # db_down_text [HOW TO START SERVICES]
    if db_external; then
        echo "The database server $(db_host):$(db_port) does not answer. Find out why: bash scripts/external-db.sh check"
    else
        echo "The database container is not running: start it first${1:+ ($1)}."
    fi
}

# For a status line: where the database is.
db_where_text() {
    if db_external; then echo "$(db_host):$(db_port), another server, $(db_protection_text)"; else echo "this server (container ephem-db)"; fi
}

# The databases that are ePHEM's, as a WHERE clause on pg_database. On a
# server of its own container that is every database. On another server it is
# only the ones the application's role owns: that server may hold databases of
# other systems, and ePHEM must never list, dump, restore over or drop those.
# (Odoo's own database manager applies the same rule.)
db_list_where() {
    local w="datistemplate = false AND datname NOT IN ('postgres')"
    if db_external; then
        w="$w AND datdba = (SELECT oid FROM pg_roles WHERE rolname = current_user)"
    fi
    printf '%s' "$w"
}

list_dbs() {
    db_exec psql -U "$DB_USER" -d postgres -t -A -c \
        "SELECT datname FROM pg_database WHERE $(db_list_where) ORDER BY datname;" \
        </dev/null 2>/dev/null | tr -d '\r'
}

# ── Sign-in to a database ─────────────────────
# What nothing shows until somebody tries it: a login that opens with a
# password everybody knows (a database made by hand, or restored from a
# developer's machine, still has admin with the password admin), no rule for
# new passwords, administrators who sign in with a password alone. Asked of
# the database itself. Nothing here changes anything.
WEAK_LOGIN_MAX=60      # users tried in one database, administrators first

# One answer of one database, as text (empty when it could not be asked).
_db_ask() {  # _db_ask DB SQL
    db_exec psql -U "$DB_USER" -d "$1" -At -c "$2" </dev/null 2>/dev/null | tr -d '\r'
}

# An Odoo database, or something else that lives under ePHEM's role?
db_is_odoo() {  # db_is_odoo DB
    [ "$(_db_ask "$1" "SELECT to_regclass('public.res_users') IS NOT NULL")" = t ]
}

# SQL that is true for a user u who is an administrator (the group Settings);
# "false" for a database whose tables are not laid out the way Odoo 18 does.
_db_admin_sql() {  # _db_admin_sql DB
    if [ "$(_db_ask "$1" "SELECT to_regclass('public.res_groups_users_rel') IS NOT NULL")" = t ]; then
        printf '%s' "EXISTS (SELECT 1 FROM res_groups_users_rel r JOIN ir_model_data d ON d.res_id = r.gid AND d.model = 'res.groups' AND d.module = 'base' AND d.name = 'group_system' WHERE r.uid = u.id)"
    else
        printf 'false'
    fi
}

# The logins that open with a password everybody knows, the way
# scripts/weak-logins.py prints them: "open<TAB>login<TAB>password<TAB>t|f"
# (t: an administrator), then "tested<TAB>N<TAB>TOTAL<TAB>UNREADABLE". Only
# the users who work in the application are tried (not portal users), and
# only the ones who have a password. The stored passwords go from psql to
# python3 in the Odoo container through a pipe: never into a variable, a
# file or a command line. Returns 1, printing nothing, when the database or
# the Odoo image could not be asked.
db_weak_logins() {  # db_weak_logins DB
    local db="$1" svc="${ODOO_SVC:-odoo}" code sql found
    code="$(cat "$EPHEM_ROOT/scripts/weak-logins.py" 2>/dev/null)"
    [ -n "$code" ] || return 1
    sql="SELECT u.login, $(_db_admin_sql "$db") AS adm, count(*) OVER (), u.password
           FROM res_users u
          WHERE u.active AND COALESCE(u.share, false) = false AND COALESCE(u.password, '') <> ''
          ORDER BY adm DESC, u.id LIMIT $WEAK_LOGIN_MAX"
    # What comes back holds logins and the known words that opened them, no
    # stored password: that may sit in a variable.
    found="$(
        set -o pipefail
        if [ "$(svc_state "$svc")" = running ]; then
            db_exec psql -U "$DB_USER" -d "$db" -At -F $'\037' -c "$sql" </dev/null 2>/dev/null \
                | compose exec -T "$svc" python3 -I -c "$code" 2>/dev/null
        else
            db_exec psql -U "$DB_USER" -d "$db" -At -F $'\037' -c "$sql" </dev/null 2>/dev/null \
                | compose run --rm -T --no-deps --entrypoint python3 "$svc" -I -c "$code" 2>/dev/null
        fi
    )" || return 1
    [ -n "$found" ] || return 1
    printf '%s\n' "$found" | tr -d '\r'
}

# For the Security check and for a restore, the lines about one database:
# "TAG<TAB>text". TAG is ok, warn, bad or note; "more" is a second line of
# the one above; "open<TAB>login<TAB>password<TAB>t|f" is one login found
# open, for the caller to list.
db_signin_logins() {  # db_signin_logins DB
    local db="$1" out tested=0 total=0 unread=0 n rest=""
    if ! out="$(db_weak_logins "$db")" || [ -z "$out" ]; then
        printf 'note\t%s: the passwords everybody knows could not be tried (the database or the Odoo image did not answer)\n' "$db"
        return 0
    fi
    IFS=$'\t' read -r _ tested total unread <<< "$(printf '%s\n' "$out" | grep '^tested' | tail -n1)"
    tested="${tested:-0}"; total="${total:-0}"; unread="${unread:-0}"
    n="$(printf '%s\n' "$out" | grep -c '^open' || true)"
    [ "$total" -gt $((tested + unread)) ] 2>/dev/null \
        && rest=" (the first $((tested + unread)) of $total were tried, administrators first)"
    if [ "$n" -gt 0 ]; then
        if [ "$n" -eq 1 ]; then
            printf 'bad\t%s: 1 login opens with a password everybody knows%s:\n' "$db" "$rest"
        else
            printf 'bad\t%s: %s logins open with a password everybody knows%s:\n' "$db" "$n" "$rest"
        fi
        printf '%s\n' "$out" | grep '^open'
    elif [ "$tested" -eq 0 ] && [ "$unread" -eq 0 ]; then
        printf 'note\t%s: no user of it signs in with a password\n' "$db"
    elif [ "$tested" -eq 1 ]; then
        printf 'ok\t%s: its one user does not open with a password everybody knows%s\n' "$db" "$rest"
    else
        printf 'ok\t%s: none of its %s users opens with a password everybody knows%s\n' "$db" "$tested" "$rest"
    fi
    [ "$unread" -gt 0 ] && printf 'more\t%s more could not be tried: their passwords are stored the way Odoo kept them before version 12\n' "$unread"
    return 0
}

db_signin_rules() {  # db_signin_rules DB
    local db="$1" facts pol_state="" pol_min="" tfa_state="" tfa_force="" tfa_policy="" line
    local admins=0 alone=0 names="" more=0
    facts="$(db_exec psql -U "$DB_USER" -d "$db" -At \
        -c "SELECT 'pol|' || COALESCE((SELECT state FROM ir_module_module WHERE name = 'auth_password_policy'), 'absent') || '|' || COALESCE((SELECT value FROM ir_config_parameter WHERE key = 'auth_password_policy.minlength'), '')" \
        -c "SELECT 'tfa|' || COALESCE((SELECT state FROM ir_module_module WHERE name = 'auth_totp'), 'absent') || '|' || COALESCE((SELECT state FROM ir_module_module WHERE name = 'auth_totp_mail_enforce'), 'absent') || '|' || COALESCE((SELECT value FROM ir_config_parameter WHERE key = 'auth_totp.policy'), '')" \
        -c "SELECT 'adm|' || (CASE WHEN COALESCE(u.totp_secret, '') <> '' THEN 'y' ELSE 'n' END) || '|' || u.login FROM res_users u WHERE u.active AND COALESCE(u.share, false) = false AND $(_db_admin_sql "$db") ORDER BY u.id" \
        </dev/null 2>/dev/null | tr -d '\r')"
    while IFS= read -r line; do
        case "$line" in
            pol\|*) IFS='|' read -r _ pol_state pol_min <<< "$line" ;;
            tfa\|*) IFS='|' read -r _ tfa_state tfa_force tfa_policy <<< "$line" ;;
            adm\|y\|*) admins=$((admins + 1)) ;;
            adm\|n\|*) admins=$((admins + 1)); alone=$((alone + 1))
                       if [ "$alone" -le 5 ]; then names="${names:+$names, }${line#adm|n|}"; else more=$((more + 1)); fi ;;
        esac
    done <<< "$facts"
    if [ -z "$pol_state" ]; then
        printf 'note\t%s: its settings for passwords and two-factor sign-in could not be read\n' "$db"
        return 0
    fi

    # The rule for new passwords.
    case "$pol_min" in ''|*[!0-9]*) pol_min=0 ;; esac
    if [ "$pol_state" != installed ]; then
        printf 'warn\t%s: no rule for new passwords: a user may choose 1234 (the module Password Policy is not installed)\n' "$db"
        printf 'more\tInstall it and ask for 12 characters or more: HARDENING.md, section 5\n'
    elif [ "$pol_min" -ge 12 ]; then
        printf 'ok\t%s: a new password needs %s characters or more\n' "$db" "$pol_min"
    else
        if [ "$pol_min" -eq 0 ]; then
            printf 'warn\t%s: a new password may be of any length\n' "$db"
        else
            printf 'warn\t%s: a new password needs only %s characters\n' "$db" "$pol_min"
        fi
        printf 'more\tAsk for 12 or more: Settings, General Settings, Permissions, Minimum Password Length\n'
    fi

    # The second factor. Asked of everybody by a setting, or else looked at
    # for the administrators one by one.
    if [ "$tfa_state" != installed ]; then
        printf 'warn\t%s: two-factor sign-in is not available (the module auth_totp is not installed)\n' "$db"
    elif [ "$tfa_force" = installed ] && [ "$tfa_policy" = all_required ]; then
        printf 'ok\t%s: every user needs a second factor to sign in (a code by email for those without an app)\n' "$db"
    elif [ "$tfa_force" = installed ] && [ "$tfa_policy" = employee_required ]; then
        printf 'ok\t%s: every user who works in the application needs a second factor to sign in (a code by email for those without an app)\n' "$db"
    elif [ "$admins" -eq 0 ]; then
        printf 'note\t%s: its administrators could not be listed, so two-factor sign-in was not looked at\n' "$db"
    elif [ "$alone" -eq 0 ]; then
        if [ "$admins" -eq 1 ]; then
            printf 'ok\t%s: its administrator signs in with a second factor\n' "$db"
        else
            printf 'ok\t%s: all %s administrators sign in with a second factor\n' "$db" "$admins"
        fi
    else
        [ "$more" -gt 0 ] && names="$names and $more more"
        if [ "$admins" -eq 1 ]; then
            printf 'warn\t%s: its administrator signs in with a password alone: %s\n' "$db" "$names"
        else
            printf 'warn\t%s: %s of %s administrators sign in with a password alone: %s\n' "$db" "$alone" "$admins" "$names"
        fi
        printf 'more\tTo turn it on: Preferences (in the menu under the user'"'"'s name), Account Security, Two-factor authentication\n'
        printf 'more\tTo ask it of everybody at once: HARDENING.md, section 5\n'
    fi
    return 0
}

# The ERROR lines of a restore log that are real. Two kinds are not:
#  - one line when a dump written by a newer pg_dump is loaded into an older
#    server: the dump sets transaction_timeout, which only PostgreSQL 17 and
#    later know. It happens as soon as the dump tool is the app image's
#    (version 18) and the server is older, the normal case with a database on
#    another server.
#  - one line per table when the dump comes from a server whose role had
#    another name (a move to another database server, a dump from elsewhere):
#    "ALTER ... OWNER TO oldrole" fails, and the object stays with the role
#    that loads it, which is the application's and the one it should have.
#    restore_foreign_roles names those roles, for a line that says so.
restore_error_count() {  # restore_error_count LOGFILE
    local n
    n=$(grep '^ERROR' "$1" 2>/dev/null \
        | grep -vcE 'unrecognized configuration parameter "transaction_timeout"|role "[^"]*" does not exist') || true
    echo "${n:-0}"
}
restore_foreign_roles() {  # restore_foreign_roles LOGFILE → "odoo" or "odoo, other", empty when none
    grep '^ERROR' "$1" 2>/dev/null | sed -n 's/.*role "\([^"]*\)" does not exist.*/\1/p' | sort -u | paste -sd, - | sed 's/,/, /g' || true
}

# ── Moving databases to the other server ──────
# setup.sh, on the run that takes a server from its own database container to
# a PostgreSQL elsewhere: the databases are copied over before Odoo starts on
# the other side. The originals are only read, and stay in this server's
# volume. The two ends are functions, so that a test can put its own in place:
#   db_local  this server's own container. The base compose file only: the
#             override of a server whose database is elsewhere has no db service.
#   db_other  the other server, from a throwaway container of the Odoo service:
#             it carries the address, the role, the password and the protection.
#             Never the running Odoo, which until the move is over still has the
#             settings of the container. An authority file typed in this run is
#             read from where it waits (ca.crt.new).
db_local() { docker compose -f "$EPHEM_ROOT/docker-compose.yml" exec -T db "$@"; }
db_other() {
    local -a ca=()
    if [ -s "$EPHEM_ROOT/$DB_CA_FILE.new" ]; then ca=(-e "PGSSLROOTCERT=/etc/ephem-db-client/ca.crt.new"); fi
    compose run --rm -T --no-deps -e LC_ALL=C.UTF-8 ${ca[@]+"${ca[@]}"} --entrypoint "$1" odoo "${@:2}"
}

# What a database holds, as one line: "412 tables, 1830455 rows". Exact: it
# counts every table, so it is for the two sides of a move, with Odoo stopped.
# Empty when the database cannot be read.
db_content_line() {  # db_content_line db_local|db_other ROLE DATABASE
    "$1" psql -U "$2" -d "$3" -X -t -A -q -c "
        SELECT count(*) || ' tables, ' || coalesce(sum((xpath('/row/n/text()',
               query_to_xml(format('SELECT count(*) AS n FROM %I.%I', schemaname, tablename),
                            false, true, '')))[1]::text::bigint), 0) || ' rows'
        FROM pg_tables WHERE schemaname NOT IN ('pg_catalog', 'information_schema')" \
        </dev/null 2>/dev/null | tr -d '\r' || true
}

# The copies a move that failed made on the other server: taken away again,
# so that the next attempt finds that server as this one did.
db_move_drop() {  # db_move_drop ROLE NAME...
    local role="$1" n
    shift
    for n in "$@"; do
        if db_other psql -U "$role" -d postgres -X -q -c "DROP DATABASE IF EXISTS \"$n\";" </dev/null >/dev/null 2>&1; then
            echo -e "  ${CYAN}→${NC} $n: the copy on the other server was taken away again"
        else
            echo -e "  ${YELLOW}!${NC} $n: an unfinished copy is still on the other server. Its administrator drops it:"
            echo "     DROP DATABASE \"$n\";"
        fi
    done
}

# Copy databases from this server's container to the other server, and compare
# each copy with its original. Odoo must be stopped by the caller: nothing may
# be written while this runs. Returns 0 when every copy is there and equal
# (DB_MOVED lists them). Returns 1 with the other server as it was found: a
# name that already exists there stops the move before anything is copied,
# and when one copy fails, the copies this call made are dropped again.
DB_MOVED=()
db_move_to_other() {  # db_move_to_other LOCAL_ROLE OTHER_ROLE NAME...
    local from_role="$1" to_role="$2" name there size log rc errs src dst out clash=0
    local -a made=()
    shift 2
    DB_MOVED=()
    for name in "$@"; do
        case "$name" in
            ''|*[\"\'\\[:space:]]*)
                echo -e "  ${RED}✗${NC} '$name': a name with a quote, a backslash or a space in it cannot be moved by setup."
                return 1 ;;
        esac
    done
    there=$(db_other psql -U "$to_role" -d postgres -X -t -A -q -c "SELECT datname FROM pg_database" </dev/null 2>/dev/null) || there=""
    there=$(printf '%s\n' "$there" | tr -d '\r')
    if [ -z "$there" ]; then
        echo -e "  ${RED}✗${NC} The other server did not give the list of its databases: nothing was copied."
        return 1
    fi
    for name in "$@"; do
        if grep -qxF -- "$name" <<< "$there"; then
            echo -e "  ${RED}✗${NC} The other server already has a database named '$name'."
            clash=1
        fi
    done
    if [ "$clash" = 1 ]; then
        echo "     Nothing was copied. Two databases cannot have one name there: its administrator"
        echo "     renames or drops the one that is there, or the one here is renamed first."
        return 1
    fi
    for name in "$@"; do
        size=$(db_local psql -U "$from_role" -d postgres -X -t -A -q -c \
               "SELECT pg_size_pretty(pg_database_size('$name'))" </dev/null 2>/dev/null | tr -d '\r') || size=""
        echo -e "  ${CYAN}→${NC} $name${size:+ ($size)}: copying, this can take a while"
        # Its output is kept back: on a terminal, compose adds its own progress
        # lines to it. Shown only when the database could not be created.
        if ! out=$(db_other psql -U "$to_role" -d postgres -X -q -c \
             "CREATE DATABASE \"$name\" WITH TEMPLATE template0 ENCODING 'UTF8';" </dev/null 2>&1); then
            echo -e "  ${RED}✗${NC} $name: could not be created on the other server."
            printf '%s\n' "$out" | grep -E 'ERROR|FATAL|error:' | head -3 | sed 's/^/     /' || true
            [ "${#made[@]}" -gt 0 ] && db_move_drop "$to_role" "${made[@]}"
            return 1
        fi
        made+=("$name")
        log=$(mktemp)
        rc=0
        # Without owners: everything belongs to the role that loads it, the one
        # ePHEM uses there. A dump that stops halfway leaves a mark, because
        # the exit code of a pipe is the one of its last command.
        { db_local pg_dump -U "$from_role" -d "$name" --no-owner --no-privileges </dev/null 2>"$log.dump" \
              || echo failed > "$log.stopped"; } \
            | db_other psql -U "$to_role" -d "$name" -X -q >"$log" 2>&1 || rc=$?
        errs=$(restore_error_count "$log")
        if [ -s "$log.stopped" ] || [ "$rc" -ne 0 ] || [ "${errs:-0}" -gt 0 ]; then
            echo -e "  ${RED}✗${NC} $name: the copy did not go through."
            if [ -s "$log.stopped" ]; then
                echo "     Reading it from this server stopped:"; head -3 "$log.dump" | sed 's/^/       /'
            else
                echo "     The other server refused part of it:"; grep '^ERROR' "$log" | head -3 | sed 's/^/       /'
            fi
            rm -f "$log" "$log.dump" "$log.stopped"
            db_move_drop "$to_role" "${made[@]}"
            return 1
        fi
        rm -f "$log" "$log.dump" "$log.stopped"
        src=$(db_content_line db_local "$from_role" "$name"); dst=$(db_content_line db_other "$to_role" "$name")
        if [ -z "$src" ] || [ "$src" != "$dst" ]; then
            echo -e "  ${RED}✗${NC} $name: the copy does not hold what the original holds."
            echo "     here: ${src:-could not be counted}   there: ${dst:-could not be counted}"
            db_move_drop "$to_role" "${made[@]}"
            return 1
        fi
        echo -e "  ${GREEN}✓${NC} $name: copied, and the same on both sides ($src)"
        DB_MOVED+=("$name")
    done
    return 0
}

# ── Leftovers from another mode ───────────────
# Files and containers a previous mode left behind. One line each on stdout;
# returns 1 when something was found, 0 when clean.
stack_leftovers() {
    local found=0 ov="$EPHEM_ROOT/docker-compose.override.yml" c st
    if [ "$EPHEM_MODE" = dev-multi ]; then
        if [ -f "$ov" ]; then
            echo "docker-compose.override.yml: the single-instance override. The multi stack ignores it, but a plain 'docker compose' command still loads it and would start ephem-app."
            found=1
        fi
        st=$(docker inspect -f '{{.State.Status}}' ephem-app 2>/dev/null) || st=""
        if [ -n "$st" ]; then
            echo "container ephem-app ($st): the single-instance Odoo, not part of the multi stack."
            found=1
        fi
    else
        while IFS= read -r c; do
            case "$c" in
                ""|ephem-app|ephem-db|ephem-nginx|ephem-certbot|ephem-office|ephem-office-gate) continue ;;
            esac
            st=$(docker inspect -f '{{.State.Status}}' "$c" 2>/dev/null) || st="?"
            echo "container $c ($st): from multi-instance mode (scripts/dev-instances.sh)."
            found=1
        done < <(docker ps -a --filter "name=^ephem-" --format '{{.Names}}' 2>/dev/null)
        if [ -f "$EPHEM_ROOT/docker-compose.dev-multi.yml" ]; then
            echo "docker-compose.dev-multi.yml: the multi-instance stack file (unused in $EPHEM_MODE mode)."
            found=1
        fi
    fi
    [ "$found" -eq 0 ]
}

# Remove the single-instance override setup.sh generated. A file without
# that header was written by hand and is left alone (returns 1).
retire_single_override() {
    local ov="$EPHEM_ROOT/docker-compose.override.yml"
    [ -f "$ov" ] || return 0
    if grep -q 'generated by setup.sh' "$ov"; then
        rm -f "$ov"
        echo -e "  ${GREEN}✓${NC} removed docker-compose.override.yml (single-instance override generated by setup.sh)"
        return 0
    fi
    echo -e "  ${YELLOW}!${NC} docker-compose.override.yml was not generated by setup.sh, left in place."
    echo "     A plain 'docker compose up' would use it; move it away if you no longer need it."
    return 1
}

# ── Doctor ────────────────────────────────────
# Scan one Odoo service's recent log for the failures people hit most, and
# print the fix. Reads a stopped container's log too: that is where the
# reason it stopped is.
stack_doctor() {  # stack_doctor SERVICE
    local svc="$1" LOGS found=0 MISSING n
    echo -e "${CYAN}${BOLD}Doctor: scanning the last 300 log lines of $svc${NC}"
    echo ""
    if [ "$(svc_state "$svc")" != running ]; then
        echo -e "${YELLOW}!${NC} $svc is $(svc_detail "$svc")."
        echo ""
    fi
    # Docker refusing to start the container is not in Odoo's log.
    local err; err=$(svc_start_error "$svc")
    if [ -n "$err" ]; then
        found=1
        echo -e "${RED}✗${NC} Docker could not start the container:"
        echo "$err" | fold -s -w 90 | sed 's/^/     /'
        if is_wsl; then
            echo "   Usually Docker Desktop started it before Ubuntu was ready (Windows start,"
            echo "   Docker Desktop restart). A plain start fixes that:  $(compose_cmd_text) start $svc"
            echo "   If Docker still refuses, its config file was replaced:"
        else
            echo "   Usually a stale single-file mount (its config file was replaced)."
        fi
        echo "   Recreate it:  $(compose_cmd_text) up -d --force-recreate $svc"
        echo "   (the Stack menu's start tries a plain start, then recreates; data volumes are kept)"
        if is_wsl && [ "$(bash "$EPHEM_ROOT/scripts/dev-autostart.sh" --state 2>/dev/null)" != installed ]; then
            echo "   To have this done by itself after every Windows start:"
            echo "     bash scripts/dev-autostart.sh --install"
        fi
        echo ""
    fi
    LOGS=$(compose logs --tail=300 --no-log-prefix "$svc" 2>&1) || LOGS=""
    if [ -z "$LOGS" ]; then
        echo -e "${YELLOW}!${NC} No log output for $svc (never started?)."
        return 0
    fi
    # Here-strings, not `echo | grep -q`: grep quitting early must not
    # SIGPIPE a producer under pipefail.
    if grep -q "ModuleNotFoundError" <<< "$LOGS"; then
        found=1
        MISSING=$(sed -n "s/.*ModuleNotFoundError: No module named '\([^']*\)'.*/\1/p" <<< "$LOGS" | sort -u | tr '\n' ' ')
        echo -e "${RED}✗${NC} Missing Python module(s): ${BOLD}${MISSING}${NC}"
        echo "   A custom addon imports a package that is not in the app image."
        echo "   Permanent fix: add it to the image (rebuild and push), then pull."
        echo "   Quick local patch:"
        echo "     $(compose_cmd_text) exec -u root $svc pip install --break-system-packages ${MISSING}"
        echo "     $(compose_cmd_text) restart $svc"
        echo ""
    fi
    if grep -q "Failed to load registry" <<< "$LOGS"; then
        found=1
        echo -e "${RED}✗${NC} Registry failed to load: every page returns 500."
        echo "   Usually a module raising on import (see above) or a bad XML/data file."
        echo ""
    fi
    if grep -qE "ParseError|XMLSyntaxError|ValidationError.*view" <<< "$LOGS"; then
        found=1
        echo -e "${RED}✗${NC} A view or data file did not load. Last mention:"
        grep -E "ParseError|XMLSyntaxError|ValidationError.*view" <<< "$LOGS" | tail -1 | cut -c1-200 | sed 's/^/     /'
        echo ""
    fi
    if grep -q "password authentication failed" <<< "$LOGS"; then
        found=1
        echo -e "${RED}✗${NC} Postgres rejects the app password: .env and the database disagree."
        if db_external; then
            echo "   DB_PASSWORD in .env is not the password of role $(db_role_external) on $(db_host)."
            echo "   Set the right one in .env, then:  bash scripts/external-db.sh check"
        else
            echo "   Re-run  bash setup.sh  (it syncs the 'odoo' password to .env)."
        fi
        echo ""
    fi
    if grep -qiE "could not translate host name|connection refused.*5432|database .* does not exist" <<< "$LOGS"; then
        found=1
        echo -e "${RED}✗${NC} Database connectivity or availability issue."
        if db_external; then
            echo "   The database is on another server ($(db_host):$(db_port)).  Check:  bash scripts/external-db.sh check"
        else
            echo "   Check:  $(compose_cmd_text) ps   and   $(compose_cmd_text) logs db"
        fi
        echo ""
    fi
    if db_external && grep -qiE "certificate verify failed|root certificate file|does not match host name|server does not support SSL|no pg_hba.conf entry|SSL error" <<< "$LOGS"; then
        found=1
        echo -e "${RED}✗${NC} The connection to the database server $(db_host):$(db_port) is refused ($(db_protection_text))."
        echo "   The check names the cause:  bash scripts/external-db.sh check"
        echo ""
    fi
    if grep -qE "addons-path: no such directory|addons_path.*(does not exist|no such)" <<< "$LOGS"; then
        found=1
        echo -e "${RED}✗${NC} A folder listed in addons_path is gone (a source was moved, renamed or deleted"
        echo "   by hand). Regenerate the config: bash setup.sh."
        echo ""
    fi
    if grep -q "Address already in use" <<< "$LOGS"; then
        found=1
        echo -e "${RED}✗${NC} A port inside the container is already taken: two Odoo processes in one container."
        echo "   Restart it:  $(compose_cmd_text) restart $svc"
        echo ""
    fi
    n=$(grep -c " ERROR " <<< "$LOGS") || n=0
    if [ "$found" -eq 0 ]; then
        if [ "${n:-0}" -gt 0 ]; then
            echo -e "${YELLOW}!${NC} No known signature, but $n ERROR line(s) in the last 300. Newest:"
            grep " ERROR " <<< "$LOGS" | tail -3 | cut -c1-200 | sed 's/^/     /'
        else
            echo -e "${GREEN}✓${NC} No known error signatures in the last 300 log lines."
        fi
    fi
    return 0
}

# ── GitHub SSH access ─────────────────────────
# Developer clones reach borse/ePHEM over SSH with the operator's own key
# (server clones use a deploy key behind an ssh alias and never come here:
# see remote_uses_own_key). A key with a passphrase
# and no agent makes ssh ask for it on EVERY git command; one menu action runs
# several, and a command under `timeout` cannot even show the prompt (it sits
# in a background process group), so it just fails. Before the first git
# command: test access without prompting and, when the only thing missing is
# the passphrase, load the key into an agent once. An agent the shell already
# has (SSH_AUTH_SOCK) is reused, so the key stays loaded after this script
# ends; otherwise one is started for this process and stopped with it.
GITHUB_SSH_STATE=""     # "" (not checked yet) | ok | declined | no-access

# True for a remote that ssh reaches as git@github.com with the default key,
# i.e. one that may need the agent above. Deploy-key aliases and HTTPS do not.
remote_uses_own_key() { case "${1:-}" in git@github.com:*|ssh://git@github.com/*) return 0 ;; esac; return 1; }

github_ssh_ok() {  # never prompts; GitHub answers "successfully authenticated" and exits 1
    local out
    out=$(ssh -o BatchMode=yes -o ConnectTimeout=10 -T git@github.com 2>&1) || true
    grep -q "successfully authenticated" <<< "$out"
}

ssh_key_file() {  # the private key ssh offers by default
    local k
    for k in "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_ecdsa" "$HOME/.ssh/id_rsa"; do
        [ -f "$k" ] && { echo "$k"; return 0; }
    done
    return 1
}

ssh_key_encrypted() { ! ssh-keygen -y -P "" -f "$1" >/dev/null 2>&1; }

# Returns 0 when git can reach GitHub without prompting from now on. Asked
# once per run: a declined offer is remembered, so a later action does not
# ask again (git then prompts on its own, as it always did).
ensure_github_ssh() {
    case "$GITHUB_SSH_STATE" in ok) return 0 ;; declined|no-access) return 1 ;; esac
    if github_ssh_ok; then GITHUB_SSH_STATE=ok; return 0; fi
    local key rc=0 A
    key=$(ssh_key_file) || key=""
    if [ -n "$key" ] && ssh_key_encrypted "$key"; then
        echo -e "  ${YELLOW}!${NC} Your SSH key has a passphrase and no agent holds it, so ssh would"
        echo "     ask for it on every git command (and silently fail the quick checks)."
        echo "     Key: $key"
        # EOF (no terminal) counts as no: ssh-add could not ask for the passphrase anyway.
        read -r -p "  Load it into an agent once for this session? [Y/n]: " A || A=n
        if [[ "${A:-Y}" =~ ^[Nn]$ ]]; then
            GITHUB_SSH_STATE=declined
            echo "     Left as is: expect a passphrase prompt per git command."
            return 1
        fi
        # ssh-add -l: 0 = agent with keys, 1 = agent without keys, 2 = no agent
        ssh-add -l >/dev/null 2>&1 || rc=$?
        if [ "$rc" -eq 2 ]; then
            eval "$(ssh-agent -s)" >/dev/null 2>&1
            # Stopped with this process. To keep a key loaded across terminals
            # see README → Developer Mode → Troubleshooting.
            trap 'ssh-agent -k >/dev/null 2>&1' EXIT
            echo "     (started an ssh-agent for this run; it stops when the script exits)"
        fi
        if ! ssh-add "$key"; then
            GITHUB_SSH_STATE=declined
            return 1
        fi
        if github_ssh_ok; then GITHUB_SSH_STATE=ok; return 0; fi
        echo -e "  ${RED}✗${NC} The key is loaded but GitHub refuses it. Is its public key on your"
        echo "     GitHub account, and are you a collaborator on borse/ePHEM?  ssh -T git@github.com"
        GITHUB_SSH_STATE=no-access
        return 1
    fi
    # Why it failed decides what to tell them: root under sudo looked in the
    # wrong home, an existing key means GitHub refused that key, and only a
    # missing key is the "set up a key" case the README covers.
    if [ "$(id -u)" -eq 0 ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
        echo -e "  ${RED}✗${NC} No SSH access to GitHub — this is running as ${BOLD}root${NC} (sudo), so ssh"
        echo "     read $HOME/.ssh, not $(eval echo "~$SUDO_USER")/.ssh. Re-run without sudo."
    elif [ -n "$key" ]; then
        echo -e "  ${RED}✗${NC} GitHub refused your SSH key ($key)."
        echo "     Its .pub half must be on your GitHub account and that account a"
        echo "     collaborator on borse/ePHEM.  Check with:  ssh -T git@github.com"
    else
        echo -e "  ${RED}✗${NC} No SSH key in $HOME/.ssh — ssh has nothing to offer GitHub."
        echo "     README → Developer Mode → SSH key setup."
    fi
    GITHUB_SSH_STATE=no-access
    return 1
}

# ── Interactive helpers ───────────────────────
# Run a foreground command the operator ends with Ctrl-C (a log tail) and
# come back to the menu instead of dying with it.
run_interruptible() {
    local rc=0
    trap ':' INT
    "$@" || rc=$?
    trap - INT
    return "$rc"
}
