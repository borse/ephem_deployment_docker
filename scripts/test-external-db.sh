#!/bin/bash
# ──────────────────────────────────────────────
# ePHEM: database on another server, checks (developer machine, not the server)
#
# Five parts, all in throwaway containers on a network of their own
# (10.78.0.0/24); nothing of a running stack is touched.
#
#  1. The override file. server_override_write for the six combinations of
#     the way in (nginx, direct, proxy) and the place of the database (local,
#     external), each rendered by docker compose itself: which services are
#     left, what the Odoo container is given, that it no longer waits for a
#     db service.
#
#  2. The check (scripts/external-db-check.py) against a real PostgreSQL with
#     TLS, standing in for the other server: accepted when everything is
#     right (a certificate from an authority, from an authority with an
#     intermediate one, a self signed one; the authority file alone or in a
#     bundle), and refused for each thing it must refuse: a certificate from
#     another authority, a certificate for another name, a server without
#     TLS, a wrong password, an administrator role, a role that cannot create
#     databases, a pg_hba.conf that lets the role into one database only, and
#     a PgBouncer in transaction mode (the two that break the chat).
#
#  3. The small pieces: the list of databases leaves out the ones of other
#     roles, a restore log is counted without its two kinds of harmless line
#     (a newer pg_dump's transaction_timeout, a dump made under another role).
#
#  4. The move (db_move_to_other, stack-lib.sh): the databases of a server's
#     own container copied to the other server the way setup does it, between
#     two real PostgreSQL servers. A real Odoo database made by the app image
#     and a small one arrive whole (modules, extensions, a sequence, an index,
#     a view) and belong to ePHEM's role there; a name already taken there
#     stops the move before anything is copied; a copy the other server
#     refuses takes the copies of that run away again.
#  5. What the other server sees and when its certificate ends: looking
#     whether the server answers (db_state) leaves no line in its log;
#     scripts/db-cert-expiry.py reads the end of its certificate over a
#     checked connection and says nothing for a server it cannot vouch for;
#     the days left, the status text and the warning are worked out from the
#     file that end is kept in, with no network.
#
# Needs: docker, openssl, python3; images borrs/ephem (the app image),
# postgres:16-alpine and edoburu/pgbouncer (pulled if missing).
# Usage: bash scripts/test-external-db.sh          (about two minutes)
#        EPHEM_TEST_IMAGE=borrs/ephem:1.0.6 bash scripts/test-external-db.sh
# ──────────────────────────────────────────────
set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
IMAGE="${EPHEM_TEST_IMAGE:-borrs/ephem:latest}"
NET=ephem-extdb-test
PG=ephem-extdb-test-pg
PLAIN=ephem-extdb-test-plain
BOUNCER=ephem-extdb-test-bouncer
SELF=ephem-extdb-test-self
CHAIN=ephem-extdb-test-chain
PG_IP=10.78.0.10; PLAIN_IP=10.78.0.11; BOUNCER_IP=10.78.0.12; SELF_IP=10.78.0.13; CHAIN_IP=10.78.0.14
NAME=db.ephem.test
PW=test_only_0123456789abcdef

T="$(mktemp -d)"
cleanup() {
    docker rm -f -v "$PG" "$PLAIN" "$BOUNCER" "$SELF" "$CHAIN" >/dev/null 2>&1
    docker network rm "$NET" >/dev/null 2>&1
    rm -rf "$T"
}
trap cleanup EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  \033[0;32m✓\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[0;31m✗\033[0m %s\n' "$1"; }
has() { grep -qF -- "$2" <<< "$1"; }

# shellcheck source=stack-lib.sh
source "$REPO/scripts/stack-lib.sh"
set +e

# ── 1. The override file ──────────────────────
echo "Override file, rendered by docker compose"
P="$T/proj"; mkdir -p "$P"
cp "$REPO/docker-compose.yml" "$P/"
cat > "$P/.env" << ENV
POSTGRES_PASSWORD=$PW
ODOO_ADMIN_PASSWORD=$PW
EPHEM_MODE=server
DB_HOST=$NAME
DB_HOST_IP=$PG_IP
DB_PORT=5433
DB_ROLE=ephem_app
DB_PASSWORD=another_$PW
PROXY_BIND_HOST=10.1.2.3
DIRECT_PORT=8070
ENV
render() {  # render ACCESS DATABASE → one line of facts about what compose makes of it
    ( EPHEM_ROOT="$P"; cd "$P" || exit 1
      rm -f docker-compose.override.yml
      set_env_key SERVER_DATABASE "$2"
      server_override_write "$1" "$2" >/dev/null 2>&1
      files=(-f docker-compose.yml); [ -f docker-compose.override.yml ] && files+=(-f docker-compose.override.yml)
      docker compose "${files[@]}" config --format json 2>"$T/render.err" | python3 -I -c '
import json, sys
try:
    c = json.load(sys.stdin)
except ValueError:
    print("RENDER FAILED"); sys.exit(0)
o = c["services"]["odoo"]; e = o.get("environment", {})
ports = sorted("%s:%s>%s" % (p.get("host_ip", ""), p.get("published", ""), p.get("target", "")) for p in o.get("ports", []))
same = e.get("PASSWORD") == e.get("PGPASSWORD") and e.get("USER") == (e.get("PGUSER") or e.get("USER"))
print("services=%s deps=%s host=%s port=%s pghost=%s ssl=%s ca=%s role=%s other_password=%s keepalive=%s hosts=%s mount=%s ports=%s" % (
    "," + ",".join(sorted(c["services"])) + ",", ",".join(sorted(o.get("depends_on", {}))) or "none",
    e.get("HOST"), e.get("PORT"), e.get("PGHOST"), e.get("PGSSLMODE"), e.get("PGSSLROOTCERT"),
    e.get("USER"), same and str(e.get("PASSWORD", "")).startswith("another_"),
    o.get("sysctls", {}).get("net.ipv4.tcp_keepalive_time"), ",".join(o.get("extra_hosts", [])) or "none",
    any(v.get("target") == "/etc/ephem-db-client" and v.get("read_only") for v in o.get("volumes", [])),
    ",".join(ports) or "none"))' )
}
for access in nginx direct proxy; do
    out="$(render "$access" local)"
    if has "$out" "deps=db " && has "$out" "host=db " && has "$out" "ssl=None" && has "$out" ",db," \
       && has "$out" "role=odoo other_password=False"; then
        ok "$access + local: Odoo waits for its own db container, its own role and password, no TLS settings"
    else
        bad "$access + local: $out $(head -2 "$T/render.err" 2>/dev/null)"
    fi
    out="$(render "$access" external)"
    if has "$out" "deps=none " && has "$out" "host=$NAME port=5433 pghost=$NAME ssl=verify-full ca=/etc/ephem-db-client/ca.crt" \
       && has "$out" "keepalive=60" && has "$out" "mount=True" && has "$out" "hosts=$NAME" && ! has "$out" ",db," \
       && has "$out" "role=ephem_app other_password=True"; then
        ok "$access + external: no db service, Odoo on $NAME:5433 as DB_ROLE with DB_PASSWORD, verify-full, the authority file, keepalives"
    else
        bad "$access + external: $out $(head -2 "$T/render.err" 2>/dev/null)"
    fi
    case "$access" in
        nginx)  has "$out" ",nginx," && has "$out" "ports=none" && ok "nginx + external: nginx stays, Odoo publishes no port" || bad "nginx + external: $out" ;;
        direct) ! has "$out" ",nginx," && has "$out" "ports=0.0.0.0:8070>8069" && ok "direct + external: nginx off, Odoo on port 8070" || bad "direct + external: $out" ;;
        proxy)  ! has "$out" ",nginx," && has "$out" "10.1.2.3:8069>8069" && has "$out" "10.1.2.3:8072>8072" && ok "proxy + external: nginx off, both ports on the one address" || bad "proxy + external: $out" ;;
    esac
done
# The certificate is the recommended protection, not the only one (DB_SSLMODE).
for mode in require disable; do
    ( EPHEM_ROOT="$P"; set_env_key DB_SSLMODE "$mode" )
    out="$(render nginx external)"
    if has "$out" "ssl=$mode ca=None" && has "$out" "mount=False" && has "$out" "keepalive=60" && ! has "$out" ",db,"; then
        ok "DB_SSLMODE=$mode: PGSSLMODE $mode, no authority file, nothing mounted"
    else
        bad "DB_SSLMODE=$mode: $out $(head -2 "$T/render.err" 2>/dev/null)"
    fi
done
( EPHEM_ROOT="$P"; set_env_key DB_SSLMODE prefer )
out="$(render nginx external)"
has "$out" "ssl=verify-full ca=/etc/ephem-db-client/ca.crt" && has "$out" "mount=True" \
    && ok "a DB_SSLMODE that is none of the three (prefer) means the strictest, verify-full" \
    || bad "DB_SSLMODE=prefer: $out"
( EPHEM_ROOT="$P"; set_env_key DB_SSLMODE "" )
( EPHEM_ROOT="$P"; cd "$P" && server_override_write nginx local >/dev/null 2>&1; [ ! -e docker-compose.override.yml ] ) \
    && ok "nginx + local: no override file left" || bad "nginx + local leaves an override file"
( EPHEM_ROOT="$P"; cd "$P" && echo "services: {}" > docker-compose.override.yml \
  && server_override_write direct external >/dev/null 2>&1 && grep -q '^services: {}$' docker-compose.override.yml.bak ) \
    && ok "a hand written override is kept as .bak before it is replaced" || bad "a hand written override was lost"
( EPHEM_ROOT="$P"; set_env_key EPHEM_MODE dev; set_env_key SERVER_DATABASE external; [ "$(server_database)" = local ] ) \
    && ok "developer and demo modes are local whatever SERVER_DATABASE says" || bad "a developer stack would follow SERVER_DATABASE=external"

# ── 2. The check, against a real server ───────
echo; echo "The check, against a PostgreSQL with TLS (throwaway containers)"
for img in "$IMAGE" postgres:16-alpine edoburu/pgbouncer:latest; do
    docker image inspect "$img" >/dev/null 2>&1 || docker pull -q "$img" >/dev/null 2>&1 \
        || { bad "image $img is not here and could not be pulled"; echo; echo "$PASS passed, $FAIL failed"; exit 1; }
done
mkdir -p "$T/ca" "$T/other" "$T/pg" "$T/client" "$T/wrongca" "$T/bouncer" "$T/self" "$T/selfca"
cert() {  # cert DIR DAYS: a server certificate for $NAME signed by the authority in $T/ca
    openssl req -newkey rsa:2048 -nodes -keyout "$1/server.key" -out "$1/server.csr" -subj "/CN=$NAME" >/dev/null 2>&1
    printf 'subjectAltName=DNS:%s,IP:%s\n' "$NAME" "$PG_IP" > "$1/ext"
    openssl x509 -req -in "$1/server.csr" -CA "$T/ca/ca.crt" -CAkey "$T/ca/ca.key" -CAcreateserial \
        -days "$2" -extfile "$1/ext" -out "$1/server.crt" >/dev/null 2>&1
}
openssl req -x509 -newkey rsa:2048 -nodes -days 400 -subj "/CN=ePHEM test authority" \
    -keyout "$T/ca/ca.key" -out "$T/ca/ca.crt" >/dev/null 2>&1
openssl req -x509 -newkey rsa:2048 -nodes -days 400 -subj "/CN=Another authority" \
    -keyout "$T/other/ca.key" -out "$T/other/ca.crt" >/dev/null 2>&1
cert "$T/pg" 400
cert "$T/bouncer" 9
cp "$T/ca/ca.crt" "$T/client/ca.crt"; cp "$T/other/ca.crt" "$T/wrongca/ca.crt"
# The simplest server there is: one self signed certificate, made in one
# command, no authority. The certificate itself is then the authority file.
openssl req -x509 -newkey rsa:2048 -nodes -days 400 -subj "/CN=$NAME" -addext "subjectAltName=DNS:$NAME" \
    -keyout "$T/self/server.key" -out "$T/self/server.crt" >/dev/null 2>&1
cp "$T/self/server.crt" "$T/selfca/ca.crt"
printf 'local    all  all                    trust\nhostssl  all  all  10.78.0.0/24      scram-sha-256\n' > "$T/self/pg_hba.conf"
# An organisation's authority the way larger ones run it: a root that signs
# an intermediate authority, which signs the server certificate. The server
# sends its certificate with the intermediate (server.crt), or alone
# (leaf.crt, put in place further down). ePHEM is given the root, the root in
# a bundle with another authority (what a cloud provider hands out), the
# root with the intermediate, or, wrongly, the intermediate alone.
mkdir -p "$T/chain" "$T/chain-root" "$T/chain-bundle" "$T/chain-both" "$T/chain-int"
openssl req -x509 -newkey rsa:2048 -nodes -days 400 -subj "/CN=Organisation root authority" \
    -keyout "$T/chain/root.key" -out "$T/chain/root.crt" >/dev/null 2>&1
openssl req -newkey rsa:2048 -nodes -subj "/CN=Organisation intermediate authority" \
    -keyout "$T/chain/int.key" -out "$T/chain/int.csr" >/dev/null 2>&1
printf 'basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n' > "$T/chain/int.ext"
openssl x509 -req -in "$T/chain/int.csr" -CA "$T/chain/root.crt" -CAkey "$T/chain/root.key" -CAcreateserial \
    -days 400 -extfile "$T/chain/int.ext" -out "$T/chain/int.crt" >/dev/null 2>&1
openssl req -newkey rsa:2048 -nodes -subj "/CN=$NAME" -keyout "$T/chain/server.key" -out "$T/chain/server.csr" >/dev/null 2>&1
printf 'subjectAltName=DNS:%s\n' "$NAME" > "$T/chain/ext"
openssl x509 -req -in "$T/chain/server.csr" -CA "$T/chain/int.crt" -CAkey "$T/chain/int.key" -CAcreateserial \
    -days 400 -extfile "$T/chain/ext" -out "$T/chain/leaf.crt" >/dev/null 2>&1
cat "$T/chain/leaf.crt" "$T/chain/int.crt" > "$T/chain/server.crt"
cp "$T/self/pg_hba.conf" "$T/chain/pg_hba.conf"
cp "$T/chain/root.crt" "$T/chain-root/ca.crt"
cat "$T/other/ca.crt" "$T/chain/root.crt" > "$T/chain-bundle/ca.crt"
cat "$T/chain/root.crt" "$T/chain/int.crt" > "$T/chain-both/ca.crt"
cp "$T/chain/int.crt" "$T/chain-int/ca.crt"
printf '[options]\ndb_sslmode = verify-full\n' > "$T/odoo.conf"
printf '[options]\nlist_db = False\n' > "$T/odoo-plain.conf"
printf '[options]\ndb_sslmode = require\n' > "$T/odoo-require.conf"
printf '[options]\ndb_sslmode = disable\n' > "$T/odoo-disable.conf"
hba() {  # hba DATABASES: what the role may connect to
    cat > "$T/pg/pg_hba.conf" << HBA
local    all  all                    trust
hostssl  $1   all  10.78.0.0/24      scram-sha-256
HBA
    docker exec "$PG" psql -U postgres -qAtc "SELECT pg_reload_conf()" >/dev/null 2>&1
}
cat > "$T/bouncer/pgbouncer.ini" << INI
[databases]
* = host=$PG_IP port=5432
[pgbouncer]
listen_addr = 0.0.0.0
listen_port = 5432
auth_type = plain
auth_file = /etc/pgb/userlist.txt
pool_mode = POOLMODE
client_tls_sslmode = require
client_tls_key_file = /etc/pgb/server.key
client_tls_cert_file = /etc/pgb/server.crt
server_tls_sslmode = require
INI
printf '"ephem_app" "%s"\n' "$PW" > "$T/bouncer/userlist.txt"
chmod -R a+rX "$T"

docker network create --subnet 10.78.0.0/24 "$NET" >/dev/null 2>&1 || { bad "could not create the test network"; }
hba all
docker run -d --name "$PG" --network "$NET" --ip "$PG_IP" -e POSTGRES_PASSWORD="$PW" -v "$T/pg:/certs:ro" \
    postgres:16-alpine sh -c 'cp /certs/server.crt /certs/server.key /var/lib/postgresql/ \
        && chown postgres /var/lib/postgresql/server.* && chmod 600 /var/lib/postgresql/server.key \
        && exec docker-entrypoint.sh postgres -c ssl=on -c ssl_cert_file=/var/lib/postgresql/server.crt \
             -c ssl_key_file=/var/lib/postgresql/server.key -c hba_file=/certs/pg_hba.conf' >/dev/null
docker run -d --name "$PLAIN" --network "$NET" --ip "$PLAIN_IP" -e POSTGRES_PASSWORD="$PW" postgres:16-alpine >/dev/null
docker run -d --name "$SELF" --network "$NET" --ip "$SELF_IP" -e POSTGRES_PASSWORD="$PW" -v "$T/self:/certs:ro" \
    postgres:16-alpine sh -c 'cp /certs/server.crt /certs/server.key /var/lib/postgresql/ \
        && chown postgres /var/lib/postgresql/server.* && chmod 600 /var/lib/postgresql/server.key \
        && exec docker-entrypoint.sh postgres -c ssl=on -c ssl_cert_file=/var/lib/postgresql/server.crt \
             -c ssl_key_file=/var/lib/postgresql/server.key -c hba_file=/certs/pg_hba.conf' >/dev/null
docker run -d --name "$CHAIN" --network "$NET" --ip "$CHAIN_IP" -e POSTGRES_PASSWORD="$PW" -v "$T/chain:/certs:ro" \
    postgres:16-alpine sh -c 'cp /certs/server.crt /certs/server.key /var/lib/postgresql/ \
        && chown postgres /var/lib/postgresql/server.* && chmod 600 /var/lib/postgresql/server.key \
        && exec docker-entrypoint.sh postgres -c ssl=on -c ssl_cert_file=/var/lib/postgresql/server.crt \
             -c ssl_key_file=/var/lib/postgresql/server.key -c hba_file=/certs/pg_hba.conf' >/dev/null
for _ in $(seq 1 40); do
    docker exec "$PG" psql -U postgres -h 127.0.0.1 -qAtc "SELECT 1" >/dev/null 2>&1 \
        && docker exec "$PLAIN" psql -U postgres -h 127.0.0.1 -qAtc "SELECT 1" >/dev/null 2>&1 \
        && docker exec "$SELF" psql -U postgres -h 127.0.0.1 -qAtc "SELECT 1" >/dev/null 2>&1 \
        && docker exec "$CHAIN" psql -U postgres -h 127.0.0.1 -qAtc "SELECT 1" >/dev/null 2>&1 && break
    sleep 1
done
docker exec "$CHAIN" psql -U postgres -qc "CREATE ROLE ephem_app LOGIN CREATEDB PASSWORD '$PW'" >/dev/null 2>&1 \
    || bad "could not prepare the test server with an intermediate authority"
docker exec "$SELF" psql -U postgres -qc "CREATE ROLE ephem_app LOGIN CREATEDB PASSWORD '$PW'" >/dev/null 2>&1 \
    || bad "could not prepare the self signed test server"
docker exec "$PLAIN" psql -U postgres -qc "CREATE ROLE ephem_app LOGIN CREATEDB PASSWORD '$PW'" >/dev/null 2>&1 \
    || bad "could not prepare the test server without TLS"
docker exec -i "$PG" psql -U postgres -q -v ON_ERROR_STOP=1 >/dev/null << SQL || bad "could not prepare the test server"
CREATE ROLE ephem_app LOGIN CREATEDB PASSWORD '$PW';
CREATE ROLE ephem_admin LOGIN SUPERUSER PASSWORD '$PW';
CREATE ROLE ephem_plain LOGIN PASSWORD '$PW';
CREATE DATABASE other_system;
CREATE DATABASE ephem_main OWNER ephem_app;
SQL

# TARGET_IP, CA_DIR and CONF, set in front of a call, replace the address the
# name points at, the authority file and odoo.conf for that one call;
# CHECK_ARGS adds arguments for the check itself (--sslmode).
check() {  # check [docker run options...] → output in $OUT, exit code in $RC
    OUT="$(docker run --rm -i --network "$NET" --add-host "$NAME:${TARGET_IP:-$PG_IP}" \
        --sysctl net.ipv4.tcp_keepalive_time=60 \
        -e HOST="$NAME" -e PORT=5432 -e USER=ephem_app -e PGPASSWORD="$PW" \
        -e PGSSLMODE=verify-full -e PGSSLROOTCERT=/etc/ephem-db-client/ca.crt \
        -v "${CA_DIR:-$T/client}:/etc/ephem-db-client:ro" -v "${CONF:-$T/odoo.conf}:/etc/odoo/odoo.conf:ro" \
        "$@" --entrypoint python3 "$IMAGE" -I - --full ${CHECK_ARGS:-} < "$REPO/scripts/external-db-check.py" 2>&1)"
    RC=$?
}
leftovers() { docker exec "$PG" psql -U postgres -qAtc "SELECT count(*) FROM pg_database WHERE datname LIKE 'ephem_check_%'"; }
expect() {  # expect TITLE WANTED_EXIT TEXT...
    local title="$1" want="$2" t miss=""; shift 2
    for t in "$@"; do has "$OUT" "$t" || miss="$miss [$t]"; done
    if [ "$RC" = "$want" ] && [ -z "$miss" ]; then ok "$title"
    else bad "$title (exit $RC, wanted $want; missing:${miss:- nothing})"; printf '%s\n' "$OUT" | sed 's/^/       /'; fi
}

check
expect "all in order: accepted, live updates heard, a database created and dropped" 0 \
    "certificate signed by db-client/ca.crt" "role ephem_app: LOGIN and CREATEDB, no administrator right" \
    "live updates work" "keepalive every 60 seconds" "a database can be created" "fit for ePHEM" \
    "1 database(s) of ePHEM there, and 1 that belong to other roles"
[ "$(leftovers)" = 0 ] && ok "the test database is gone afterwards" || bad "$(leftovers) test database(s) left behind"

TARGET_IP="$SELF_IP" CA_DIR="$T/selfca" check
expect "a self signed certificate, given as its own authority file: accepted" 0 \
    "certificate signed by db-client/ca.crt" "live updates work" "a database can be created" "fit for ePHEM"
TARGET_IP="$SELF_IP" check
expect "a self signed certificate that is not the file ePHEM was given: refused" 10 "is not signed by db-client/ca.crt"
check -e HOST="$PG_IP"
expect "connecting by address, to a certificate issued to that address: accepted" 0 \
    "certificate issued to $PG_IP" "fit for ePHEM"

TARGET_IP="$CHAIN_IP" CA_DIR="$T/chain-root" check
expect "an authority with an intermediate one, ePHEM given the root: accepted" 0 \
    "certificate signed by db-client/ca.crt" "live updates work" "a database can be created" "fit for ePHEM"
TARGET_IP="$CHAIN_IP" CA_DIR="$T/chain-bundle" check
expect "the root in a bundle with another authority (a provider's file): accepted" 0 \
    "certificate signed by db-client/ca.crt" "a database can be created" "fit for ePHEM"
TARGET_IP="$CHAIN_IP" CA_DIR="$T/chain-int" check
expect "ePHEM given the intermediate without the root: refused" 10 "is not signed by db-client/ca.crt"
# The same server, now sending its own certificate without the intermediate.
docker exec "$CHAIN" sh -c 'cat /certs/leaf.crt > /var/lib/postgresql/server.crt' \
    && docker exec "$CHAIN" psql -U postgres -qAtc "SELECT pg_reload_conf()" >/dev/null 2>&1 \
    || bad "could not make the test server send its certificate alone"
sleep 1
TARGET_IP="$CHAIN_IP" CA_DIR="$T/chain-both" check
expect "a server that does not send the intermediate, root and intermediate in the file: accepted" 0 \
    "certificate signed by db-client/ca.crt" "a database can be created" "fit for ePHEM"
TARGET_IP="$CHAIN_IP" CA_DIR="$T/chain-root" check
expect "a server that does not send the intermediate, the root alone in the file: refused" 10 "is not signed by db-client/ca.crt"

CA_DIR="$T/wrongca" check
expect "a certificate signed by another authority: refused" 10 "is not signed by db-client/ca.crt"
check -e HOST=other.ephem.test --add-host "other.ephem.test:$PG_IP"
expect "a certificate issued to another name: refused" 10 "the certificate is not issued to other.ephem.test" "$NAME"
TARGET_IP="$PLAIN_IP" check
expect "a server without TLS: refused" 10 "does not offer TLS"
check -e PGPASSWORD=not_the_password_at_all
expect "a wrong password: refused, and said so" 10 "rejects the password of role ephem_app"
check -e USER=ephem_admin
expect "an administrator role: refused" 10 "can do too much on that server: SUPERUSER"
check -e USER=ephem_plain
expect "a role that cannot create databases: refused" 10 "cannot create databases"
CONF="$T/odoo-plain.conf" check
expect "odoo.conf without db_sslmode = verify-full: refused" 10 "no db_sslmode line"
check -e PGSSLMODE=require
expect "a container that would not check the certificate: refused" 10 "would not check the database server's certificate"
check --sysctl net.ipv4.tcp_keepalive_time=7200
expect "no keepalives: accepted with a warning about the chat connection" 0 "first keepalive after 7200 seconds"

# The certificate left out on purpose (DB_SSLMODE=require), and no encryption
# at all (disable): accepted, each with its warning, and never by accident.
REQ=(-e PGSSLMODE=require -e PGSSLROOTCERT=); OFF=(-e PGSSLMODE=disable -e PGSSLROOTCERT=)
CONF="$T/odoo-require.conf" CHECK_ARGS="--sslmode require" check "${REQ[@]}"
expect "certificate not checked (require): accepted, and told what that leaves open" 0 \
    "certificate is NOT checked" "over the encrypted connection (certificate not checked)" \
    "live updates work" "a database can be created" "fit for ePHEM" "to look at above"
CONF="$T/odoo-require.conf" CHECK_ARGS="--sslmode require" TARGET_IP="$SELF_IP" check "${REQ[@]}"
expect "require takes any certificate, also one nobody handed over: accepted" 0 "certificate is NOT checked" "fit for ePHEM"
CONF="$T/odoo-require.conf" CHECK_ARGS="--sslmode require" TARGET_IP="$PLAIN_IP" check "${REQ[@]}"
expect "require against a server without TLS: refused, no silent fall back to clear text" 10 \
    "does not offer TLS" "Not encrypted"
CHECK_ARGS="--sslmode require" check "${REQ[@]}"
expect "require in .env, odoo.conf still on another protection: refused" 10 \
    "odoo.conf has db_sslmode = verify-full, .env says DB_SSLMODE=require"
CONF="$T/odoo-require.conf" CHECK_ARGS="--sslmode require" check
expect "require in .env, the container still on another protection: refused" 10 \
    "connects with PGSSLMODE 'verify-full', .env says DB_SSLMODE=require"
CONF="$T/odoo-disable.conf" CHECK_ARGS="--sslmode disable" TARGET_IP="$PLAIN_IP" check "${OFF[@]}"
expect "not encrypted (disable) on a private network: accepted, with the warning" 0 \
    "NOT encrypted" "logged in as ephem_app (not encrypted)" "live updates work" "a database can be created" \
    "fit for ePHEM" "to look at above"
CONF="$T/odoo-disable.conf" CHECK_ARGS="--sslmode disable" check "${OFF[@]}"
expect "disable against a server that lets ePHEM in over TLS only: refused, and pointed to an encrypted connection" 10 \
    "That server offers encryption" "does not let this server in" "choose an encrypted connection"
CONF="$T/odoo-disable.conf" CHECK_ARGS="--sslmode disable" TARGET_IP=8.8.8.8 check "${OFF[@]}"
expect "disable towards a public address: refused before anything is sent" 10 \
    "is a public address, and the connection is set to not encrypted"

# The two that break the chat.
hba ephem_main
check
expect "pg_hba.conf lets the role into one database only (no postgres): refused" 10 \
    "does not let this server in" 'database "postgres"' "hostssl  all  ephem_app"
hba all

bouncer() {  # bouncer POOL_MODE
    docker rm -f -v "$BOUNCER" >/dev/null 2>&1
    sed "s/POOLMODE/$1/" "$T/bouncer/pgbouncer.ini" > "$T/bouncer/run.ini"; chmod a+r "$T/bouncer/run.ini"
    docker run -d --name "$BOUNCER" --network "$NET" --ip "$BOUNCER_IP" -v "$T/bouncer:/etc/pgb:ro" \
        --entrypoint pgbouncer edoburu/pgbouncer:latest /etc/pgb/run.ini >/dev/null
    sleep 2
}
bouncer transaction
TARGET_IP="$BOUNCER_IP" check
expect "PgBouncer in transaction mode in between: refused, live updates would not work" 10 \
    "live updates would not work" "pool_mode = transaction"
bouncer session
TARGET_IP="$BOUNCER_IP" check
expect "PgBouncer in session mode: accepted; its certificate of 9 days is flagged" 0 \
    "live updates work" "certificate expires in" "a database can be created" "fit for ePHEM"
[ "$(leftovers)" = 0 ] && ok "no test database left behind the pooler either" || bad "$(leftovers) test database(s) left behind the pooler"

# ── 3. The small pieces ───────────────────────
echo; echo "Lists and logs"
mine="$(docker run --rm --network "$NET" --add-host "$NAME:$PG_IP" -e PGHOST="$NAME" -e PGPASSWORD="$PW" \
    -e PGSSLMODE=verify-full -e PGSSLROOTCERT=/ca/ca.crt -e LC_ALL=C.UTF-8 -v "$T/client:/ca:ro" \
    --entrypoint psql "$IMAGE" -U ephem_app -d postgres -t -A -c \
    "SELECT datname FROM pg_database WHERE $(EPHEM_ROOT="$P"; set_env_key EPHEM_MODE server; db_list_where) ORDER BY 1" 2>&1 </dev/null | tr -d '\r')"
[ "$mine" = ephem_main ] && ok "the list of databases holds ePHEM's own and not the one of another role" \
                         || bad "the list of databases printed: $(tr '\n' '|' <<< "$mine")"
all="$( ( EPHEM_ROOT="$P"; set_env_key SERVER_DATABASE local; db_list_where ) )"
has "$all" "datdba" && bad "with its own container the list is filtered by owner" || ok "with its own container every database is listed, as before"
printf 'SET\nERROR:  unrecognized configuration parameter "transaction_timeout"\nERROR:  relation "x" does not exist\n' > "$T/restore.log"
[ "$(restore_error_count "$T/restore.log")" = 1 ] && ok "a restore log is counted without the transaction_timeout line of a newer pg_dump" \
    || bad "restore_error_count gave $(restore_error_count "$T/restore.log")"
printf 'SET\nERROR:  unrecognized configuration parameter "transaction_timeout"\n' > "$T/restore.log"
[ "$(restore_error_count "$T/restore.log")" = 0 ] && ok "that line alone is no error" || bad "the transaction_timeout line alone counts as an error"
printf 'ERROR:  role "odoo" does not exist\nERROR:  role "odoo" does not exist\nERROR:  role "old" does not exist\n' > "$T/restore.log"
[ "$(restore_error_count "$T/restore.log")" = 0 ] && [ "$(restore_foreign_roles "$T/restore.log")" = "odoo, old" ] \
    && ok "a dump made under another role name: no error counted, the old names reported" \
    || bad "another role name: $(restore_error_count "$T/restore.log") error(s), roles '$(restore_foreign_roles "$T/restore.log")'"

# ── 4. The move ───────────────────────────────
# db_move_to_other (stack-lib.sh), the way setup calls it, between two real
# servers: $PLAIN stands in for this server's own container, $PG for the
# other server (TLS, certificate checked, a role that is no administrator).
# Only the two ends are replaced here: how each server is reached.
echo; echo "Moving the databases of this server's container to the other server"
db_local() { docker exec -i "$PLAIN" "$@"; }
db_other() {
    docker run --rm -i --network "$NET" --add-host "$NAME:$PG_IP" \
        -e PGHOST="$NAME" -e PGPORT=5432 -e PGUSER=ephem_app -e PGPASSWORD="$PW" \
        -e PGSSLMODE=verify-full -e PGSSLROOTCERT=/etc/ephem-db-client/ca.crt -e LC_ALL=C.UTF-8 \
        -v "$T/client:/etc/ephem-db-client:ro" --entrypoint "$1" "$IMAGE" "${@:2}"
}
here()  { docker exec "$PLAIN" psql -U "${2:-ephem_app}" -d "${3:-postgres}" -qAtc "$1" 2>&1; }
there() { docker exec "$PG" psql -U postgres -d "${2:-postgres}" -qAtc "$1" 2>&1; }
on_other() { there "SELECT string_agg(datname, ' ' ORDER BY datname) FROM pg_database WHERE datname LIKE 'move_%'"; }

# A real Odoo database, made by the app image the way the menu makes one.
docker run --rm --network "$NET" -e HOST="$PLAIN_IP" -e PORT=5432 -e USER=ephem_app -e PASSWORD="$PW" \
    "$IMAGE" odoo -d move_odoo -i base --without-demo=all --stop-after-init >"$T/odoo-create.log" 2>&1
[ "$(here "SELECT count(*) FROM ir_module_module WHERE state = 'installed'" ephem_app move_odoo)" -gt 0 ] 2>/dev/null \
    || { bad "could not make an Odoo database to move"; tail -5 "$T/odoo-create.log" | sed 's/^/       /'; }
# A small one with what a dump must carry: extensions, a sequence, an index
# on an extension's operator class, a view.
small() {  # small NAME
    here "CREATE DATABASE $1 OWNER ephem_app" postgres >/dev/null
    here "CREATE EXTENSION pg_trgm; CREATE EXTENSION unaccent" postgres "$1" >/dev/null
    here "CREATE TABLE place (id serial PRIMARY KEY, name text);
          INSERT INTO place (name) SELECT 'Place ' || n FROM generate_series(1, 500) n;
          CREATE INDEX place_name_trgm ON place USING gin (name gin_trgm_ops);
          CREATE VIEW place_plain AS SELECT id, unaccent(name) AS name FROM place" ephem_app "$1" >/dev/null
}
small move_small; small move_first; small move_refused
# One the other server will refuse: an extension only an administrator may add.
here "CREATE EXTENSION pg_stat_statements" postgres move_refused >/dev/null

OUT="$(db_move_to_other ephem_app ephem_app move_odoo move_small 2>&1)"; RC=$?
expect "an Odoo database and a small one: moved" 0 "move_odoo: copied, and the same on both sides" "move_small: copied, and the same on both sides (1 tables, 500 rows)"
[ "$(on_other)" = "move_odoo move_small" ] && [ "$(there "SELECT string_agg(DISTINCT r.rolname, ',') FROM pg_database d JOIN pg_roles r ON r.oid = d.datdba WHERE d.datname LIKE 'move_%'")" = ephem_app ] \
    && ok "both are on the other server, and belong to ePHEM's role there" || bad "on the other server: '$(on_other)'"
[ "$(there "SELECT count(*) FROM ir_module_module WHERE state = 'installed'" move_odoo)" = "$(here "SELECT count(*) FROM ir_module_module WHERE state = 'installed'" ephem_app move_odoo)" ] \
    && [ "$(there "SELECT string_agg(extname, ',' ORDER BY extname) FROM pg_extension WHERE extname <> 'plpgsql'" move_small)" = "pg_trgm,unaccent" ] \
    && [ "$(there "SELECT last_value FROM place_id_seq" move_small)" = 500 ] \
    && [ "$(there "SELECT count(*) FROM place_plain WHERE name % 'Place 42'" move_small)" -gt 0 ] 2>/dev/null \
    && ok "the copies hold the modules, the extensions, the sequence, the index and the view" \
    || bad "the copies are not complete"
[ "$(here "SELECT count(*) FROM pg_database WHERE datname IN ('move_odoo', 'move_small')")" = 2 ] \
    && ok "the originals are still here, untouched" || bad "an original is gone"

OUT="$(db_move_to_other ephem_app ephem_app move_first move_small 2>&1)"; RC=$?
expect "a name the other server already has: stopped before anything is copied" 1 \
    "already has a database named 'move_small'" "Nothing was copied"
[ "$(on_other)" = "move_odoo move_small" ] \
    && ok "the database that was there is still there, and the other one was not copied" || bad "after a taken name: '$(on_other)'"

OUT="$(db_move_to_other ephem_app ephem_app move_first move_refused 2>&1)"; RC=$?
expect "the second copy refused by the other server: the move stops and says why" 1 \
    "move_first: copied" "move_refused: the copy did not go through" "pg_stat_statements" \
    "move_refused: the copy on the other server was taken away again" "move_first: the copy on the other server was taken away again"
[ "$(on_other)" = "move_odoo move_small" ] \
    && ok "nothing of the failed move is left on the other server, the earlier databases are" || bad "after a failed move: '$(on_other)'"

OUT="$(db_move_to_other ephem_app ephem_app 'move it' 2>&1)"; RC=$?
expect "a name with a space in it: refused, nothing tried" 1 "cannot be moved by setup"
[ "$(there "SELECT count(*) FROM pg_database WHERE datname IN ('other_system', 'ephem_main')")" = 2 ] \
    && ok "the databases the other server held before are all still there" || bad "a database of the other server is gone"

# ── 5. What the other server sees, and its certificate's end ──
echo; echo "Looking at the other server: no line in its log, and when its certificate ends"
# db_exec the way it reaches another server: a container of the app image
# with the environment the Odoo container has.
db_exec() {
    docker run --rm -i --network "$NET" --add-host "$NAME:$PG_IP" \
        -e PGHOST="$NAME" -e PGPORT=5432 -e PGUSER=ephem_app -e PGPASSWORD="$PW" \
        -e PGSSLMODE=verify-full -e PGSSLROOTCERT=/etc/ephem-db-client/ca.crt -e LC_ALL=C.UTF-8 \
        -v "$T/client:/etc/ephem-db-client:ro" --entrypoint "$1" "$IMAGE" "${@:2}"
}
complaints() { docker logs "$PG" 2>&1 | grep -c 'FATAL:  database "ephem_app" does not exist' || true; }
before=$(complaints)
state=$( ( db_external() { return 0; }; db_state ) )
[ "$state" = running ] && [ "$(complaints)" = "$before" ] \
    && ok "looking whether it answers (db_state): running, and no line in the other server's log" \
    || bad "db_state said '$state', and the other server logged $(( $(complaints) - before )) line(s)"
db_exec pg_isready -q -t 5 </dev/null >/dev/null 2>&1
[ "$(complaints)" -gt "$before" ] && ok "the same look with no database named does leave a FATAL line there (why -d postgres is given)" \
    || bad "pg_isready with no database named left no line: the reason for -d postgres is gone"

cert_end() {  # cert_end CLIENT-DIR HOST ADDRESS → the script's output; its exit code in RC
    OUT="$(docker run --rm -i --network "$NET" --add-host "$2:$3" -e PGHOST="$2" -e PGPORT=5432 \
        -e PGSSLROOTCERT=/etc/ephem-db-client/ca.crt -v "$1:/etc/ephem-db-client:ro" \
        --entrypoint python3 "$IMAGE" -I - < "$REPO/scripts/db-cert-expiry.py" 2>&1)"; RC=$?
}
want=$(date -u -d "$(openssl x509 -in "$T/pg/server.crt" -noout -enddate | cut -d= -f2)" +%s)
cert_end "$T/client" "$NAME" "$PG_IP"
[ "$RC" = 0 ] && [ "$OUT" = "$want $NAME 5432" ] && ok "the end of the server's certificate, read over a checked connection ($(date -u -d "@$want" +%F)), with the server it came from" \
    || bad "db-cert-expiry.py gave '$OUT' (exit $RC), the certificate says $want"
cert_end "$T/wrongca" "$NAME" "$PG_IP"
[ "$RC" != 0 ] && [ -z "$OUT" ] && ok "a certificate the authority file does not vouch for: no date, exit 1" \
    || bad "with the wrong authority file it gave '$OUT' (exit $RC)"
cert_end "$T/client" "$NAME" "$PLAIN_IP"
[ "$RC" != 0 ] && [ -z "$OUT" ] && ok "a server without TLS: no date, exit 1" || bad "without TLS it gave '$OUT' (exit $RC)"
cert_end "$T/client" "$NAME" "10.78.0.250"
[ "$RC" != 0 ] && [ -z "$OUT" ] && ok "no server at that address: no date, exit 1" || bad "with nothing there it gave '$OUT' (exit $RC)"

# The file and what is read from it: no network, no container.
C="$T/certproj"; mkdir -p "$C/db-client" "$C/scripts"; cp "$REPO/scripts/db-cert-expiry.py" "$C/scripts/"
printf 'EPHEM_MODE=server\nSERVER_DATABASE=external\nDB_HOST=%s\nDB_SSLMODE=verify-full\n' "$NAME" > "$C/.env"
in_c() { ( EPHEM_ROOT="$C"; cd "$C" || exit 1; "$@" ); }
stamp() { echo $(( $(date +%s) + $1 )) > "$C/db-client/server-cert.expires"; }
stamp $(( 200 * 86400 + 3600 ))
[ "$(in_c db_cert_days)" = 200 ] && [ -z "$(in_c db_cert_warning)" ] && has "$(in_c db_cert_status_text)" "valid until" && has "$(in_c db_cert_status_text)" "(200 days)" \
    && ok "200 days left: said in the status line, no warning" || bad "200 days: days '$(in_c db_cert_days)', status '$(in_c db_cert_status_text)', warning '$(in_c db_cert_warning | head -1)'"
stamp $(( 12 * 86400 + 3600 ))
[ "$(in_c db_cert_days)" = 12 ] && has "$(in_c db_cert_warning)" "expires in 12 day(s)" && has "$(in_c db_cert_warning)" "$NAME" && has "$(in_c db_cert_status_text)" "expires in 12 day(s)" \
    && ok "12 days left: the warning names the server and the day" || bad "12 days: days '$(in_c db_cert_days)', warning '$(in_c db_cert_warning | head -1)'"
stamp 3600
[ "$(in_c db_cert_days)" = 0 ] && has "$(in_c db_cert_warning)" "expires in 0 day(s)" && ok "its last day counts as 0 days left, not as expired" \
    || bad "last day: days '$(in_c db_cert_days)'"
stamp -3600
[ "$(in_c db_cert_days)" = -1 ] && has "$(in_c db_cert_warning)" "expired on" && has "$(in_c db_cert_status_text)" "EXPIRED on" \
    && ok "an hour past its end: expired, said as such" || bad "past its end: days '$(in_c db_cert_days)', warning '$(in_c db_cert_warning | head -1)'"
stamp $(( 12 * 86400 ))
( EPHEM_ROOT="$C"; cd "$C" || exit 1; set_env_key DB_SSLMODE require )
[ -z "$(in_c db_cert_days)" ] && [ -z "$(in_c db_cert_warning)" ] && [ -z "$(in_c db_cert_status_text)" ] \
    && ok "certificate not checked (require): its end stops nothing, so nothing is said" || bad "with require something was said: '$(in_c db_cert_warning | head -1)'"
( EPHEM_ROOT="$C"; cd "$C" || exit 1; set_env_key DB_SSLMODE verify-full; set_env_key SERVER_DATABASE local )
[ -z "$(in_c db_cert_days)" ] && [ -z "$(in_c db_cert_warning)" ] && ok "database in this server's own container: nothing is said" \
    || bad "with its own container something was said: '$(in_c db_cert_warning | head -1)'"
( EPHEM_ROOT="$C"; cd "$C" || exit 1; set_env_key SERVER_DATABASE external )
rm -f "$C/db-client/server-cert.expires"
[ -z "$(in_c db_cert_days)" ] && [ -z "$(in_c db_cert_warning)" ] && [ -z "$(in_c db_cert_status_text)" ] \
    && ok "end not known yet (no file): nothing is said, nothing fails" || bad "with no file something was said"
# db_cert_refresh: the answer of the Odoo container, written down; no answer keeps the file.
refresh_with() {  # refresh_with ODOO-STATE ANSWER
    ( EPHEM_ROOT="$C"; cd "$C" || exit 1
      svc_state() { echo "$S"; }; compose() { cat >/dev/null; printf '%s' "$A"; [ -n "$A" ]; }
      S="$1"; A="$2"; db_cert_refresh )
}
refresh_with running "$(( want + 86400 )) other.example 5432"
refresh_with running "$(( want + 86400 )) $NAME 6432"
[ ! -e "$C/db-client/server-cert.expires" ] && ok "the answer of a container still set for another server (name, or port) is not written down" \
    || bad "an answer for another server was written: '$(cat "$C/db-client/server-cert.expires" 2>/dev/null)'"
refresh_with running "$want $NAME 5432"
[ "$(cat "$C/db-client/server-cert.expires" 2>/dev/null)" = "$want" ] && ok "db_cert_refresh writes down what the server answered" \
    || bad "after a refresh the file holds '$(cat "$C/db-client/server-cert.expires" 2>/dev/null)'"
refresh_with running ""; rc1=$?
refresh_with running "Traceback (most recent call last)"; rc2=$?
refresh_with exited "12345 $NAME 5432"; rc3=$?
[ "$rc1$rc2$rc3" = 000 ] && [ "$(cat "$C/db-client/server-cert.expires" 2>/dev/null)" = "$want" ] \
    && ok "no answer, a wrong answer, Odoo stopped: the file stays as it is, and the caller does not fail" \
    || bad "a refresh that got nothing: exit codes $rc1$rc2$rc3, file '$(cat "$C/db-client/server-cert.expires" 2>/dev/null)'"
( EPHEM_ROOT="$C"; cd "$C" || exit 1; set_env_key DB_SSLMODE require )
refresh_with running "$want $NAME 5432"
[ ! -e "$C/db-client/server-cert.expires" ] && ok "once the certificate is no longer checked, the file is taken away" \
    || bad "the file is still there although the certificate is not checked"

echo; echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
