#!/bin/bash
# ──────────────────────────────────────────────
# ePHEM — nginx-lib.sh render check (developer machine, not the server)
#
# Renders nginx/active.conf the way the tools do, for every NGINX_RPC_ALLOW
# state, HTTP-only and HTTPS alike, and asks the real nginx image whether
# the result is valid (nginx -t). Also checks the address validator.
# Nothing on this machine is touched: a throwaway directory stands in for
# the repo root and self-signed certificates stand in for Let's Encrypt.
#
# Needs: docker (nginx:alpine is pulled if missing), openssl.
# Usage: bash scripts/test-nginx-render.sh
# ──────────────────────────────────────────────
set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/nginx" "$T/out" "$T/le/live/a.example.org" "$T/le/live/b.example.org"
cp "$REPO/nginx/default.conf" "$T/nginx/default.conf"
for d in a.example.org b.example.org; do
    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$d" \
        -keyout "$T/le/live/$d/privkey.pem" -out "$T/le/live/$d/fullchain.pem" >/dev/null 2>&1
done
chmod -R a+rX "$T/le"

export EPHEM_ROOT="$T"
# shellcheck source=nginx-lib.sh
source "$REPO/scripts/nginx-lib.sh"
# No certbot container here: pretend both domains have their own certificate.
certs_refresh() { EPHEM_CERTS_TABLE=$'a.example.org\ta.example.org\tx\nb.example.org\tb.example.org\tx'; }

# The key exchange line of every render below follows what this machine's
# nginx:alpine can do, as it does on a server. There is no compose project
# here: the library's own question, with docker run standing in for docker
# compose.
pq_ask() (  # pq_ask IMAGE [LIST] → 0 when that nginx takes the list (default: the post-quantum group)
    img="$1"
    dc() {
        case "$*" in
            "ps -aq nginx") ;;
            "run --rm --no-deps -T --entrypoint sh nginx "*) shift 7; docker run --rm --network none --entrypoint sh "$img" "$@" ;;
            *) echo "unexpected: dc $*" >&2; return 1 ;;
        esac
    }
    EPHEM_NGINX_PQ="" nginx_takes_groups "${2:-$TLS_GROUP_PQ}"
)
if pq_ask nginx:alpine; then export EPHEM_NGINX_PQ=yes; else export EPHEM_NGINX_PQ=no; fi

PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); printf '  \033[0;32m✓\033[0m %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  \033[0;31m✗\033[0m %s\n' "$1"; }

echo "Address validator"
for a in 203.0.113.55 0.0.0.0/0 10.20.0.0/16 1.2.3.4/32 ::1 2001:db8::1/64 2001:db8::/128 fe80::; do
    valid_rpc_addr "$a" && ok "accepts $a" || bad "rejects $a"
done
for a in 1.2.3.4/33 256.1.1.1 1.2.3 01.2.3.4 2001:db8::/129 "1.2.3.4;" deny all "" "10.0.0.1 10.0.0.2"; do
    valid_rpc_addr "$a" && bad "accepts '$a'" || ok "rejects '$a'"
done

nginx_t() {  # nginx_t FILE
    docker run --rm --add-host odoo:127.0.0.1 \
        -v "$1:/etc/nginx/conf.d/default.conf:ro" -v "$T/le:/etc/letsencrypt:ro" \
        nginx:alpine nginx -t 2>&1
}

echo; echo "Rendered configs"
block_of() {  # block_of FILE DOMAIN|"" → allow/deny lines of that server block's RPC location
    awk -v d="$2" '
        /^server[[:space:]]*\{/ { hit = (d == "") }
        d != "" && $0 ~ ("server_name[[:space:]]+" d ";") { hit = 1 }
        hit && /location ~ \^\// && index($0, "(xmlrpc|jsonrpc)") { inb = 1 }
        inb { print }
        inb && /^    }/ { exit }' "$1" | grep -E '^\s*(allow|deny)' | xargs
}
run_case() {  # run_case LABEL ALLOW OPEN WANT_HTTP WANT_A WANT_B
    local label="$1" allow="$2" open="$3" want_http="$4" want_a="$5" want_b="$6" f got n
    printf 'NGINX_MAX_UPLOAD=250M\nNGINX_RPC_ALLOW=%s\nNGINX_RPC_OPEN=%s\n' "$allow" "$open" > "$T/.env"
    # HTTP-only: one block, the server-wide default only
    if render_http_only_conf >/dev/null; then
        f="$T/out/http_${label}.conf"; cp "$NGINX_ACTIVE" "$f"
        n="$(grep -Fc 'location ~ ^/([^/]+/)?(xmlrpc|jsonrpc)' "$f")"
        [ "$n" -eq 1 ] && ok "$label / http: 1 RPC block" || bad "$label / http: $n RPC blocks"
        got="$(block_of "$f" "")"
        [ "$got" = "$want_http" ] && ok "$label / http: '$want_http'" || bad "$label / http: '$got', wanted '$want_http'"
        grep -q 'client_max_body_size 250M;' "$f" && ok "$label / http: upload limit kept" || bad "$label / http: upload limit lost"
        out="$(nginx_t "$f")" && ok "$label / http: nginx -t" || { bad "$label / http: nginx -t"; printf '%s\n' "$out" | sed 's/^/      /'; }
    else bad "$label / http: render failed"; fi
    # HTTPS: one block per domain, each decided on its own
    if render_active_conf a.example.org b.example.org >/dev/null; then
        f="$T/out/https_${label}.conf"; cp "$NGINX_ACTIVE" "$f"
        n="$(grep -Fc 'location ~ ^/([^/]+/)?(xmlrpc|jsonrpc)' "$f")"
        [ "$n" -eq 2 ] && ok "$label / https: 2 RPC blocks" || bad "$label / https: $n RPC blocks"
        got="$(block_of "$f" a.example.org)"
        [ "$got" = "$want_a" ] && ok "$label / https a: '$want_a'" || bad "$label / https a: '$got', wanted '$want_a'"
        got="$(block_of "$f" b.example.org)"
        [ "$got" = "$want_b" ] && ok "$label / https b: '$want_b'" || bad "$label / https b: '$got', wanted '$want_b'"
        grep -q 'client_max_body_size 250M;' "$f" && ok "$label / https: upload limit kept" || bad "$label / https: upload limit lost"
        out="$(nginx_t "$f")" && ok "$label / https: nginx -t" || { bad "$label / https: nginx -t"; printf '%s\n' "$out" | sed 's/^/      /'; }
    else bad "$label / https: render failed"; fi
}
#        label       ALLOW                                       OPEN                             http           a (open?)      b
run_case blocked     ""                                          ""                               "deny all;"    "deny all;"    "deny all;"
run_case allowlist   "203.0.113.55, 10.20.0.0/16 2001:db8::/32"  ""                               "allow 203.0.113.55; allow 10.20.0.0/16; allow 2001:db8::/32; deny all;" \
                                                                                                  "allow 203.0.113.55; allow 10.20.0.0/16; allow 2001:db8::/32; deny all;" \
                                                                                                  "allow 203.0.113.55; allow 10.20.0.0/16; allow 2001:db8::/32; deny all;"
run_case everyone    "all"                                       ""                               ""             ""             ""
run_case invalid     "203.0.113.55 bogus;evil 1.2.3"             ""                               "allow 203.0.113.55; deny all;" "allow 203.0.113.55; deny all;" "allow 203.0.113.55; deny all;"
run_case domain_a    ""                                          "a.example.org"                  "deny all;"    ""             "deny all;"
run_case domain_mix  "203.0.113.55"                              "b.example.org, not..a.domain"   "allow 203.0.113.55; deny all;" "allow 203.0.113.55; deny all;" ""
run_case domain_both ""                                          "a.example.org b.example.org"    "deny all;"    ""             ""

echo; echo "Database manager block (ODOO_LIST_DB)"
dbmgr_of() {  # dbmgr_of FILE → how many database manager locations, how many of them refuse
    awk '/^[[:space:]]*location[[:space:]]/ && index($0, "/web/database/") { n++; inb = 1; next }
         inb && /deny all;/ { d++ }
         inb && /^    }/ { inb = 0 }
         END { printf "%d %d", n, d }' "$1"
}
for state in "True:0" ":0" "False:1"; do
    v="${state%%:*}"; want="${state##*:}"
    printf 'NGINX_MAX_UPLOAD=250M\nNGINX_RPC_ALLOW=\nODOO_LIST_DB=%s\n' "$v" > "$T/.env"
    render_http_only_conf >/dev/null; f="$T/out/dbmgr_http.conf"; cp "$NGINX_ACTIVE" "$f"
    [ "$(dbmgr_of "$f")" = "2 $((2 * want))" ] && ok "ODOO_LIST_DB='$v' / http: 2 locations, $((2 * want)) refusing" || bad "ODOO_LIST_DB='$v' / http: $(dbmgr_of "$f")"
    out="$(nginx_t "$f")" && ok "ODOO_LIST_DB='$v' / http: nginx -t" || { bad "ODOO_LIST_DB='$v' / http: nginx -t"; printf '%s\n' "$out" | sed 's/^/      /'; }
    render_active_conf a.example.org b.example.org >/dev/null; f="$T/out/dbmgr_https.conf"; cp "$NGINX_ACTIVE" "$f"
    [ "$(dbmgr_of "$f")" = "4 $((4 * want))" ] && ok "ODOO_LIST_DB='$v' / https: 4 locations, $((4 * want)) refusing" || bad "ODOO_LIST_DB='$v' / https: $(dbmgr_of "$f")"
    out="$(nginx_t "$f")" && ok "ODOO_LIST_DB='$v' / https: nginx -t" || { bad "ODOO_LIST_DB='$v' / https: nginx -t"; printf '%s\n' "$out" | sed 's/^/      /'; }
done

echo; echo "Key exchange: post-quantum, then P-384, then the 256-bit curves, as far as nginx knows how"
nginx_t_img() {  # nginx_t_img IMAGE FILE
    docker run --rm --add-host odoo:127.0.0.1 \
        -v "$2:/etc/nginx/conf.d/default.conf:ro" -v "$T/le:/etc/letsencrypt:ro" "$1" nginx -t 2>&1
}
docker image inspect nginx:1.26-alpine >/dev/null 2>&1 || docker pull -q nginx:1.26-alpine >/dev/null 2>&1
docker image inspect nginx:1.18-alpine >/dev/null 2>&1 || docker pull -q nginx:1.18-alpine >/dev/null 2>&1
pq_ask nginx:1.26-alpine && bad "nginx 1.26 (OpenSSL 3.3) is taken to know X25519MLKEM768" || ok "nginx 1.26 (OpenSSL 3.3) is asked: it does not know the group"
pq_ask nginx:1.18-alpine && bad "nginx 1.18 (OpenSSL 1.1.1) is taken to know X25519MLKEM768" || ok "nginx 1.18 (OpenSSL 1.1.1) is asked: it does not know the group"
[ "$EPHEM_NGINX_PQ" = yes ] && ok "this machine's nginx:alpine is asked: it knows the group" \
    || echo "  (this machine's nginx:alpine does not know the group: docker pull nginx:alpine, then the checks with a current nginx run too)"
pq_ask nginx:1.26-alpine "secp384r1/X25519:prime256v1" && bad "nginx 1.26 is taken to know the grouped list (the slashes)" || ok "nginx 1.26 is asked for a grouped list (slashes): it does not know that either"
pq_ask nginx:1.26-alpine "$TLS_GROUPS_CLASSIC" && ok "nginx 1.26 takes the plain list" || bad "nginx 1.26 refuses the plain list $TLS_GROUPS_CLASSIC"
if [ "$EPHEM_NGINX_PQ" = yes ]; then
    pq_ask nginx:alpine "$TLS_GROUPS_BEST" && ok "this machine's nginx:alpine takes the grouped list" || bad "this machine's nginx:alpine knows the group and refuses $TLS_GROUPS_BEST"
fi
printf 'NGINX_MAX_UPLOAD=250M\nNGINX_RPC_ALLOW=\nNGINX_RPC_OPEN=\n' > "$T/.env"
EPHEM_NGINX_PQ=no render_active_conf a.example.org b.example.org >/dev/null; f="$T/out/groups_classic.conf"; cp "$NGINX_ACTIVE" "$f"
[ "$(grep -c '^ssl_ecdh_curve ' "$f")" -eq 1 ] && grep -qx 'ssl_ecdh_curve secp384r1:X25519:prime256v1;' "$f" \
    && ok "for an nginx that does not know it: a plain list, P-384 first" || bad "for an nginx that does not know it: $(grep '^ssl_ecdh_curve' "$f")"
[ "$(grep -c '^ssl_prefer_server_ciphers ' "$f")" -eq 1 ] && grep -qx 'ssl_prefer_server_ciphers on;' "$f" \
    && ok "the server's order counts (what gives a TLS 1.2 client P-384)" || bad "ssl_prefer_server_ciphers: $(grep '^ssl_prefer_server_ciphers' "$f")"
grep -q '^ssl_ciphers ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:' "$f" \
    && [ "$(grep '^ssl_ciphers ' "$f" | tr ':' '\n' | wc -l)" -eq 6 ] \
    && ok "the same six ciphers, the 256-bit ones first" || bad "ssl_ciphers: $(grep '^ssl_ciphers' "$f")"
is_list() { [ "$(tls_groups_in_conf)" = "$1" ]; }
is_list "secp384r1:X25519:prime256v1" && ok "the list is read back from the config" || bad "tls_groups_in_conf reads '$(tls_groups_in_conf)'"
tls_pq_in_conf && bad "tls_pq_in_conf sees the group in a config without it" || ok "and the config is read as without the group"
out="$(nginx_t_img nginx:1.26-alpine "$f")" && ok "nginx 1.26 loads that config" || { bad "nginx 1.26 refuses the config without the group"; printf '%s\n' "$out" | sed 's/^/      /'; }
EPHEM_NGINX_PQ=yes render_active_conf a.example.org b.example.org >/dev/null; f="$T/out/groups_pq.conf"; cp "$NGINX_ACTIVE" "$f"
[ "$(grep -c '^ssl_ecdh_curve ' "$f")" -eq 1 ] && grep -qx 'ssl_ecdh_curve X25519MLKEM768/secp384r1/X25519:prime256v1;' "$f" \
    && ok "for an nginx that knows it: the group first, then P-384, the 256-bit curves last, in groups" || bad "for an nginx that knows it: $(grep '^ssl_ecdh_curve' "$f")"
tls_pq_in_conf && ok "and the config is read as with the group" || bad "tls_pq_in_conf misses the group"
is_list "X25519MLKEM768/secp384r1/X25519:prime256v1" && ok "the grouped list is read back from the config" || bad "tls_groups_in_conf reads '$(tls_groups_in_conf)'"
out="$(nginx_t_img nginx:1.26-alpine "$f")" && bad "nginx 1.26 loads a config that names the group" \
    || { printf '%s\n' "$out" | grep -q 'SSL_CTX_set1_curves_list' && ok "nginx 1.26 refuses a config that names the group: why nginx is asked first" || { bad "nginx 1.26 refused it for another reason"; printf '%s\n' "$out" | sed 's/^/      /'; }; }
if [ "$EPHEM_NGINX_PQ" = yes ]; then
    out="$(nginx_t "$f")" && ok "the current nginx loads it" || { bad "the current nginx refuses the config with the group"; printf '%s\n' "$out" | sed 's/^/      /'; }
fi
# After nginx was updated: written again only when the line no longer fits.
catch_up() (  # catch_up KNOWS → "again" when the config would be written again, else "kept"
    rerender_active_conf() { echo again; }
    EPHEM_NGINX_PQ="$1" tls_groups_catch_up 2>/dev/null | grep -qx again && echo again || echo kept
)
cp "$T/out/groups_classic.conf" "$NGINX_ACTIVE"
[ "$(catch_up yes)" = again ] && ok "after an update: the old line and an nginx that knows the group, written again" || bad "old line, nginx knows the group: not written again"
[ "$(catch_up no)" = kept ]   && ok "after an update: the old line and an nginx that does not, left alone" || bad "old line, nginx does not know the group: written again"
cp "$T/out/groups_pq.conf" "$NGINX_ACTIVE"
[ "$(catch_up yes)" = kept ]  && ok "after an update: the group there and an nginx that knows it, left alone" || bad "the group there, nginx knows it: written again"
[ "$(catch_up no)" = again ]  && ok "the group there and an nginx that does not know it: written again without it" || bad "the group there, nginx does not know it: left alone"
# A config written before December 2026: its line is an older one whatever
# this nginx knows.
sed 's|^ssl_ecdh_curve .*|ssl_ecdh_curve X25519MLKEM768:X25519:prime256v1:secp384r1;|' "$T/out/groups_pq.conf" > "$NGINX_ACTIVE"
tls_pq_in_conf && ok "a config from before: its plain line is read as with the group" || bad "tls_pq_in_conf misses the group in the older plain line"
[ "$(catch_up yes)" = again ] && ok "a config from before, with the group: written again for the grouped list" || bad "older line with the group, nginx knows the groups: left alone"
[ "$(catch_up no)" = again ]  && ok "the same config and an nginx that does not know the group: written again" || bad "older line with the group, nginx does not know it: left alone"
sed 's|^ssl_ecdh_curve .*|ssl_ecdh_curve X25519:prime256v1:secp384r1;|' "$T/out/groups_classic.conf" > "$NGINX_ACTIVE"
tls_pq_in_conf && bad "tls_pq_in_conf sees the group in the older classic line" || ok "a config from before, without the group: read as without it"
[ "$(catch_up no)" = again ]  && ok "written again for an nginx that does not know the group (P-384 first)" || bad "older classic line, old nginx: left alone"
[ "$(catch_up yes)" = again ] && ok "and for one that does" || bad "older classic line, current nginx: left alone"
cp "$T/out/groups_pq.conf" "$NGINX_ACTIVE"
printf 'SERVER_ACCESS=proxy\nPROXY_DOMAIN=a.example.org\nNGINX_MAX_UPLOAD=250M\n' > "$T/.env"
[ "$(catch_up no)" = kept ]   && ok "behind a proxy on another machine: nothing is written here" || bad "proxy mode: a config was written"
printf 'NGINX_MAX_UPLOAD=250M\nNGINX_RPC_ALLOW=\nNGINX_RPC_OPEN=\n' > "$T/.env"
render_http_only_conf >/dev/null
[ "$(catch_up yes)" = kept ]  && ok "a server without HTTPS: nothing to write" || bad "HTTP-only: a config was written"

echo; echo "A config from before the language prefix fix is told apart"
printf 'NGINX_MAX_UPLOAD=250M\nNGINX_RPC_ALLOW=\nNGINX_RPC_OPEN=\n' > "$T/.env"
render_active_conf a.example.org b.example.org >/dev/null
rpc_block_present && rpc_block_current && ok "a fresh render: RPC block present and current" || bad "a fresh render is not seen as current"
sed -i 's|location ~ ^/(\[^/\]+/)?(xmlrpc\|jsonrpc) {|location ~ ^/(xmlrpc\|jsonrpc) {|' "$NGINX_ACTIVE"
[ "$(grep -Fc 'location ~ ^/(xmlrpc|jsonrpc) {' "$NGINX_ACTIVE")" -eq 2 ] || bad "test setup: could not write the old spelling"
rpc_block_present && ok "the old spelling still counts as an RPC block" || bad "the old spelling is not recognised"
rpc_block_current && bad "the old spelling passes as current" || ok "the old spelling is reported as out of date"
mapfile -t _doms < <(active_domains)
[ "${_doms[*]}" = "a.example.org b.example.org" ] && ok "active_domains: the two HTTPS domains, the port 80 block not counted twice" || bad "active_domains: ${_doms[*]}"
render_active_conf "${_doms[@]}" >/dev/null && rpc_block_current && ok "a re-render brings the current block back" || bad "a re-render left the old block"
grep -Eq '^[[:space:]]*server_name a.example.org b.example.org;' "$NGINX_ACTIVE" && ok "port 80: one redirect server naming both domains" || bad "port 80: no redirect server for the domains"
[ "$(grep -c 'limit_conn conn_limit 200;' "$NGINX_ACTIVE")" -eq 2 ] && ok "live updates: a bound per address in each domain's block" || bad "live updates: bound missing"

echo; echo ".env editing"
printf 'FOO=1\nNGINX_RPC_OPEN=a.example.org b.example.org\nBAR=2\n' > "$T/.env"
rpc_forget_domains b.example.org && [ "$(grep -c . "$T/.env")" -eq 3 ] && [ "$(rpc_open_domains)" = "a.example.org" ] \
    && ok "rpc_forget_domains drops one, keeps the rest and the other keys" || bad "rpc_forget_domains: $(cat "$T/.env" | xargs)"
rpc_forget_domains c.example.org && bad "rpc_forget_domains claims a change for an unlisted domain" || ok "rpc_forget_domains: unlisted domain is a no-op"
printf 'FOO=1\n' > "$T/.env"
env_write_key NGINX_RPC_OPEN "x.example.org" && [ "$(grep -c . "$T/.env")" -eq 2 ] && [ "$(rpc_open_domains)" = "x.example.org" ] \
    && ok "env_write_key appends a missing key" || bad "env_write_key append: $(cat "$T/.env" | xargs)"

echo; echo "Inode kept across renders (a docker single-file bind mount follows the inode)"
printf 'NGINX_MAX_UPLOAD=250M\nNGINX_RPC_ALLOW=\nNGINX_RPC_OPEN=\n' > "$T/.env"
render_http_only_conf >/dev/null; ino=$(stat -c %i "$NGINX_ACTIVE")
render_http_only_conf >/dev/null; [ "$(stat -c %i "$NGINX_ACTIVE")" = "$ino" ] && ok "render_http_only_conf writes in place" || bad "render_http_only_conf replaced the inode"
render_active_conf a.example.org b.example.org >/dev/null; [ "$(stat -c %i "$NGINX_ACTIVE")" = "$ino" ] && ok "render_active_conf writes in place" || bad "render_active_conf replaced the inode"

echo; echo "nginx_apply against a real container"
# dc() stands in for docker compose: one throwaway nginx container mounting
# the rendered file exactly the way docker-compose.yml does.
CT="ephem-apply-test-$$"
render_http_only_conf >/dev/null
docker run -d --name "$CT" --add-host odoo:127.0.0.1 -v "$NGINX_ACTIVE:/etc/nginx/conf.d/default.conf:ro" nginx:alpine >/dev/null
trap 'docker rm -f "$CT" >/dev/null 2>&1; rm -rf "$T"' EXIT
sleep 1
dc() {
    case "$*" in
        "ps -aq nginx")   docker ps -aq -f "name=^${CT}\$" ;;
        "exec -T nginx "*) shift 3; docker exec -i "$CT" "$@" ;;
        "run --rm --no-deps -T --entrypoint nginx nginx -t")
            docker run --rm --add-host odoo:127.0.0.1 -v "$NGINX_ACTIVE:/etc/nginx/conf.d/default.conf:ro" nginx:alpine nginx -t ;;
        "restart nginx")  docker restart "$CT" >/dev/null ;;
        "up -d nginx")    docker start "$CT" >/dev/null ;;
        *) echo "unexpected: dc $*" >&2; return 1 ;;
    esac
}
in_sync() { nginx_sees_host_conf; }
inside_has() { docker exec -i "$CT" grep -c "$1" /etc/nginx/conf.d/default.conf 2>/dev/null; }

# a) written in place: reload is enough
printf 'NGINX_MAX_UPLOAD=250M\nNGINX_RPC_ALLOW=all\n' > "$T/.env"; render_http_only_conf >/dev/null
out=$(nginx_apply); printf '%s\n' "$out" | grep -q 'reloaded' && in_sync && [ "$(inside_has 'deny all')" = 0 ] \
    && ok "in-place write: reloaded, container serves the new config" || { bad "in-place write"; printf '%s\n' "$out"; }
# The key exchange question in the running container: the answer the image
# gave, nothing left in /tmp, nginx untouched.
EPHEM_NGINX_PQ="" nginx_knows_pq && got=yes || got=no
[ "$got" = "$EPHEM_NGINX_PQ" ] && ok "key exchange group, asked in the running container: $got, as through the image" || bad "running container says $got, the image $EPHEM_NGINX_PQ"
[ -z "$(docker exec -i "$CT" sh -c 'ls /tmp/ephem-pq* 2>/dev/null')" ] && [ "$(docker inspect -f '{{.State.Status}}' "$CT")" = running ] && in_sync \
    && ok "the question leaves no file behind, and nginx as it was" || bad "the question left something behind in the container"
# b) replaced file (mv): the container is stale, nginx_apply must restart
printf 'NGINX_MAX_UPLOAD=250M\nNGINX_RPC_ALLOW=\n' > "$T/.env"
NGINX_ACTIVE="$T/out/staged.conf" render_http_only_conf >/dev/null; mv "$T/out/staged.conf" "$NGINX_ACTIVE"
in_sync && bad "stale detection: container should NOT see a renamed file" || ok "stale detection: renamed file not visible in the container"
out=$(nginx_apply); printf '%s\n' "$out" | grep -q 'restarted' && in_sync && [ "$(inside_has 'deny all')" = 1 ] \
    && ok "renamed file: restarted, container serves the new config" || { bad "renamed file"; printf '%s\n' "$out"; }
# c) broken config written in place: rejected, rolled back, still running
cp "$NGINX_ACTIVE" "$NGINX_ACTIVE.bak"; echo "this is not nginx;" >> "$NGINX_ACTIVE"
out=$(nginx_apply) && bad "broken in-place config was accepted" \
    || { printf '%s\n' "$out" | grep -q 'Rolled back' && in_sync && ! grep -q 'this is not nginx' "$NGINX_ACTIVE" && [ "$(docker inspect -f '{{.State.Status}}' "$CT")" = running ] \
         && ok "broken in-place config: rejected, rolled back, nginx still up" || { bad "broken in-place config"; printf '%s\n' "$out"; }; }
# d) broken config via rename: tested in a fresh container, rolled back, never loaded
cp "$NGINX_ACTIVE" "$NGINX_ACTIVE.bak"; { cat "$NGINX_ACTIVE"; echo "nor is this;"; } > "$T/out/broken.conf"; mv "$T/out/broken.conf" "$NGINX_ACTIVE"
out=$(nginx_apply) && bad "broken renamed config was accepted" \
    || { printf '%s\n' "$out" | grep -q 'never loaded' && ! grep -q 'nor is this' "$NGINX_ACTIVE" && [ "$(docker inspect -f '{{.State.Status}}' "$CT")" = running ] \
         && ok "broken renamed config: rejected in a fresh container, rolled back, nginx still up" || { bad "broken renamed config"; printf '%s\n' "$out"; }; }
docker rm -f "$CT" >/dev/null 2>&1
unset -f dc

echo; echo "What a client sees of the rendered HTTPS config (real nginx, self-signed certificates)"
printf 'NGINX_MAX_UPLOAD=250M\nNGINX_RPC_ALLOW=\nNGINX_RPC_OPEN=\n' > "$T/.env"
render_active_conf a.example.org b.example.org >/dev/null
# A stand-in for Odoo on 127.0.0.1:8069 (the --add-host below): answers with a
# session cookie and one the web client reads, so the cookie flags can be seen,
# and with the security headers Odoo sends itself: X-Frame-Options and a
# frame-ancestors policy on pages, default-src 'none' on files, none on /api/.
cat > "$T/out/fake-odoo.conf" <<'FAKE'
server {
    listen 127.0.0.1:8069;
    location / {
        add_header Set-Cookie "session_id=abc; Path=/";
        add_header Set-Cookie "cids=1; Path=/";
        add_header X-Content-Type-Options nosniff;
        add_header X-Frame-Options SAMEORIGIN;
        add_header Content-Security-Policy "frame-ancestors 'self'";
        return 200 "odoo";
    }
    location /web/content/ {
        add_header X-Content-Type-Options nosniff;
        add_header Content-Security-Policy "default-src 'none'";
        return 200 "file";
    }
    location /api/ { return 200 "api"; }
    location ~ /static/ { return 200 "static"; }
}
FAKE
TC="ephem-tls-test-$$"
trap 'docker rm -f "$TC" >/dev/null 2>&1; rm -rf "$T"' EXIT
if docker run -d --name "$TC" --add-host odoo:127.0.0.1 -p 127.0.0.1::443 -p 127.0.0.1::80 \
       -v "$NGINX_ACTIVE:/etc/nginx/conf.d/default.conf:ro" \
       -v "$T/out/fake-odoo.conf:/etc/nginx/conf.d/fake-odoo.conf:ro" \
       -v "$T/le:/etc/letsencrypt:ro" nginx:alpine >/dev/null 2>&1; then
    sleep 2
    P="$(docker port "$TC" 443/tcp | head -1 | sed 's/.*://')"
    A="--resolve a.example.org:$P:127.0.0.1"
    hdrs="$(curl -sk -D - -o /dev/null $A "https://a.example.org:$P/web/login" 2>&1)"
    for h in 'strict-transport-security' 'x-frame-options' 'x-content-type-options' 'referrer-policy' \
             'content-security-policy: frame-ancestors' 'permissions-policy' 'x-permitted-cross-domain-policies'; do
        printf '%s\n' "$hdrs" | grep -qi "^$h" && ok "header sent: $h" || bad "header missing: $h"
    done
    for h in x-content-type-options x-frame-options content-security-policy; do
        n="$(printf '%s\n' "$hdrs" | grep -ci "^$h")"
        [ "$n" -eq 1 ] && ok "$h sent once on a page Odoo sends it on too" || bad "$h sent $n times on a page"
    done
    fh="$(curl -sk -D - -o /dev/null $A "https://a.example.org:$P/web/content/1" 2>&1 | grep -i '^content-security-policy' | tr -d '\r')"
    [ "$fh" = "content-security-policy: default-src 'none'" ] \
        && ok "a file keeps Odoo's own policy (default-src 'none'), alone" || bad "file CSP: $fh"
    fh="$(curl -sk -D - -o /dev/null $A "https://a.example.org:$P/api/x" 2>&1)"
    printf '%s\n' "$fh" | grep -qi "^content-security-policy: frame-ancestors 'self'" \
        && ok "an answer without a policy of its own gets frame-ancestors" || bad "no CSP added where Odoo sent none"
    # 100 requests as fast as one client can: the general zone (30 r/s, burst
    # 60) refuses some on an ordinary URL, none on static files and bundles.
    burst() { local i c=0; for i in $(seq 1 100); do [ "$(curl -sk -o /dev/null -w '%{http_code}' $A "https://a.example.org:$P$1")" = 429 ] && c=$((c + 1)); done; echo "$c"; }
    n="$(burst /web/static/x.js)"; [ "$n" -eq 0 ] && ok "web static files: no 429 in a burst of 100" || bad "web static files: $n of 100 refused"
    n="$(burst /eoc_base/static/src/x.png)"; [ "$n" -eq 0 ] && ok "module static files: no 429 in a burst of 100" || bad "module static files: $n of 100 refused"
    n="$(burst /web/assets/1/abc/web.assets_web.min.js)"; [ "$n" -eq 0 ] && ok "asset bundles: no 429 in a burst of 100" || bad "asset bundles: $n of 100 refused"
    sleep 3
    n="$(burst /odoo/action-1)"; [ "$n" -gt 0 ] && ok "an ordinary URL is still rate limited ($n of 100 refused)" || bad "an ordinary URL is no longer rate limited"
    printf '%s\n' "$hdrs" | grep -i '^server:' | grep -qE '^[Ss]erver: nginx\s*$' && ok "Server header carries no version" || bad "Server header: $(printf '%s\n' "$hdrs" | grep -i '^server:')"
    printf '%s\n' "$hdrs" | grep -i '^set-cookie: session_id' | grep -qi 'secure' \
        && printf '%s\n' "$hdrs" | grep -i '^set-cookie: session_id' | grep -qi 'httponly' \
        && ok "session_id cookie is Secure and HttpOnly" || bad "session_id cookie flags: $(printf '%s\n' "$hdrs" | grep -i '^set-cookie: session_id')"
    printf '%s\n' "$hdrs" | grep -i '^set-cookie: cids' | grep -qi 'httponly' \
        && bad "cids cookie was made HttpOnly (the web client reads it)" || ok "other cookies stay readable by the web client (not HttpOnly)"
    printf '%s\n' "$hdrs" | grep -i '^set-cookie: session_id' | grep -qi 'samesite=lax' \
        && ok "session_id cookie is SameSite=Lax" || bad "session_id cookie has no SameSite: $(printf '%s\n' "$hdrs" | grep -i '^set-cookie: session_id')"
    ck="$(printf '%s\n' "$hdrs" | grep -i '^set-cookie: cids')"
    printf '%s\n' "$ck" | grep -qi 'secure' && printf '%s\n' "$ck" | grep -qi 'samesite=lax' \
        && ok "every other cookie is Secure and SameSite=Lax" || bad "cids cookie flags: $ck"
    # Odoo answers every route under a language code as well (/en/xmlrpc/2/common)
    # wherever the portal or website app is installed: the block, the closed
    # database manager and the hidden page hold there too.
    code_of() { curl -sk -o /dev/null -w '%{http_code}' $A "$@"; }
    for u in /xmlrpc/2/common /en/xmlrpc/2/common /fr_BE/xmlrpc/2/object /jsonrpc /ar/jsonrpc /en/jsonrpc/; do
        c="$(code_of -X POST "https://a.example.org:$P$u")"
        [ "$c" = 403 ] && ok "RPC refused: POST $u" || bad "RPC: POST $u answered $c"
    done
    # (429 is the general rate limit, used up by the bursts above: still passed on.)
    for u in /odoo/action-1 /en/odoo /web/dataset/call_kw/res.partner/read /en/contactus; do
        c="$(code_of "https://a.example.org:$P$u")"
        { [ "$c" = 200 ] || [ "$c" = 429 ]; } && ok "not caught by the RPC pattern: $u" || bad "$u answered $c"
    done
    for u in /website/info /en/website/info /fr/website/info; do
        c="$(code_of "https://a.example.org:$P$u")"
        [ "$c" = 404 ] && ok "hidden: $u" || bad "$u answered $c"
    done
    c="$(code_of "https://a.example.org:$P/website/information")"
    { [ "$c" = 200 ] || [ "$c" = 429 ]; } && ok "a page that only starts like it is served: /website/information" || bad "/website/information answered $c"
    # Database manager open (ODOO_LIST_DB unset here): passed on, throttled,
    # and throttled under a language code too (10 a minute, burst 10).
    c="$(code_of "https://a.example.org:$P/web/database/manager")"
    [ "$c" = 200 ] && ok "database manager open: passed on to Odoo" || bad "database manager open: answered $c"
    n=0; for i in $(seq 1 30); do [ "$(code_of -X POST "https://a.example.org:$P/en/web/database/backup")" = 429 ] && n=$((n + 1)); done
    [ "$n" -ge 10 ] && ok "database manager under a language code: throttled ($n of 30 refused)" || bad "database manager under a language code: only $n of 30 refused"
    # Port 80: on to HTTPS for our own names, nothing for any other.
    P80="$(docker port "$TC" 80/tcp | head -1 | sed 's/.*://')"
    loc="$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' --resolve "a.example.org:$P80:127.0.0.1" "http://a.example.org:$P80/web/login?x=1")"
    [ "$loc" = "301 https://a.example.org/web/login?x=1" ] && ok "port 80, our domain: 301 to the same name over HTTPS" || bad "port 80, our domain: $loc"
    c="$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: evil.example.com' "http://127.0.0.1:$P80/x")"
    [ "$c" = 000 ] && ok "port 80, a name that is not ours: no answer, no redirect to it" || bad "port 80, forged Host: HTTP $c"
    c="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$P80/")"
    [ "$c" = 000 ] && ok "port 80, by IP address: no answer" || bad "port 80, by IP: HTTP $c"
    c="$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: new.example.net' "http://127.0.0.1:$P80/.well-known/acme-challenge/token")"
    [ "$c" = 404 ] && ok "port 80, a domain being added: the ACME challenge path still answers" || bad "port 80, ACME path for a new domain: HTTP $c"
    # A Host that is not one of ours, on a connection made for a real domain.
    # HTTP/2: nginx answers 421 itself. HTTP/1.1: the catch-all drops it (444).
    # Either way Odoo never sees the forged name.
    code="$(curl -sk -o /dev/null -w '%{http_code}' $A -H 'Host: evil.example.com' "https://a.example.org:$P/")"
    [ "$code" = 421 ] && ok "forged Host header over HTTP/2: 421, not passed on" || bad "forged Host header over HTTP/2: HTTP $code, wanted 421"
    code="$(curl -sk --http1.1 -o /dev/null -w '%{http_code}' $A -H 'Host: evil.example.com' "https://a.example.org:$P/")"
    [ "$code" = 000 ] && ok "forged Host header over HTTP/1.1: connection dropped (444), not passed on" || bad "forged Host header over HTTP/1.1: HTTP $code, wanted no answer"
    out="$(openssl s_client -connect "127.0.0.1:$P" -servername unknown.example.net </dev/null 2>&1)"
    printf '%s\n' "$out" | grep -q 'BEGIN CERTIFICATE' && bad "unknown name was given a certificate" || ok "unknown server name: handshake refused, no certificate shown"
    out="$(openssl s_client -connect "127.0.0.1:$P" -noservername </dev/null 2>&1)"
    printf '%s\n' "$out" | grep -q 'BEGIN CERTIFICATE' && bad "a request by IP address was given a certificate" || ok "no server name (browsing by IP): handshake refused, no certificate shown"
    out="$(openssl s_client -connect "127.0.0.1:$P" -servername a.example.org -tls1_2 -cipher 'ECDHE-RSA-AES256-GCM-SHA384' </dev/null 2>&1)"
    printf '%s\n' "$out" | grep -q 'Cipher is ECDHE-RSA-AES256-GCM-SHA384' && ok "TLS 1.2 with ECDHE + AES-GCM: accepted" || bad "TLS 1.2 ECDHE-GCM was refused"
    out="$(openssl s_client -connect "127.0.0.1:$P" -servername a.example.org -tls1_3 </dev/null 2>&1)"
    printf '%s\n' "$out" | grep -q 'TLSv1.3' && ok "TLS 1.3: accepted" || bad "TLS 1.3 was refused"
    out="$(openssl s_client -connect "127.0.0.1:$P" -servername a.example.org -tls1_2 -cipher 'AES256-SHA:AES256-GCM-SHA384@SECLEVEL=0' </dev/null 2>&1)"
    printf '%s\n' "$out" | grep -q 'BEGIN CERTIFICATE' && bad "a CBC / non forward-secret suite was accepted" || ok "CBC and non forward-secret suites: refused"
    # Key exchange. A current client is the curl of the nginx image itself
    # (OpenSSL 3.5 or later there, when nginx knows the group). An older
    # browser is a client that offers one classic group and nothing else.
    if [ "$EPHEM_NGINX_PQ" = yes ]; then
        got="$(docker exec -i "$TC" curl -skv -o /dev/null --resolve a.example.org:443:127.0.0.1 https://a.example.org/web/login 2>&1 | grep -i 'SSL connection using' | tr -d '\r')"
        printf '%s' "$got" | grep -q 'TLSv1.3.*X25519MLKEM768' && ok "a current client: the post-quantum key exchange (X25519MLKEM768)" || bad "a current client was given: $got"
        c="$(docker exec -i "$TC" curl -sk -o /dev/null -w '%{http_code}' --resolve a.example.org:443:127.0.0.1 https://a.example.org/web/login 2>/dev/null)"
        [ "$c" = 200 ] && ok "and the page comes through it (200)" || bad "over the post-quantum key exchange /web/login answered $c"
    fi
    out="$(openssl s_client -connect "127.0.0.1:$P" -servername a.example.org -groups X25519 </dev/null 2>&1)"
    printf '%s\n' "$out" | grep -q 'BEGIN CERTIFICATE' && printf '%s\n' "$out" | grep -Eq '(Server|Peer) Temp Key: X25519,' \
        && ok "a client that offers X25519 only (an older browser): connects as before" || bad "a client that offers X25519 only was refused"
    out="$(openssl s_client -connect "127.0.0.1:$P" -servername a.example.org -groups prime256v1 </dev/null 2>&1)"
    printf '%s\n' "$out" | grep -q 'BEGIN CERTIFICATE' && ok "a client that offers P-256 only: connects as before" || bad "a client that offers P-256 only was refused"
    # P-384 before the 256-bit curves. This client asks for X25519 first and
    # knows P-384 too, as nearly every client without the post-quantum group
    # does. TLS 1.3: only the grouped list of OpenSSL 3.5 makes nginx ask it
    # again. TLS 1.2: the server's order does, on any nginx.
    P384='(Server|Peer) Temp Key: ECDH, (secp384r1|P-384)'
    if [ "$EPHEM_NGINX_PQ" = yes ]; then
        out="$(openssl s_client -connect "127.0.0.1:$P" -servername a.example.org -tls1_3 -groups X25519:secp384r1 </dev/null 2>&1)"
        printf '%s\n' "$out" | grep -q 'BEGIN CERTIFICATE' && printf '%s\n' "$out" | grep -Eq "$P384" \
            && ok "TLS 1.3, a client that asks for X25519 first and knows P-384: given P-384" || bad "TLS 1.3, X25519 then P-384 offered: $(printf '%s\n' "$out" | grep -E 'Temp Key' | xargs)"
        out="$(openssl s_client -connect "127.0.0.1:$P" -servername a.example.org -tls1_3 -groups prime256v1:secp384r1 </dev/null 2>&1)"
        printf '%s\n' "$out" | grep -q 'BEGIN CERTIFICATE' && printf '%s\n' "$out" | grep -Eq "$P384" \
            && ok "TLS 1.3, a client that asks for P-256 first and knows P-384: given P-384" || bad "TLS 1.3, P-256 then P-384 offered: $(printf '%s\n' "$out" | grep -E 'Temp Key' | xargs)"
    fi
    out="$(openssl s_client -connect "127.0.0.1:$P" -servername a.example.org -tls1_2 </dev/null 2>&1)"
    printf '%s\n' "$out" | grep -q 'BEGIN CERTIFICATE' && printf '%s\n' "$out" | grep -Eq "$P384" \
        && ok "TLS 1.2, a client that knows P-384: given P-384" || bad "TLS 1.2 client: $(printf '%s\n' "$out" | grep -E 'Temp Key' | xargs)"
    out="$(openssl s_client -connect "127.0.0.1:$P" -servername a.example.org -tls1_2 -curves X25519 </dev/null 2>&1)"
    printf '%s\n' "$out" | grep -q 'BEGIN CERTIFICATE' && printf '%s\n' "$out" | grep -Eq '(Server|Peer) Temp Key: X25519,' \
        && ok "TLS 1.2, a client that knows X25519 only: still connects" || bad "TLS 1.2, X25519 only: refused"
    # Database manager closed (ODOO_LIST_DB=False): refused by nginx itself.
    printf 'NGINX_MAX_UPLOAD=250M\nNGINX_RPC_ALLOW=\nNGINX_RPC_OPEN=\nODOO_LIST_DB=False\n' > "$T/.env"
    render_active_conf a.example.org b.example.org >/dev/null
    docker exec "$TC" nginx -s reload >/dev/null 2>&1; sleep 1
    for u in /web/database/manager /web/database/selector /en/web/database/manager /fr/web/database/backup /web/database/x/static/y; do
        c="$(code_of "https://a.example.org:$P$u")"
        { [ "$c" = 403 ] || [ "$c" = 429 ]; } && ok "database manager closed: $u refused ($c)" || bad "database manager closed: $u answered $c"
    done
    c="$(code_of "https://a.example.org:$P/web/login")"
    [ "$c" = 200 ] && ok "database manager closed: the rest of the site answers" || bad "database manager closed: /web/login answered $c"
    docker rm -f "$TC" >/dev/null 2>&1
else
    bad "could not start the nginx container for the client checks"
fi

echo; echo "Proxy mode: the config for the nginx on another machine (render_proxy_conf)"
PD=ephem.example.org
mkdir -p "$T/le/live/$PD"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$PD" \
    -keyout "$T/le/live/$PD/privkey.pem" -out "$T/le/live/$PD/fullchain.pem" >/dev/null 2>&1
chmod -R a+rX "$T/le"
PF="$(proxy_conf_path "$PD")"
nginx_t_proxy() {  # nginx_t_proxy IMAGE FILE
    docker run --rm -v "$2:/etc/nginx/conf.d/default.conf:ro" -v "$T/le:/etc/letsencrypt:ro" \
        "$1" sh -c 'mkdir -p /var/cache/nginx/ephem_ephem_example_org; nginx -t' 2>&1
}
docker image inspect nginx:1.18-alpine >/dev/null 2>&1 || docker pull -q nginx:1.18-alpine >/dev/null 2>&1
proxy_case() {  # proxy_case LABEL ALLOW OPEN WANT
    local label="$1" f got
    printf 'PROXY_DOMAIN=%s\nPROXY_BIND_HOST=10.20.30.40\nNGINX_MAX_UPLOAD=250M\nNGINX_RPC_ALLOW=%s\nNGINX_RPC_OPEN=%s\n' "$PD" "$2" "$3" > "$T/.env"
    rm -f "$PF"
    if render_proxy_conf >/dev/null 2>&1 && [ -f "$PF" ]; then
        f="$T/out/proxy_${label}.conf"; cp "$PF" "$f"
        got="$(block_of "$f" "$PD")"
        [ "$got" = "$4" ] && ok "proxy $label: RPC '$4'" || bad "proxy $label: RPC '$got', wanted '$4'"
        grep -q 'client_max_body_size 250M;' "$f" && ok "proxy $label: upload limit kept" || bad "proxy $label: upload limit lost"
        grep -q 'server 10.20.30.40:8069;' "$f" && grep -q 'server 10.20.30.40:8072;' "$f" \
            && ok "proxy $label: upstreams on PROXY_BIND_HOST, 8069 and 8072" || bad "proxy $label: upstreams wrong"
        grep -Eq 'odoo-backend|zone=ephem_limit|@[A-Z]+@' "$f" \
            && bad "proxy $label: a name of this stack's nginx or a placeholder left in" || ok "proxy $label: only its own prefixed names"
        out="$(nginx_t_proxy nginx:alpine "$f")" && ok "proxy $label: nginx -t (current)" || { bad "proxy $label: nginx -t (current)"; printf '%s\n' "$out" | sed 's/^/      /'; }
        out="$(nginx_t_proxy nginx:1.18-alpine "$f")" && ok "proxy $label: nginx -t (1.18, Ubuntu 20.04)" || { bad "proxy $label: nginx -t (1.18)"; printf '%s\n' "$out" | sed 's/^/      /'; }
    else bad "proxy $label: render failed"; fi
}
proxy_case blocked   ""                          ""    "deny all;"
proxy_case allowlist "203.0.113.55 10.20.0.0/16" ""    "allow 203.0.113.55; allow 10.20.0.0/16; deny all;"
proxy_case everyone  "all"                       ""    ""
proxy_case open      ""                          "$PD" ""
for bad_env in "PROXY_DOMAIN=" "PROXY_DOMAIN=not_a_domain" "PROXY_BIND_HOST=" "PROXY_BIND_HOST=0.0.0.0" "PROXY_BIND_HOST=10.0.0.1;evil" "PROXY_BIND_HOST=10.0.0.0/8"; do
    # the other key valid, this one broken
    key="${bad_env%%=*}"
    { [ "$key" = PROXY_DOMAIN ] || echo "PROXY_DOMAIN=$PD"
      [ "$key" = PROXY_BIND_HOST ] || echo "PROXY_BIND_HOST=10.20.30.40"
      echo "$bad_env"; } > "$T/.env"
    rm -f "$PF"
    render_proxy_conf >/dev/null 2>&1 && bad "proxy refuses $bad_env: rendered anyway" \
        || { [ -f "$PF" ] && bad "proxy refuses $bad_env: but wrote a file" || ok "proxy refuses $bad_env, writes nothing"; }
done

echo; echo "What a client and Odoo see through the proxy config (real nginx)"
printf 'PROXY_DOMAIN=%s\nPROXY_BIND_HOST=127.0.0.1\nNGINX_MAX_UPLOAD=250M\nNGINX_RPC_ALLOW=\nNGINX_RPC_OPEN=\n' "$PD" > "$T/.env"
render_proxy_conf >/dev/null
# Odoo stand-in on 127.0.0.1:8069 and :8072. /echo shows what reached Odoo.
cat > "$T/out/fake-odoo-proxy.conf" <<'FAKE'
server {
    listen 127.0.0.1:8069;
    location / {
        add_header Set-Cookie "session_id=abc; Path=/; HttpOnly";
        add_header Set-Cookie "cids=1; Path=/";
        add_header X-Frame-Options SAMEORIGIN;
        add_header Content-Security-Policy "frame-ancestors 'self'";
        return 200 "odoo";
    }
    location /echo { add_header X-Seen "$http_x_forwarded_host|$http_x_forwarded_proto|$http_x_forwarded_for|$host"; return 200 "echo"; }
    location ~ /static/ { return 200 "static"; }
    location /web/image/ { return 200 "image"; }
}
server {
    listen 127.0.0.1:8072;
    location /websocket { return 200 "gevent"; }
}
FAKE
PC="ephem-proxy-test-$$"
trap 'docker rm -f "$PC" >/dev/null 2>&1; rm -rf "$T"' EXIT
if docker run -d --name "$PC" -p 127.0.0.1::443 \
       -v "$PF:/etc/nginx/conf.d/default.conf:ro" \
       -v "$T/out/fake-odoo-proxy.conf:/etc/nginx/conf.d/fake-odoo.conf:ro" \
       -v "$T/le:/etc/letsencrypt:ro" nginx:alpine \
       sh -c 'mkdir -p /var/cache/nginx/ephem_ephem_example_org && chown nginx /var/cache/nginx/ephem_ephem_example_org && exec nginx -g "daemon off;"' >/dev/null 2>&1; then
    sleep 2
    P="$(docker port "$PC" 443/tcp | head -1 | sed 's/.*://')"
    A="--resolve $PD:$P:127.0.0.1"; B="https://$PD:$P"
    code() { curl -sk -o /dev/null -w '%{http_code}' $A "$@"; }
    hdrs="$(curl -sk -D - -o /dev/null $A "$B/web/login")"
    for h in strict-transport-security x-frame-options x-content-type-options referrer-policy content-security-policy permissions-policy; do
        n="$(printf '%s\n' "$hdrs" | grep -ci "^$h")"
        [ "$n" -eq 1 ] && ok "proxy: $h sent once" || bad "proxy: $h sent $n times"
    done
    printf '%s\n' "$hdrs" | grep -i '^set-cookie: session_id' | grep -qi 'secure' && ok "proxy: session_id cookie made Secure" || bad "proxy: session_id cookie not Secure"
    printf '%s\n' "$hdrs" | grep -i '^set-cookie: cids' | grep -qi 'httponly' && bad "proxy: cids made HttpOnly" || ok "proxy: cids stays readable by the web client"
    [ "$(code "$B/xmlrpc/2/common")" = 403 ] && ok "proxy: /xmlrpc refused (403)" || bad "proxy: /xmlrpc answered $(code "$B/xmlrpc/2/common")"
    [ "$(code "$B/web/database/manager")" = 403 ] && ok "proxy: database manager refused (403)" || bad "proxy: database manager answered"
    [ "$(code "$B/web/database/x/static/y")" = 403 ] && ok "proxy: no static location takes a database manager URL" || bad "proxy: /web/database/x/static/y got through"
    [ "$(code "$B/website/info")" = 404 ] && ok "proxy: /website/info hidden (404)" || bad "proxy: /website/info answered"
    [ "$(code -X POST "$B/en/xmlrpc/2/common")" = 403 ] && ok "proxy: /en/xmlrpc refused under a language code (403)" || bad "proxy: /en/xmlrpc/2/common answered $(code -X POST "$B/en/xmlrpc/2/common")"
    [ "$(code -X POST "$B/fr/jsonrpc")" = 403 ] && ok "proxy: /fr/jsonrpc refused under a language code (403)" || bad "proxy: /fr/jsonrpc answered"
    [ "$(code "$B/en/web/database/manager")" = 403 ] && ok "proxy: database manager refused under a language code (403)" || bad "proxy: /en/web/database/manager answered $(code "$B/en/web/database/manager")"
    [ "$(code "$B/en/website/info")" = 404 ] && ok "proxy: /en/website/info hidden (404)" || bad "proxy: /en/website/info answered"
    printf '%s\n' "$hdrs" | grep -i '^set-cookie: session_id' | grep -qi 'samesite=lax' && ok "proxy: session_id cookie made SameSite=Lax" || bad "proxy: session_id cookie has no SameSite"
    grep -q 'limit_conn ephem_ephem_example_org_conn 200;' "$PF" && ok "proxy: live updates bounded per address" || bad "proxy: no bound on live update connections"
    [ "$(curl -sk $A "$B/websocket")" = gevent ] && ok "proxy: /websocket goes to port 8072" || bad "proxy: /websocket not routed to 8072"
    seen="$(curl -sk -D - -o /dev/null $A -H 'X-Forwarded-For: 6.6.6.6' -H 'X-Forwarded-Host: evil.example.com' "$B/echo" | grep -i '^x-seen' | tr -d '\r' | cut -d' ' -f2-)"
    case "$seen" in
        "$PD|https|"*"|$PD") [[ "$seen" != *6.6.6.6* ]] \
            && ok "proxy: Odoo gets the domain, https and the real client address only ($seen)" \
            || bad "proxy: a forged X-Forwarded-For reached Odoo ($seen)" ;;
        *) bad "proxy: Odoo saw '$seen'" ;;
    esac
    hit() { docker exec "$PC" sh -c "grep -c '\"GET $1 .*ucs=HIT' /var/log/nginx/$PD.access.log" 2>/dev/null || true; }
    code "$B/eoc_base/static/x.png" >/dev/null; code "$B/eoc_base/static/x.png" >/dev/null
    [ "$(hit /eoc_base/static/x.png)" -ge 1 ] && ok "proxy: module static file served from the cache the second time" || bad "proxy: static file never cached"
    code "$B/web/image/res.partner/1/avatar_128" >/dev/null; code "$B/web/image/res.partner/1/avatar_128" >/dev/null
    [ "$(hit /web/image/res.partner/1/avatar_128)" -eq 0 ] && ok "proxy: /web/image never cached" || bad "proxy: /web/image came from the cache"
    n=0; for i in $(seq 1 25); do [ "$(code -X POST -d 'login=x' "$B/web/login")" = 429 ] && n=$((n + 1)); done
    [ "$n" -ge 1 ] && ok "proxy: login POSTs throttled ($n of 25 refused)" || bad "proxy: login POSTs not throttled"
    # With the website app Odoo answers /fr/web/login as well: same throttle.
    n=0; for i in $(seq 1 25); do [ "$(code -X POST -d 'login=x' "$B/fr/web/login")" = 429 ] && n=$((n + 1)); done
    [ "$n" -ge 1 ] && ok "proxy: login POSTs under a language prefix throttled too ($n of 25 refused)" || bad "proxy: /fr/web/login goes round the login throttle"
    docker rm -f "$PC" >/dev/null 2>&1
else
    bad "could not start the nginx container for the proxy checks"
fi

echo; echo "Forwarded sites of other servers (NGINX_FORWARDS)"
for u in http://10.0.0.19:9000 https://169.10.10.19:4000 http://10.0.0.19; do
    valid_forward_url "$u" && ok "accepts $u" || bad "rejects $u"
done
for u in http://openhim.local:9000 http://10.0.0.19:9000/api ftp://10.0.0.19:21 http://10.0.0.19:0 http://10.0.0.19:70000 "http://10.0.0.19:9000;" 10.0.0.19:9000 ""; do
    valid_forward_url "$u" && bad "accepts '$u'" || ok "rejects '$u'"
done
mkdir -p "$T/le/live/f.example.org"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=f.example.org" \
    -keyout "$T/le/live/f.example.org/privkey.pem" -out "$T/le/live/f.example.org/fullchain.pem" >/dev/null 2>&1
chmod -R a+rX "$T/le"
certs_refresh() { EPHEM_CERTS_TABLE=$'a.example.org\ta.example.org\tx\nb.example.org\tb.example.org\tx\nf.example.org\tf.example.org\tx'; }
certs_refresh
printf 'NGINX_MAX_UPLOAD=250M\nNGINX_RPC_ALLOW=\nNGINX_RPC_OPEN=\nNGINX_FORWARDS=f.example.org=http://10.0.0.19:9000\n' > "$T/.env"
f="$T/out/forwards.conf"
if render_active_conf a.example.org b.example.org >/dev/null; then
    cp "$NGINX_ACTIVE" "$f"
    out="$(nginx_t "$f")" && ok "with a forwarded site: nginx -t" || { bad "with a forwarded site: nginx -t"; printf '%s\n' "$out" | sed 's/^/      /'; }
    [ "$(active_domains | xargs)" = "a.example.org b.example.org" ] && ok "active_domains leaves the forwarded site out" || bad "active_domains: $(active_domains | xargs)"
    [ "$(forwards_live | xargs)" = "f.example.org" ] && ok "forwards_live reads it back" || bad "forwards_live: $(forwards_live | xargs)"
    grep -q 'proxy_pass http://10.0.0.19:9000;' "$f" && ok "passed on to the other machine" || bad "no proxy_pass to 10.0.0.19:9000"
    grep -q 'ssl_certificate     /etc/letsencrypt/live/f.example.org/fullchain.pem;' "$f" && ok "with its own certificate" || bad "its certificate line is missing"
    grep -Eq '^    server_name a.example.org b.example.org f.example.org;' "$f" && ok "port 80 redirects it to HTTPS (and keeps the ACME path)" || bad "the HTTP block does not list it"
    [ "$(grep -c 'server_name f.example.org;' "$f")" -eq 1 ] && ok "one server block for it" || bad "server blocks for it: $(grep -c 'server_name f.example.org;' "$f")"
    awk '/server_name f.example.org;/,/^}/' "$f" | grep -q 'odoo-backend' && bad "the forwarded block reaches Odoo" || ok "the forwarded block never reaches Odoo"
else
    bad "render_active_conf with a forwarded site failed"
fi
# Passed as a domain of ePHEM as well (an older active.conf): one block only.
render_active_conf a.example.org f.example.org >/dev/null && [ "$(grep -c 'server_name f.example.org;' "$NGINX_ACTIVE")" -eq 1 ] \
    && ok "a forwarded site named as an ePHEM domain is still written once, as forwarded" || bad "a forwarded site named as an ePHEM domain: written twice or failed"
render_active_conf a.example.org b.example.org >/dev/null
before="$(md5sum < "$NGINX_ACTIVE")"
for bad_fw in "f.example.org=http://openhim.local:9000" "f.example.org" "f.example.org=http://10.0.0.19:9000 f.example.org=http://10.0.0.20:9000" "g.example.org=http://10.0.0.19:9000"; do
    printf 'NGINX_MAX_UPLOAD=250M\nNGINX_RPC_ALLOW=\nNGINX_RPC_OPEN=\nNGINX_FORWARDS=%s\n' "$bad_fw" > "$T/.env"
    render_active_conf a.example.org b.example.org >/dev/null 2>&1 && bad "NGINX_FORWARDS='$bad_fw': rendered anyway" \
        || { [ "$(md5sum < "$NGINX_ACTIVE")" = "$before" ] && ok "NGINX_FORWARDS='$bad_fw': refused, config untouched" || bad "NGINX_FORWARDS='$bad_fw': refused but the config changed"; }
done
printf 'NGINX_MAX_UPLOAD=250M\nNGINX_RPC_ALLOW=\nNGINX_RPC_OPEN=\nNGINX_FORWARDS=\n' > "$T/.env"
render_active_conf a.example.org b.example.org >/dev/null && ! grep -q 'Forwarded sites' "$NGINX_ACTIVE" \
    && ok "empty NGINX_FORWARDS: no forwarded section" || bad "empty NGINX_FORWARDS: a forwarded section was written"

echo; echo "Template itself"
out="$(nginx_t "$REPO/nginx/default.conf")" && ok "nginx/default.conf: nginx -t" || { bad "nginx/default.conf: nginx -t"; printf '%s\n' "$out" | sed 's/^/      /'; }

cp "$T/nginx/default.conf" "$T/out/template.keep"
sed -i '/location ~ ^\/(\[^\/\]+\/)?(xmlrpc|jsonrpc)/,/^    }/d' "$T/nginx/default.conf"
grep -q 'xmlrpc|jsonrpc) {' "$T/nginx/default.conf" && bad "test setup: the RPC block is still in the template copy"
render_http_only_conf >/dev/null 2>&1 && bad "template without an RPC block: rendered anyway" \
                                     || ok "template without an RPC block: refused"
cp "$T/out/template.keep" "$T/nginx/default.conf"
sed -i '/location ^~ \/web\/database\//,/^    }/d; /location ~ ^\/\[^\/\]+\/web\/database\//,/^    }/d' "$T/nginx/default.conf"
grep -q 'web/database/ {' "$T/nginx/default.conf" && bad "test setup: a database manager block is still in the template copy"
render_http_only_conf >/dev/null 2>&1 && bad "template without a database manager block: rendered anyway" \
                                     || ok "template without a database manager block: refused"
cp "$T/out/template.keep" "$T/nginx/default.conf"

echo; echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
