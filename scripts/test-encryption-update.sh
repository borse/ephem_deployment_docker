#!/bin/bash
# ──────────────────────────────────────────────
# ePHEM: encryption brought up to date, checks (developer machine, not the
# server)
#
# scripts/encryption-update.sh, by itself and as update 1 of a server's
# setup (scripts/updates/001-encryption.sh, run by scripts/server-update.sh),
# tried on a server as one set up before looks: an nginx of before OpenSSL
# 3.5, a config written before, the renewal loop of before, certificates
# with P-256 keys.
# With the real nginx, the real certbot and a certificate authority of this
# run's own (Pebble, Let's Encrypt's test server):
#   - what is found behind, and what is not counted (a certificate nginx
#     does not serve, an RSA key)
#   - --check and an answer of no change nothing
#   - a server that cannot reach Docker Hub: everything else is applied,
#     nginx runs on, and the server stays at setup version 0
#   - an image that refuses this server's config is not started, and its
#     name goes back to the image that runs
#   - with a newer image: nginx runs on it, the config has the list of
#     today, a client without the post-quantum key exchange gets P-384, and
#     the server is at setup version 1
#   - what only a person can change is named and left alone
#
# The version numbers themselves, the order of updates and the menu's lines
# are checked without Docker in scripts/test-server-update.sh.
#
# Docker Hub is a small stand-in for the one command that would reach it
# (docker compose pull), so that this runs without a network and never moves
# an image name of this machine: the nginx of the test stack has an image
# name of this run's own. Nothing else on this machine is touched: a
# throwaway directory stands in for the repo root, with a compose project of
# this run's own (ephem-enc-test-N, removed at the end).
#
# Needs: docker (certbot/certbot, nginx:alpine, nginx:1.26-alpine and Pebble
# are pulled if missing), openssl, git.
# Usage: bash scripts/test-encryption-update.sh
# ──────────────────────────────────────────────
set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
PROJECT="ephem-enc-test-$$"
NGX="ephem-enc-test-$$-nginx:latest"      # the image name of the test stack's nginx
OLD_NGINX="nginx:1.26-alpine"             # OpenSSL 3.3
PEBBLE_IMAGE="${EPHEM_TEST_PEBBLE:-ghcr.io/letsencrypt/pebble:latest}"
REAL_DOCKER="$(command -v docker)" || { echo "docker is needed for this check"; exit 1; }

mkdir -p "$T/nginx" "$T/scripts/updates" "$T/bin"
cp "$REPO/scripts/nginx-lib.sh" "$REPO/scripts/rekey-certs.sh" "$REPO/scripts/encryption-update.sh" \
   "$REPO/scripts/stack-lib.sh" "$REPO/scripts/ssh-hostkeys-lib.sh" "$REPO/scripts/server-update.sh" "$T/scripts/"
cp "$REPO/scripts/updates/001-encryption.sh" "$T/scripts/updates/"
cp "$REPO/nginx/default.conf" "$T/nginx/default.conf"
printf 'NGINX_MAX_UPLOAD=100M\n' > "$T/.env"
: > "$T/nginx/active.conf"

for img in "$OLD_NGINX" nginx:alpine certbot/certbot "$PEBBLE_IMAGE"; do
    docker image inspect "$img" >/dev/null 2>&1 || docker pull -q "$img" >/dev/null 2>&1 \
        || { echo "this check needs the image $img"; rm -rf "$T"; exit 1; }
done
docker tag "$OLD_NGINX" "$NGX" || exit 1

# Docker Hub, for "docker compose pull" alone: what the file $T/hub says.
#   newer   a current nginx arrives under the stack's image name
#   broken  an image arrives that is no nginx at all
#   same    nothing newer
#   (else)  no way out
cat > "$T/bin/docker" <<SHIM
#!/bin/sh
for a in "\$@"; do
    if [ "\$a" = pull ]; then
        case "\$(cat "$T/hub" 2>/dev/null)" in
            newer)  exec "$REAL_DOCKER" tag nginx:alpine "$NGX" ;;
            broken) exec "$REAL_DOCKER" tag certbot/certbot "$NGX" ;;
            same)   exit 0 ;;
            *)      echo 'Error response from daemon: Get "https://registry-1.docker.io/v2/": context deadline exceeded' >&2; exit 1 ;;
        esac
    fi
done
exec "$REAL_DOCKER" "\$@"
SHIM
chmod +x "$T/bin/docker"

# The stack: nginx held as the real one is (read only, the same mounts), the
# renewal container with the loop of before, and the test authority.
ENTRY_NOW="$(grep -m 1 '^    entrypoint: .*certbot renew' "$REPO/docker-compose.yml")"
ENTRY_OLD="$(printf '%s\n' "$ENTRY_NOW" | sed 's/ --elliptic-curve secp384r1//')"
compose_file() {  # compose_file ENTRYPOINT_LINE
    cat > "$T/docker-compose.yml" <<YAML
name: $PROJECT
services:
  certbot:
    image: certbot/certbot
$1
    volumes:
      - etc:/etc/letsencrypt
      - www:/var/www/certbot
    networks: [acme]
  nginx:
    image: $NGX
    extra_hosts: ["odoo:127.0.0.1"]
    ports: ["127.0.0.1::443"]
    volumes:
      - ./nginx/active.conf:/etc/nginx/conf.d/default.conf:ro
      - etc:/etc/letsencrypt:ro
      - www:/var/www/certbot:ro
      - cache:/var/cache/nginx
      - type: tmpfs
        target: /var/run
      - type: tmpfs
        target: /tmp
    read_only: true
    cap_drop: [ALL]
    cap_add: [CHOWN, DAC_OVERRIDE, SETGID, SETUID, NET_BIND_SERVICE]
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
  cache: {}
networks:
  acme: {}
YAML
}
compose_file "$ENTRY_OLD"

cleanup() {
    "$REAL_DOCKER" compose -f "$T/docker-compose.yml" down -v --remove-orphans >/dev/null 2>&1
    "$REAL_DOCKER" image rm "$NGX" >/dev/null 2>&1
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
has()  { if printf '%s\n' "$2" | grep -q -- "$3"; then ok "$1"; else bad "$1: no '$3' in: $(printf '%s' "$2" | tail -n 6 | tr '\n' '|')"; fi; }
hasnt(){ if printf '%s\n' "$2" | grep -q -- "$3"; then bad "$1: '$3' is there"; else ok "$1"; fi; }

TAB="$(printf '\t')"
run()  { PATH="$T/bin:$PATH" bash "$T/scripts/encryption-update.sh" "$@" 2>&1 | sed 's/\x1b\[[0-9;]*m//g'; return "${PIPESTATUS[0]}"; }
key()  { EPHEM_CERTS_TABLE=""; EPHEM_OWN_TABLE=""; certs_refresh; cert_key_of "$1"; }
# The same through the setup updates of the server, and the version it has.
update() { PATH="$T/bin:$PATH" bash "$T/scripts/server-update.sh" "$@" 2>&1 | sed 's/\x1b\[[0-9;]*m//g'; return "${PIPESTATUS[0]}"; }
version() { grep '^EPHEM_SETUP_VERSION=' "$T/.env" | cut -d= -f2 | grep . || echo none; }
line() { tls_groups_in_conf; }
image_of_nginx() { docker inspect -f '{{.Image}}' "$(dc ps -q nginx 2>/dev/null | head -n 1)" 2>/dev/null; }
id_of() { docker image inspect -f '{{.Id}}' "$1" 2>/dev/null; }
port() { dc port nginx 443 2>/dev/null | sed 's/.*://'; }
temp_key() {  # temp_key CLIENT_OPTIONS...: the key exchange a client is given for a.example.org
    openssl s_client -connect "127.0.0.1:$(port)" -servername a.example.org "$@" </dev/null 2>&1 \
        | grep -E '(Server|Peer) Temp Key' | head -n 1
}
old_style() {  # old_style DOMAIN KEYARGS...: a certificate as an older server has it
    local d="$1"; shift
    certbot_cli certonly --webroot -w /var/www/certbot -d "$d" --cert-name "$d" "$@" \
        --email admin@example.org --agree-tos --no-eff-email --non-interactive >/dev/null 2>&1
}

dc up -d pebble >/dev/null 2>&1 || { echo "the test stack could not be started"; exit 1; }
dc run --rm -T --entrypoint sh certbot -c 'printf "server = https://pebble:14000/dir\nno-verify-ssl = true\n" > /etc/letsencrypt/cli.ini' </dev/null \
    || { echo "could not prepare the certificate store"; exit 1; }
for _ in $(seq 1 40); do
    dc logs pebble 2>/dev/null | grep -q 'Listening on' && break
    sleep 0.5
done
dc logs pebble 2>/dev/null | grep -q 'Listening on' || { echo "the test certificate authority did not start:"; dc logs pebble 2>&1 | tail -5; exit 1; }

echo "A server as one set up before"
old_style a.example.org    --key-type ecdsa --elliptic-curve secp256r1 || bad "could not make a.example.org"
old_style b.example.org    --key-type ecdsa --elliptic-curve secp256r1 || bad "could not make b.example.org"
old_style c.example.org    --key-type rsa --rsa-key-size 2048          || bad "could not make c.example.org"
old_style gone.example.org --key-type ecdsa --elliptic-curve secp256r1 || bad "could not make gone.example.org"
# Its config: three domains (gone.example.org is a certificate left behind,
# served by nobody), with the key exchange line of before December 2026.
EPHEM_NGINX_PQ=no render_active_conf a.example.org b.example.org c.example.org >/dev/null 2>&1
sed 's|^ssl_ecdh_curve .*|ssl_ecdh_curve X25519:prime256v1:secp384r1;|' "$NGINX_ACTIVE" > "$T/conf.before" && cat "$T/conf.before" > "$NGINX_ACTIVE"
dc up -d nginx certbot >/dev/null 2>&1
sleep 4
is "nginx runs, on the image of before"            "$(nginx_state) $([ "$(image_of_nginx)" = "$(id_of "$OLD_NGINX")" ] && echo old)" "running old"
is "its key exchange line is the one of before"    "$(line)" "X25519:prime256v1:secp384r1"
certbot_loop_is_old && ok "the renewal container runs the loop of before" || bad "the renewal loop is not seen as the one of before"
NEW_KNOWS=no; [ "$(EPHEM_NGINX_PQ="" tls_groups)" = "secp384r1:X25519:prime256v1" ] && ok "that nginx takes the plain list only" || bad "the old nginx was given: $(tls_groups)"
# The git pull: the compose file is the one of today, the containers that
# run are still the ones of before.
compose_file "$ENTRY_NOW"
certbot_loop_is_old && ok "after the pull the renewal container still runs the loop of before" || bad "the renewal loop changed by itself"

echo; echo "What is found behind"
P="$(enc_pending)"; rc=$?
is "the server could be asked"                     "$rc" 0
is "nginx itself, its config, the renewal, two certificates" \
   "$(printf '%s\n' "$P" | enc_todo | cut -f1 | xargs)" "nginx-image nginx-conf renewal-loop cert cert"
is "the certificates are the two served with a P-256 key" "$(printf '%s\n' "$P" | awk -F'\t' '$1 == "cert" { print $2 }' | xargs)" "a.example.org b.example.org"
hasnt "a certificate nginx does not serve is not counted" "$P" "gone.example.org"
hasnt "nor one with an RSA key"                    "$P" "c.example.org"
is "the config line of before is named"            "$(printf '%s\n' "$P" | awk -F'\t' '$1 == "nginx-conf" { print $2 }')" "X25519:prime256v1:secp384r1"
( dc() { return 1; }
  enc_pending >/dev/null; [ $? -eq 2 ] ) && ok "a server that gives no answer: said as such, not as up to date" || bad "no answer is not told apart"

echo; echo "--check, and an answer of no"
out="$(run --check)"; rc=$?
is "--check: exit 3, something is behind"          "$rc" 3
has "it names nginx itself"                        "$out" "nginx itself.* is too old"
has "the renewal"                                  "$out" "The renewal of certificates"
has "and the certificates"                         "$out" "a.example.org b.example.org"
has "and says Odoo is not restarted"               "$out" "Odoo is not restarted"
is "--check changed nothing: the config"           "$(line)" "X25519:prime256v1:secp384r1"
is "the keys"                                      "$(key a.example.org)" prime256v1
certbot_loop_is_old && ok "the renewal" || bad "--check changed the renewal container"
out="$(update --check)"; rc=$?
is "as a setup update: --check exits 3"            "$rc" 3
has "this server is at setup version 0"            "$out" "This server:    setup version 0"
has "these scripts at 1"                           "$out" "These scripts:  setup version 1"
has "the update is named"                          "$out" "1  Encryption brought up to date"
has "with what it interrupts"                      "$out" "Stops:  the site for a few seconds"
is "that changed nothing either"                   "$(line) $(key a.example.org) $(version)" "X25519:prime256v1:secp384r1 prime256v1 none"
out="$(printf 'n\n' | run)"; rc=$?
is "an answer of no: exit 0"                       "$rc" 0
has "and it says so"                               "$out" "Nothing was changed"
is "nothing was changed"                           "$(line) $(key a.example.org)" "X25519:prime256v1:secp384r1 prime256v1"

echo; echo "Where there is nothing of the kind"
printf 'SERVER_ACCESS=direct\n' >> "$T/.env"
out="$(run)"; rc=$?
is "direct access: exit 0"                         "$rc" 0
has "nothing to bring up to date"                  "$out" "runs without nginx"
printf 'NGINX_MAX_UPLOAD=100M\nSERVER_ACCESS=proxy\nPROXY_DOMAIN=a.example.org\n' > "$T/.env"
out="$(run)"; rc=$?
is "behind a proxy on another machine: exit 0"     "$rc" 0
has "it points to that machine"                    "$out" "reverse proxy on another machine"
is "enc_pending finds nothing there"               "$(enc_pending | wc -l | tr -d ' ')" 0
printf 'NGINX_MAX_UPLOAD=100M\n' > "$T/.env"

echo; echo "A server that does not reach Docker Hub (as a setup update)"
: > "$T/hub"
out="$(update --yes)"; rc=$?
is "exit 1: not everything could be applied"       "$rc" 1
has "it says the image could not be downloaded"    "$out" "No nginx image could be downloaded"
is "nginx runs on, on the image it had"            "$(nginx_state) $([ "$(image_of_nginx)" = "$(id_of "$OLD_NGINX")" ] && echo old)" "running old"
is "the config has the best list that nginx takes" "$(line)" "secp384r1:X25519:prime256v1"
certbot_loop_asks_p384 && ok "the renewal asks for P-384" || bad "the renewal container was not changed"
is "a.example.org has a P-384 key"                 "$(key a.example.org)" secp384r1
is "b.example.org too"                             "$(cert_key_of b.example.org)" secp384r1
is "the certificate nobody serves was left alone"  "$(cert_key_of gone.example.org)" prime256v1
is "the RSA one too"                               "$(cert_key_of c.example.org)" rsa2048
has "what is left is said: nginx itself"           "$out" "Still behind"
is "and that alone"                                "$(enc_pending | enc_todo | cut -f1 | xargs)" "nginx-image"
has "the update is said not to have finished"      "$out" "Update 1 did not finish"
is "the server stays at setup version 0"           "$(version)" none
has "a TLS 1.2 client is given P-384 by that nginx" "$(temp_key -tls1_2)" "secp384r1\|P-384"

echo; echo "An image that is no good here"
echo broken > "$T/hub"
out="$(run --yes)"; rc=$?
is "exit 1"                                        "$rc" 1
has "it was not started"                           "$out" "refuses the config this server has"
is "the image name is back on the image that runs" "$(id_of "$NGX")" "$(id_of "$OLD_NGINX")"
is "nginx runs on"                                 "$(nginx_state) $([ "$(image_of_nginx)" = "$(id_of "$OLD_NGINX")" ] && echo old)" "running old"
echo same > "$T/hub"
out="$(run --yes)"; rc=$?
has "nothing newer on Docker Hub: said so, exit 1" "$rc $out" "^1 \|There is no newer"
has "with its reason"                              "$out" "There is no newer"

echo; echo "With a newer nginx image (as a setup update)"
if [ "$(docker run --rm --network none --entrypoint sh nginx:alpine -c 'printf "%s\n" "pid /tmp/p.pid; events {} http { server { listen 127.0.0.1:65443 ssl; ssl_reject_handshake on; ssl_ecdh_curve '"$TLS_GROUPS_BEST"'; } }" > /tmp/p.conf; nginx -t -q -c /tmp/p.conf >/dev/null 2>&1 && echo yes')" = yes ]; then
    NEW_KNOWS=yes
    echo newer > "$T/hub"
    out="$(update --yes)"; rc=$?
    is "exit 0: all applied"                       "$rc" 0
    has "it says so"                               "$out" "Done: nginx, its config"
    has "the update is applied"                    "$out" "Update 1 is applied"
    is "the server is at setup version 1"          "$(version)" 1
    is "nginx runs on the newer image"             "$(nginx_state) $([ "$(image_of_nginx)" = "$(id_of nginx:alpine)" ] && echo new)" "running new"
    is "the config has the list of today"          "$(line)" "$TLS_GROUPS_BEST"
    is "nothing is left to apply"                  "$(enc_pending | enc_todo | wc -l | tr -d ' ')" 0
    has "TLS 1.3, a client that asks for X25519 first: given P-384" "$(temp_key -tls1_3 -groups X25519:secp384r1)" "secp384r1\|P-384"
    has "TLS 1.2: given P-384"                     "$(temp_key -tls1_2)" "secp384r1\|P-384"
    has "the certificate nginx answers with has a P-384 key" \
        "$(openssl s_client -connect "127.0.0.1:$(port)" -servername a.example.org </dev/null 2>/dev/null | openssl x509 -noout -text 2>/dev/null | grep 'ASN1 OID')" "secp384r1"
    out="$(run </dev/null)"; rc=$?
    is "run again: exit 0 with no question"        "$rc" 0
    has "nothing to apply"                         "$out" "Nothing to apply"
    out="$(run --check)"; rc=$?
    is "--check: exit 0"                           "$rc" 0
    out="$(update --check)"; rc=$?
    is "the setup updates: nothing to apply, exit 0" "$rc $(printf '%s\n' "$out" | grep -c 'Nothing to apply')" "0 1"
    # A server that was at version 0 for no reason (set up by the scripts of
    # December 2026, before the numbers): the update finds nothing and is
    # recorded all the same.
    printf 'NGINX_MAX_UPLOAD=100M\n' > "$T/.env"
    out="$(update --yes)"; rc=$?
    is "a server that needs nothing of it: exit 0, version 1" "$rc $(version)" "0 1"
    has "and it says that nothing was behind"      "$out" "Nothing to apply"
else
    echo "  (this machine's nginx:alpine does not know the list of today: docker pull nginx:alpine, then these checks run too)"
fi

echo; echo "What only a person can change"
printf 'NGINX_MAX_UPLOAD=100M\nBACKUP_AGE_RECIPIENT=age1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqsexample\n' > "$T/.env"
# A certificate of your own with a P-256 key, served for one more domain.
dc run --rm -T --entrypoint sh certbot -c 'mkdir -p /etc/letsencrypt/own/x.example.org && cd /etc/letsencrypt/own/x.example.org &&
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 90 -subj "/CN=x.example.org" \
        -addext "subjectAltName=DNS:x.example.org" -keyout privkey.pem -out fullchain.pem 2>/dev/null' </dev/null
printf 'server {\n    listen 443 ssl;\n    server_name x.example.org;\n    ssl_certificate /etc/letsencrypt/own/x.example.org/fullchain.pem;\n    ssl_certificate_key /etc/letsencrypt/own/x.example.org/privkey.pem;\n}\n' >> "$NGINX_ACTIVE"
P="$(enc_pending)"
has "a certificate of your own on P-256 is found"  "$P" "^own${TAB}x.example.org$"
has "and a classic backup key"                     "$P" "^backup-key"
out="$(run --check)"; rc=$?
if [ "$NEW_KNOWS" = yes ]; then is "neither is something to apply: --check exits 0" "$rc" 0; fi
has "both are named as left for you"               "$out" "Left for you"
has "the certificate"                              "$out" "Your own certificate x.example.org"
has "the backup key"                               "$out" "Backups are encrypted to a classic key"
is "your certificate was not touched"              "$(EPHEM_CERTS_TABLE=""; EPHEM_OWN_TABLE=""; certs_refresh; own_cert_key_of x.example.org)" secp256r1
printf 'NGINX_MAX_UPLOAD=100M\nBACKUP_AGE_RECIPIENT=age1pq1example\n' > "$T/.env"
hasnt "a post-quantum backup key is not named"     "$(enc_pending)" "backup-key"

echo
echo "passed: $PASS   failed: $FAIL"
[ "$FAIL" -eq 0 ]
