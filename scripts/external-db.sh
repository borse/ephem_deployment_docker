#!/bin/bash
# ──────────────────────────────────────────────
# ePHEM: the database on another server (SERVER_DATABASE=external in .env,
# chosen in bash setup.sh → Server deploy → "Where is the database?")
#
#   bash scripts/external-db.sh check
#       Is the connection safe and is that server fit to run ePHEM on?
#       Changes nothing. Says, one line per point: encryption and the
#       certificate (and when it expires), the role's rights, the PostgreSQL
#       version, live updates (chat) through a real LISTEN and NOTIFY, the
#       distance between the two servers. A cross is a refusal. With the
#       certificate not checked, or no encryption (DB_SSLMODE in .env, chosen
#       in setup), it says each time what that leaves open.
#
#   bash scripts/external-db.sh check --full
#       The same, and then the real thing once: creates a small database the
#       way ePHEM creates them, adds the extensions it needs, drops it again.
#       setup.sh runs this before it starts Odoo, and stops when it refuses.
#       (--switching is setup's own: on the run that moves a server to this
#       database, odoo.conf gets its db_sslmode line after the check passed.)
#
#   bash scripts/external-db.sh request
#       The page to hand to whoever runs the database server: what ePHEM
#       needs there, with this server's address filled in.
#
# The check runs inside a throwaway container of the Odoo service: it sees
# the network, the address, the password and the certificate authority
# exactly as Odoo will. Exit 0 = fit, 1 = refused or could not run.
# ──────────────────────────────────────────────
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$SCRIPT_DIR"
# shellcheck source=stack-lib.sh
source "$SCRIPT_DIR/scripts/stack-lib.sh"
ephem_mode
compose_files_init

valid_ipv4() {
    local o='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
    printf '%s' "$1" | grep -Eq "^($o\.){3}$o\$"
}

need_external() {
    if ! db_external; then
        echo -e "${YELLOW}!${NC} The database of this server is in its own container (SERVER_DATABASE is not"
        echo "   external in .env). To move it to another server: bash setup.sh, Server deploy."
        exit 1
    fi
}

# This server's address as the database server sees it: the source address of
# the route to it. Empty when it cannot be told (no ip command, name unknown).
address_towards_db() {
    local to; to=$(env_get DB_HOST_IP)
    if [ -z "$to" ]; then
        if valid_ipv4 "$(db_host)"; then
            to=$(db_host)
        else
            to=$(getent ahostsv4 "$(db_host)" 2>/dev/null | awk 'NR == 1 { print $1 }') || to=""
        fi
    fi
    [ -n "$to" ] || return 0
    ip -4 route get "$to" 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -1 || true
}

cmd_request() {
    local host port role me kind=hostssl
    host=$(db_host); port=$(db_port); role=$(db_role_external)
    me=$(address_towards_db)
    if db_external && [ "$(db_sslmode)" = disable ]; then kind="host   "; fi
    cat << PAGE
Request to the administrator of the database server
===================================================

ePHEM (Odoo 18) will keep its databases on your PostgreSQL server.
The ePHEM server connects from: ${me:-(its private address)}
It connects to:                 ${host:-(the name in your certificate)}, port $port

1. PostgreSQL 13 or later, listening on a private address. Both servers
   in the same site: every page makes hundreds of queries.

2. TLS on (ssl = on), TLS 1.2 or later. The server certificate must name
   what ePHEM connects to: ${host:-that name}. ePHEM checks the
   certificate at every connection and refuses any other server. For
   that it needs one public file from you, as a file (not as text copied
   from a screen):

     a. Your organisation has a certificate authority, or this is a
        managed database of a cloud provider: the root certificate of
        that authority. This is the preferred way: when you renew the
        server certificate, nothing changes on the ePHEM server.
     b. No authority: a self signed certificate is fine and protects the
        connection just as well. Then send that certificate itself, and
        send the new one whenever you replace it.

   PEM text (-----BEGIN CERTIFICATE-----); intermediate certificates go
   in the same file. ePHEM logs in with the role and password of point 3:
   it cannot present a certificate of its own (client certificates).
   (ePHEM can be set to connect without that file, and on a closed network
   without TLS. Both are weaker: nothing then tells your server from a
   machine that poses as it. The certificate is the recommended way.)

3. One role for ePHEM and nothing else. It creates and owns ePHEM's
   databases (one per tenant); it must not be an administrator:

     CREATE ROLE "$role" LOGIN CREATEDB NOSUPERUSER NOCREATEROLE
       NOREPLICATION NOBYPASSRLS PASSWORD '(agreed over a safe channel)';

   The password: 12 characters or more, from letters, digits and
   _ . ~ + = @ % ^ , : / -   Other signs (such as ! # \$ & * ' " and
   spaces) do not survive the files ePHEM keeps it in, and its setup
   refuses them. A long random one is best; setup can also make one, for
   you to set here (ALTER ROLE ... PASSWORD).

4. pg_hba.conf: this line for the role, and no wider one:

     $kind  all  $role  ${me:-EPHEM_SERVER_ADDRESS}/32  scram-sha-256

   "all" databases on purpose: ePHEM creates its databases itself, and it
   uses the database named postgres for its live updates (chat and
   notifications listen there). A line limited to one database breaks
   the chat. The role still reaches only what it owns.

5. Firewall: port $port open to ${me:-the ePHEM server} only.

6. No connection pooler in transaction mode between ePHEM and PostgreSQL
   (PgBouncer with pool_mode = transaction): it breaks the live updates.
   The PostgreSQL port itself, or a session mode pool.

7. The extensions pg_trgm and unaccent available to the role (package
   postgresql-contrib; on a managed service, in the list of allowed
   extensions).

8. Idle connections left open. ePHEM holds one all day and sends a
   keepalive packet every minute; an idle session timeout on the server
   or the firewall would cut the live updates.

9. At least 100 connections for this role (max_connections).

Backups: ePHEM dumps its own databases every night from its server,
over the same connection, together with its files. Backups of
the whole PostgreSQL server stay yours.

When this is in place, the ePHEM server checks all of it by itself:
bash scripts/external-db.sh check
PAGE
}

cmd_check() {
    local problems=0 host ip img rc err mode ca_env=()
    need_external
    host=$(db_host); ip=$(env_get DB_HOST_IP); mode=$(db_sslmode)
    echo -e "${CYAN}${BOLD}Database on another server${NC}"
    echo ""
    # What must be right on this side before a container is worth starting.
    if ! valid_db_host "$host"; then
        echo -e "  ${RED}✗${NC} DB_HOST in .env is '${host}': the name (or address) of the database server is needed."
        problems=1
    fi
    if [ -n "$ip" ] && ! valid_ipv4 "$ip"; then
        echo -e "  ${RED}✗${NC} DB_HOST_IP in .env is '${ip}': one IPv4 address, or empty."
        problems=1
    fi
    # setup.sh, with an authority file typed in this run: the check reads that
    # one (db-client/ca.crt.new), and setup puts it in place only once the
    # check has passed. A running Odoo keeps the file it works with until then.
    if [ "$mode" = verify-full ] && [ -n "${EPHEM_DB_CA_CANDIDATE:-}" ] && [ -s "$DB_CA_FILE.new" ]; then
        ca_env=(-e "PGSSLROOTCERT=/etc/ephem-db-client/ca.crt.new")
    elif [ "$mode" = verify-full ] && [ ! -s "$DB_CA_FILE" ]; then
        echo -e "  ${RED}✗${NC} $DB_CA_FILE is missing: the certificate authority file of the database server."
        problems=1
    fi
    if ! grep -q "^      PGSSLMODE: $mode\$" docker-compose.override.yml 2>/dev/null; then
        echo -e "  ${RED}✗${NC} docker-compose.override.yml does not carry the database settings of .env (DB_SSLMODE=$mode)."
        problems=1
    fi
    if [ "$problems" = 1 ]; then
        echo ""
        echo "  Run bash setup.sh (Server deploy): it asks for what is missing and writes the files."
        return 1
    fi
    img=$(stack_image)
    if ! docker image inspect "$img" >/dev/null 2>&1; then
        echo -e "  ${RED}✗${NC} The app image ($img) is not on this server yet: the check runs in it. Run bash setup.sh."
        return 1
    fi
    err=$(mktemp)
    rc=0
    compose run --rm -T --no-deps ${ca_env[@]+"${ca_env[@]}"} --entrypoint python3 "${ODOO_SVC:-odoo}" \
        -I - "$@" --sslmode "$mode" < scripts/external-db-check.py 2> "$err" || rc=$?
    # The check has just said how long the certificate has left: the file
    # the menu and the backup read is brought up to date with it (it asks
    # through the running Odoo container, so not while setup is still on
    # its way to starting one).
    db_cert_refresh
    case "$rc" in
        0)  rm -f "$err"; return 0 ;;
        10) rm -f "$err"; return 1 ;;
    esac
    echo -e "  ${RED}✗${NC} The check could not run (exit $rc):"
    sed 's/^/     /' "$err" | tail -15
    rm -f "$err"
    if ! docker compose version --short 2>/dev/null | awk -F. '{ exit !($1 > 2 || ($1 == 2 && $2 >= 24)) }'; then
        echo "     Docker Compose $(docker compose version --short 2>/dev/null) is too old for this setup: version 2.24 or later is needed."
    fi
    return 1
}

case "${1:-}" in
    check)   shift; cmd_check "$@" ;;
    request) cmd_request ;;
    *)       sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
