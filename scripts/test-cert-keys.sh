#!/bin/bash
# ──────────────────────────────────────────────
# ePHEM: the key of a Let's Encrypt certificate, checks (developer machine,
# not the server)
#
# Since December 2026 a certificate is asked for with a P-384 key, and one
# whose key is on the curve P-256 is moved to P-384: at its next renewal, or
# now with scripts/rekey-certs.sh (HARDENING.md, section 5f). Tried here with
# the real certbot against a certificate authority of this run's own (Pebble,
# Let's Encrypt's test server):
#   - a new certificate gets a P-384 key, whatever certbot would choose
#   - the scan reads the key of each certificate (P-256, P-384, RSA)
#   - the renewal loop of docker-compose.yml leaves a certificate that is not
#     due alone, moves a P-256 one to P-384 when it is due, keeps RSA as RSA
#   - what was moved stays P-384 at later renewals
#   - scripts/rekey-certs.sh: its list, its choice of certificates, a domain
#     that does not exist, and the change itself
#
# Nothing on this machine is touched: a throwaway directory stands in for the
# repo root, with a compose project of this run's own (containers, volumes
# and network named ephem-certkey-test-N, removed at the end).
#
# Needs: docker (certbot/certbot, nginx:alpine and Pebble are pulled if missing).
# Usage: bash scripts/test-cert-keys.sh
# ──────────────────────────────────────────────
set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
PROJECT="ephem-certkey-test-$$"
PEBBLE_IMAGE="${EPHEM_TEST_PEBBLE:-ghcr.io/letsencrypt/pebble:latest}"

mkdir -p "$T/nginx" "$T/scripts"
cp "$REPO/scripts/nginx-lib.sh" "$REPO/scripts/rekey-certs.sh" "$T/scripts/"
cp "$REPO/nginx/default.conf" "$T/nginx/default.conf"
: > "$T/.env"
# What the functions read to know that HTTPS is set up here.
cat > "$T/nginx/active.conf" <<'CONF'
server {
    listen 443 ssl;
    server_name old.example.org;
    ssl_certificate /etc/letsencrypt/live/old.example.org/fullchain.pem;
}
CONF
# The certbot and nginx of the real stack by name, and the test authority.
# PEBBLE_VA_ALWAYS_VALID: it issues without looking the domain up.
cat > "$T/docker-compose.yml" <<YAML
name: $PROJECT
services:
  certbot:
    image: certbot/certbot
    volumes:
      - etc:/etc/letsencrypt
      - www:/var/www/certbot
    networks: [acme]
  nginx:
    image: nginx:alpine
    networks: [acme]
  pebble:
    image: $PEBBLE_IMAGE
    command: ["-config", "/test/config/pebble-config.json"]
    environment:
      PEBBLE_VA_ALWAYS_VALID: "1"
      PEBBLE_VA_NOSLEEP: "1"
      PEBBLE_WFE_NONCEREJECT: "0"
    networks: [acme]
volumes:
  etc: {}
  www: {}
networks:
  acme: {}
YAML

cleanup() {
    docker compose -f "$T/docker-compose.yml" down -v --remove-orphans >/dev/null 2>&1
    rm -rf "$T"
}
trap cleanup EXIT

export EPHEM_ROOT="$T"
# shellcheck source=nginx-lib.sh
source "$REPO/scripts/nginx-lib.sh"

PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); printf '  \033[0;32m✓\033[0m %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  \033[0;31m✗\033[0m %s\n' "$1"; }
is()   { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2', wanted '$3'"; fi; }

dc up -d pebble nginx >/dev/null 2>&1 || { echo "docker is needed for this check (and the images certbot/certbot, nginx:alpine, $PEBBLE_IMAGE)"; exit 1; }
# Every certbot run of this test talks to the test authority: certbot reads
# this file by itself, so the commands below are the ones a server runs.
dc run --rm -T --entrypoint sh certbot -c 'printf "server = https://pebble:14000/dir\nno-verify-ssl = true\n" > /etc/letsencrypt/cli.ini' </dev/null \
    || { echo "could not prepare the certificate store"; exit 1; }
for _ in $(seq 1 40); do
    dc logs pebble 2>/dev/null | grep -q 'Listening on' && break
    sleep 0.5
done
dc logs pebble 2>/dev/null | grep -q 'Listening on' || { echo "the test certificate authority did not start:"; dc logs pebble 2>&1 | tail -5; exit 1; }

key() { EPHEM_CERTS_TABLE=""; EPHEM_OWN_TABLE=""; certs_refresh; cert_key_of "$1"; }
old_style() {  # old_style DOMAIN KEYARGS...: a certificate as an older server has it
    local d="$1"; shift
    certbot_cli certonly --webroot -w /var/www/certbot -d "$d" --cert-name "$d" "$@" \
        --email admin@example.org --agree-tos --no-eff-email --non-interactive >/dev/null 2>&1
}
# The renewal command of the stack, word for word from docker-compose.yml.
LOOP="$(grep -o 'certbot renew [^;]*' "$REPO/docker-compose.yml" | head -n 1)"
# Without a terminal certbot waits up to eight minutes before it renews:
# right for the nightly loop, not for a test.
NOW="--no-random-sleep-on-renew"

echo "certbot here: $(certbot_cli --version 2>/dev/null | tr -d '\r' | tail -n 1)"

echo; echo "A new certificate"
issue_cert new.example.org admin@example.org >/dev/null 2>&1 && ok "issue_cert: issued" || bad "issue_cert failed"
is "its key is P-384" "$(key new.example.org)" secp384r1

echo; echo "Certificates as older servers have them, and what the scan reads"
old_style old.example.org  --key-type ecdsa --elliptic-curve secp256r1 && ok "a certificate with a P-256 key made" || bad "could not make the P-256 certificate"
old_style rsa.example.org  --key-type rsa --rsa-key-size 2048          && ok "a certificate with an RSA 2048 key made" || bad "could not make the RSA certificate"
is "the scan reads P-256"     "$(key old.example.org)" prime256v1
is "the scan reads RSA 2048"  "$(key rsa.example.org)" rsa2048
cert_key_is_256 "$(cert_key_of old.example.org)" && ok "P-256 counts as a 256-bit curve" || bad "P-256 is not seen as a 256-bit curve"
cert_key_is_256 "$(cert_key_of new.example.org)" && bad "P-384 is taken for a 256-bit curve" || ok "P-384 does not"
cert_key_is_256 "$(cert_key_of rsa.example.org)" && bad "RSA is taken for a 256-bit curve" || ok "RSA does not"
cert_key_is_256 secp256r1 && cert_key_is_256 ED25519 && ok "the other spellings count too (secp256r1, Ed25519)" || bad "secp256r1 or Ed25519 is not seen as a 256-bit curve"
is "said for people: P-256"    "$(cert_key_text prime256v1)" "P-256"
is "said for people: RSA 2048" "$(cert_key_text rsa2048)" "RSA 2048"
is "the domains and the end of a certificate are read as before" "$(cert_domains_of old.example.org)" "old.example.org"
[ -n "$(cert_expiry_of old.example.org)" ] && ok "its end is read" || bad "the end of old.example.org is not read"

echo; echo "The renewal loop ($LOOP)"
case "$LOOP" in *"--elliptic-curve secp384r1"*) ok "it asks for P-384" ;; *) bad "docker-compose.yml: the renewal does not ask for P-384" ;; esac
# shellcheck disable=SC2086  # the command, word by word
dc run --rm -T --entrypoint "" certbot $LOOP $NOW </dev/null >/dev/null 2>&1 && ok "run with nothing due: ends well" || bad "the renewal command failed with nothing due"
is "a certificate that is not due keeps its key" "$(key old.example.org)" prime256v1
issue_cert old.example.org admin@example.org >/dev/null 2>&1 && ok "asking again for a domain that has a certificate: no error" || bad "issue_cert failed on a domain that has a certificate"
is "and that certificate is kept as it is" "$(key old.example.org)" prime256v1
# Due: the same command, told that every certificate is due.
# shellcheck disable=SC2086
dc run --rm -T --entrypoint "" certbot $LOOP --force-renewal $NOW </dev/null >/dev/null 2>&1 && ok "run with every certificate due: ends well" || bad "the renewal command failed with every certificate due"
is "the P-256 certificate now has a P-384 key" "$(key old.example.org)" secp384r1
is "the RSA certificate stays RSA"             "$(cert_key_of rsa.example.org)" rsa2048
is "the P-384 one stays P-384"                 "$(cert_key_of new.example.org)" secp384r1
dc run --rm -T --entrypoint "" certbot certbot renew --quiet --force-renewal $NOW </dev/null >/dev/null 2>&1
is "a later renewal that asks for nothing keeps P-384" "$(key old.example.org)" secp384r1

echo; echo "scripts/rekey-certs.sh"
old_style two.example.org   --key-type ecdsa --elliptic-curve secp256r1 || bad "could not make two.example.org"
old_style three.example.org --key-type ecdsa --elliptic-curve secp256r1 || bad "could not make three.example.org"
out="$(bash "$T/scripts/rekey-certs.sh" --list 2>&1)"
printf '%s\n' "$out" | grep -q 'two.example.org.*P-256' && printf '%s\n' "$out" | grep -q 'new.example.org.*P-384' && printf '%s\n' "$out" | grep -q 'rsa.example.org.*RSA 2048' \
    && ok "--list names the key of each certificate" || bad "--list: $(printf '%s' "$out" | tr '\n' '|')"
is "--list changes nothing" "$(key two.example.org)" prime256v1
out="$(bash "$T/scripts/rekey-certs.sh" nowhere.example.org 2>&1)"; rc=$?
[ $rc -ne 0 ] && printf '%s\n' "$out" | grep -q 'No Let.s Encrypt certificate named nowhere.example.org' \
    && ok "a domain without a certificate: refused, nothing changed" || bad "an unknown domain: rc $rc, $(printf '%s' "$out" | head -n 2 | tr '\n' '|')"
out="$(bash "$T/scripts/rekey-certs.sh" two.example.org 2>&1)"; rc=$?
[ $rc -eq 0 ] && ok "one domain named: ends well" || bad "rekey-certs.sh two.example.org: rc $rc: $(printf '%s' "$out" | tail -n 4 | tr '\n' '|')"
is "that certificate has a P-384 key"      "$(key two.example.org)" secp384r1
is "the other P-256 one was not touched"   "$(cert_key_of three.example.org)" prime256v1
printf '%s\n' "$out" | grep -q 'nginx reloaded' && ok "nginx was reloaded" || bad "no reload of nginx: $(printf '%s' "$out" | tail -n 3 | tr '\n' '|')"
out="$(bash "$T/scripts/rekey-certs.sh" 2>&1)"; rc=$?
[ $rc -eq 0 ] && ok "no argument: ends well" || bad "rekey-certs.sh: rc $rc: $(printf '%s' "$out" | tail -n 4 | tr '\n' '|')"
is "the last P-256 certificate has a P-384 key" "$(key three.example.org)" secp384r1
is "the RSA certificate is left alone"          "$(cert_key_of rsa.example.org)" rsa2048
out="$(bash "$T/scripts/rekey-certs.sh" 2>&1)"; rc=$?
[ $rc -eq 0 ] && printf '%s\n' "$out" | grep -q 'No Let.s Encrypt certificate has a key on a 256-bit curve' \
    && ok "run again: nothing left to change, and it says so" || bad "second run: rc $rc: $(printf '%s' "$out" | head -n 2 | tr '\n' '|')"
out="$(bash "$T/scripts/rekey-certs.sh" --all 2>&1)"; rc=$?
[ $rc -eq 0 ] && ok "--all: ends well" || bad "rekey-certs.sh --all: rc $rc: $(printf '%s' "$out" | tail -n 4 | tr '\n' '|')"
is "--all moves the RSA certificate to P-384 too" "$(key rsa.example.org)" secp384r1
dc run --rm -T --entrypoint "" certbot certbot renew --quiet --force-renewal $NOW </dev/null >/dev/null 2>&1
is "and its later renewals keep P-384" "$(key rsa.example.org)" secp384r1

echo; echo "While another certbot is at work (the renewal loop, with a certificate due)"
hold_lock() {  # hold_lock SECONDS: certbot's own lock on the store, held in the background
    dc run --rm -T --entrypoint python3 certbot -c "
import time
from certbot import util
util.lock_dir_until_exit('/etc/letsencrypt')
print('held', flush=True)
time.sleep($1)" </dev/null > "$T/lock.out" 2>&1 &
    LOCK_PID=$!
    for _ in $(seq 1 60); do grep -q held "$T/lock.out" && return 0; sleep 0.5; done
    bad "the lock could not be taken: $(tail -n 2 "$T/lock.out" | tr '\n' '|')"
}
hold_lock 25
out="$(CERTBOT_WAIT=0 bash "$T/scripts/rekey-certs.sh" two.example.org three.example.org 2>&1)"; rc=$?
[ $rc -eq 1 ] && printf '%s\n' "$out" | grep -q 'Another certbot is still at work' && ok "not waiting: fails, and says why" || bad "a held lock: rc $rc: $(printf '%s' "$out" | tail -n 4 | tr '\n' '|')"
is "the second certificate is not tried for the same answer" "$(printf '%s\n' "$out" | grep -c 'certbot renew --cert-name')" 1
out="$(bash "$T/scripts/rekey-certs.sh" two.example.org 2>&1)"; rc=$?
[ $rc -eq 0 ] && ok "waiting: the certificate is renewed once the other one is done" || bad "waiting for the lock: rc $rc: $(printf '%s' "$out" | tail -n 4 | tr '\n' '|')"
wait "$LOCK_PID" 2>/dev/null

echo; echo "The renewal loop that runs (what the Security check asks)"
certbot_loop_asks_p384 && bad "no renewal container, and it is taken to ask for P-384" || ok "no renewal container: not taken to ask for P-384"
# The service as a server has it: first with the line of before, then with
# the line of docker-compose.yml as it is now.
ENTRY_NOW="$(grep -m 1 '^    entrypoint: .*certbot renew' "$REPO/docker-compose.yml")"
ENTRY_OLD="$(printf '%s\n' "$ENTRY_NOW" | sed 's/ --elliptic-curve secp384r1//')"
with_entry() { awk -v e="$1" '{ print } $0 == "    image: certbot/certbot" { print e }' "$T/docker-compose.yml" > "$T/dc.new" && cat "$T/dc.new" > "$T/docker-compose.yml"; }
cp "$T/docker-compose.yml" "$T/dc.plain"
[ -n "$ENTRY_NOW" ] && [ "$ENTRY_NOW" != "$ENTRY_OLD" ] && ok "docker-compose.yml: the line of the loop is found" || bad "docker-compose.yml: no entrypoint line with the P-384 option"
with_entry "$ENTRY_OLD"; dc up -d certbot >/dev/null 2>&1
certbot_loop_asks_p384 && bad "the loop of before is taken to ask for P-384" || ok "a container with the loop of before: seen as such"
cat "$T/dc.plain" > "$T/docker-compose.yml"; with_entry "$ENTRY_NOW"; dc up -d certbot >/dev/null 2>&1
certbot_loop_asks_p384 && ok "after docker compose up -d certbot with the new file: it asks for P-384" || bad "the new loop is not seen to ask for P-384"
is "and that container runs" "$(docker inspect -f '{{.State.Status}}' "$(dc ps -q certbot 2>/dev/null | head -n 1)" 2>/dev/null)" running

echo
echo "passed: $PASS   failed: $FAIL"
[ "$FAIL" -eq 0 ]
