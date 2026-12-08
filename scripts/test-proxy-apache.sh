#!/bin/bash
# ──────────────────────────────────────────────
# ePHEM — proxy mode, the Apache config (developer machine, not the server)
#
# Renders nginx/proxy/DOMAIN.apache.conf the way the tools do and runs it in
# a real Apache on this machine, in front of a stand-in for Odoo: what a
# client gets back, and what reaches Odoo. Nothing on this machine is
# touched: a throwaway directory, ports on 127.0.0.1 only, and an Apache
# process of its own, stopped at the end.
#
# Needs: apache2 or httpd (the binaries are enough: sudo apt install
#        apache2-bin starts no service), python3, curl, openssl.
#        APACHE_BIN and APACHE_MODULES name them when they are elsewhere.
# Usage: bash scripts/test-proxy-apache.sh
# ──────────────────────────────────────────────
set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
PD=ephem.example.org
# The test's own ports, all on 127.0.0.1. Odoo's are 8069 and 8072 in the
# rendered file; they are moved here so that an Odoo running on this machine
# is left alone.
P_HTTP=18080; P_HTTPS=18443; P_WEB=18069; P_WS=18072

APACHE_BIN="${APACHE_BIN:-$(command -v apache2 || command -v httpd || true)}"
if [ -z "${APACHE_MODULES:-}" ]; then
    for m in /usr/lib/apache2/modules /usr/lib64/httpd/modules /usr/lib/httpd/modules /usr/local/apache2/modules; do
        [ -f "$m/mod_proxy.so" ] && { APACHE_MODULES="$m"; break; }
    done
fi
for need in python3 curl openssl; do
    command -v "$need" >/dev/null 2>&1 || { echo "✗ $need is needed."; exit 1; }
done
if [ -z "$APACHE_BIN" ] || [ -z "${APACHE_MODULES:-}" ]; then
    echo "✗ No Apache found on this machine. The binaries are enough:"
    echo "    sudo apt install apache2-bin     (starts no service)"
    echo "  or name them: APACHE_BIN=/path/to/httpd APACHE_MODULES=/path/to/modules"
    exit 1
fi
for port in $P_HTTP $P_HTTPS $P_WEB $P_WS; do
    if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
        echo "✗ Port $port on 127.0.0.1 is in use: the test needs it."
        exit 1
    fi
done

T="$(mktemp -d)"
FAKE_PID=""
cleanup() {
    [ -f "$T/httpd.pid" ] && kill "$(cat "$T/httpd.pid")" 2>/dev/null
    [ -n "$FAKE_PID" ] && kill "$FAKE_PID" 2>/dev/null
    sleep 0.5
    rm -rf "$T"
}
trap cleanup EXIT
mkdir -p "$T/out" "$T/logs" "$T/le/live/$PD"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$PD" \
    -keyout "$T/le/live/$PD/privkey.pem" -out "$T/le/live/$PD/fullchain.pem" >/dev/null 2>&1

export EPHEM_ROOT="$T"
# shellcheck source=nginx-lib.sh
source "$REPO/scripts/nginx-lib.sh"

PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); printf '  \033[0;32m✓\033[0m %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  \033[0;31m✗\033[0m %s\n' "$1"; }
is()   { [ "$2" = "$3" ] && ok "$1" || bad "$1: got '$2', wanted '$3'"; }

AF="$(proxy_conf_path_apache "$PD")"
NF="$(proxy_conf_path "$PD")"
render() {  # render ALLOW OPEN MAX
    printf 'PROXY_DOMAIN=%s\nPROXY_BIND_HOST=127.0.0.1\nNGINX_MAX_UPLOAD=%s\nNGINX_RPC_ALLOW=%s\nNGINX_RPC_OPEN=%s\n' \
        "$PD" "${3:-250M}" "$1" "$2" > "$T/.env"
    rm -f "$AF" "$NF"
    render_proxy_conf >/dev/null 2>&1
}
rpc_of() {  # the Require line of the RPC block
    awk '/<LocationMatch/ && index($0, "(xmlrpc|jsonrpc)") { inb = 1; next }
         inb && /<\/LocationMatch>/ { exit }
         inb && /Require/ { sub(/^[[:space:]]+/, ""); print }' "$1"
}

# The rendered file as this test's Apache loads it: its own ports, the test
# certificate. Nothing else is changed.
SITE="$T/site.conf"
localise() {
    sed -e "s|/etc/letsencrypt|$T/le|g" \
        -e "s|<VirtualHost \*:80>|<VirtualHost 127.0.0.1:$P_HTTP>|" \
        -e "s|<VirtualHost \*:443>|<VirtualHost 127.0.0.1:$P_HTTPS>|" \
        -e "s|127\.0\.0\.1:8069|127.0.0.1:$P_WEB|g" -e "s|127\.0\.0\.1:8072|127.0.0.1:$P_WS|g" "$AF" > "$SITE"
}
{
    echo "ServerRoot $T"
    echo "PidFile $T/httpd.pid"
    echo "ErrorLog $T/logs/main-error.log"
    echo "ServerName localhost"
    echo "Listen 127.0.0.1:$P_HTTP"
    echo "Listen 127.0.0.1:$P_HTTPS"
    echo "Define APACHE_LOG_DIR $T/logs"
    # Some builds have a few of these compiled in: only what is a file is loaded.
    for m in mpm_event unixd log_config authz_core authz_host alias rewrite ssl socache_shmcb \
             proxy proxy_http proxy_wstunnel headers filter deflate http2 reqtimeout; do
        [ -f "$APACHE_MODULES/mod_$m.so" ] && echo "LoadModule ${m}_module $APACHE_MODULES/mod_$m.so"
    done
    echo "Include $SITE"
} > "$T/httpd.conf"
apache() { "$APACHE_BIN" -f "$T/httpd.conf" "$@"; }
apache_restart() {
    [ -f "$T/httpd.pid" ] && { kill "$(cat "$T/httpd.pid")" 2>/dev/null; sleep 1; }
    apache -k start >/dev/null 2>&1
    local i; for i in 1 2 3 4 5 6 7 8 9 10; do
        (exec 3<>"/dev/tcp/127.0.0.1/$P_HTTPS") 2>/dev/null && return 0
        sleep 0.3
    done
    return 1
}

echo "Rendered file ($("$APACHE_BIN" -v 2>/dev/null | head -1 | sed 's/^Server version: //'))"
apache_case() {  # apache_case LABEL ALLOW OPEN WANT
    if render "$2" "$3" && [ -f "$AF" ]; then
        cp "$AF" "$T/out/apache_$1.conf"
        is "$1: RPC" "$(rpc_of "$AF")" "$4"
        localise
        out="$(apache -t 2>&1)" && ok "$1: apachectl configtest" || { bad "$1: apachectl configtest"; printf '%s\n' "$out" | sed 's/^/      /'; }
    else bad "$1: render failed"; fi
}
apache_case blocked   ""                                         ""    "Require all denied"
apache_case allowlist "203.0.113.55 10.20.0.0/16 2001:db8::/32"  ""    "Require ip 203.0.113.55 10.20.0.0/16 2001:db8::/32"
apache_case everyone  "all"                                      ""    "Require all granted"
apache_case open      ""                                         "$PD" "Require all granted"
render "" "" 250M
[ -f "$NF" ] && ok "the nginx file is written next to it" || bad "the nginx file is missing"
grep -q '@[A-Z]*@' "$AF" && bad "a placeholder is left in" || ok "no placeholder left in"
grep -q 'RewriteCond expr "%{HTTP:Content-Length} -gt 262144000"' "$AF" && grep -q '^    LimitRequestBody 262144000$' "$AF" \
    && ok "upload limit 250M is 262144000 bytes" || bad "upload limit 250M not rendered as 262144000 bytes"
grep -q 'ws://127.0.0.1:8072/websocket' "$AF" && grep -q 'ProxyPass /websocket http://127.0.0.1:8072/websocket' "$AF" \
    && grep -q 'ProxyPass /          http://127.0.0.1:8069/' "$AF" \
    && ok "PROXY_BIND_HOST on 8069 (site) and 8072 (live updates)" || bad "the two ports of Odoo are wrong"
is "2G in bytes" "$(_max_upload_bytes 2G)" 2147483648
is "0100M in bytes (no octal)" "$(_max_upload_bytes 0100M)" 104857600
for bad_env in "PROXY_DOMAIN=" "PROXY_BIND_HOST=0.0.0.0" "PROXY_BIND_HOST=10.0.0.1;evil"; do
    key="${bad_env%%=*}"
    { [ "$key" = PROXY_DOMAIN ] || echo "PROXY_DOMAIN=$PD"
      [ "$key" = PROXY_BIND_HOST ] || echo "PROXY_BIND_HOST=10.20.30.40"
      echo "$bad_env"; } > "$T/.env"
    rm -f "$AF" "$NF"
    render_proxy_conf >/dev/null 2>&1; [ -f "$AF" ] || [ -f "$NF" ] && bad "refuses $bad_env: but wrote a file" || ok "refuses $bad_env, writes neither file"
done

# ── Odoo stand-in ─────────────────────────────
# The web port answers with what it received; the live update port speaks
# enough websocket to send one frame saying the same.
cat > "$T/fake_odoo.py" <<'PYEOF'
import base64, hashlib, json, socket, sys, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
WEB, WS = int(sys.argv[1]), int(sys.argv[2])

class Web(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    server_version = 'Werkzeug/3.0.1'
    def log_message(self, *a): pass
    def answer(self, code=200, ctype='text/html; charset=utf-8', body=b'', extra=()):
        self.send_response(code)
        self.send_header('Content-Type', ctype)
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Set-Cookie', 'session_id=abc; Path=/; HttpOnly')
        self.send_header('Set-Cookie', 'cids=1; Path=/')
        for k, v in extra: self.send_header(k, v)
        self.send_header('Connection', 'close')   # as Odoo's workers do
        self.end_headers()
        if self.command != 'HEAD': self.wfile.write(body)
        self.close_connection = True
    def do_GET(self):
        p = self.path.split('?')[0]
        if p == '/own':
            return self.answer(body=b'own', extra=[('X-Frame-Options', 'SAMEORIGIN'), ('X-Content-Type-Options', 'nosniff'),
                                                   ('Content-Security-Policy', "frame-ancestors 'self'")])
        if p == '/file':     return self.answer(body=b'<svg/>', ctype='image/svg+xml', extra=[('Content-Security-Policy', "default-src 'none'")])
        if p == '/big':      return self.answer(body=b'<p>hello odoo</p>' * 2000)
        if p == '/big.js':   return self.answer(body=b'var a = "hello odoo";' * 2000, ctype='application/javascript')
        if p == '/big.png':  return self.answer(body=b'\x89PNG' * 5000, ctype='image/png')
        if p == '/missing':  return self.answer(code=404, body=b'not here')
        if p == '/redirect': return self.answer(code=303, extra=[('Location', 'https://%s/web' % self.headers.get('X-Forwarded-Host', '?'))])
        seen = {'port': 'web', 'path': self.path,
                'host': self.headers.get('Host'), 'proto': self.headers.get_all('X-Forwarded-Proto'),
                'for': self.headers.get_all('X-Forwarded-For'), 'fhost': self.headers.get_all('X-Forwarded-Host')}
        self.answer(ctype='application/json', body=json.dumps(seen).encode())
    do_HEAD = do_GET
    def do_POST(self):
        left = int(self.headers.get('Content-Length') or 0); got = 0
        while got < left:
            chunk = self.rfile.read(min(65536, left - got))
            if not chunk: break
            got += len(chunk)
        self.answer(ctype='application/json', body=json.dumps({'port': 'web', 'received': got}).encode())

def ws_one(c):
    try:
        data = b''
        while b'\r\n\r\n' not in data:
            part = c.recv(4096)
            if not part: return
            data += part
        lines = data.split(b'\r\n\r\n')[0].decode('latin1').split('\r\n')
        h = {}
        for l in lines[1:]:
            k, _, v = l.partition(':'); h.setdefault(k.strip().lower(), []).append(v.strip())
        seen = {'port': 'ws', 'request': lines[0], 'host': h.get('host', [None])[0], 'proto': h.get('x-forwarded-proto'),
                'for': h.get('x-forwarded-for'), 'fhost': h.get('x-forwarded-host')}
        if 'websocket' not in ','.join(h.get('upgrade', [])).lower():
            body = json.dumps(dict(seen, upgrade=False)).encode()
            c.sendall(b'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n' % len(body) + body)
            return
        key = h.get('sec-websocket-key', [''])[0]
        acc = base64.b64encode(hashlib.sha1((key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').encode()).digest()).decode()
        c.sendall(('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n' % acc).encode())
        payload = json.dumps(seen).encode()
        c.sendall(bytes([0x81, 126]) + len(payload).to_bytes(2, 'big') + payload)
        c.settimeout(10)
        try: c.recv(4096)
        except Exception: pass
    finally:
        c.close()

def ws_serve():
    s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(('127.0.0.1', WS)); s.listen(20)
    while True:
        c, _ = s.accept()
        threading.Thread(target=ws_one, args=(c,), daemon=True).start()

threading.Thread(target=ws_serve, daemon=True).start()
ThreadingHTTPServer(('127.0.0.1', WEB), Web).serve_forever()
PYEOF
# A browser's websocket handshake over TLS, with headers a client might forge.
cat > "$T/ws_client.py" <<'PYEOF'
import base64, os, socket, ssl, sys
host, port, path = sys.argv[1], int(sys.argv[2]), sys.argv[3]
ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
ctx.set_alpn_protocols(['http/1.1'])
s = ctx.wrap_socket(socket.create_connection(('127.0.0.1', port), timeout=10), server_hostname=host)
req = ['GET %s HTTP/1.1' % path, 'Host: ' + host, 'Upgrade: websocket', 'Connection: Upgrade',
       'Sec-WebSocket-Key: ' + base64.b64encode(os.urandom(16)).decode(), 'Sec-WebSocket-Version: 13',
       'X-Forwarded-For: 6.6.6.6', 'X-Forwarded-Host: evil.example']
s.sendall(('\r\n'.join(req) + '\r\n\r\n').encode())
data = b''
while b'\r\n\r\n' not in data:
    part = s.recv(4096)
    if not part: break
    data += part
head, _, rest = data.partition(b'\r\n\r\n')
status = head.split(b'\r\n')[0].decode('latin1')
if ' 101 ' not in status:
    print(status); sys.exit(1)
while len(rest) < 4: rest += s.recv(4096)
n = int.from_bytes(rest[2:4], 'big')
while len(rest) < 4 + n: rest += s.recv(4096)
print(rest[4:4 + n].decode())
PYEOF
python3 "$T/fake_odoo.py" "$P_WEB" "$P_WS" >"$T/logs/fake-odoo.log" 2>&1 &
FAKE_PID=$!

URL="https://$PD:$P_HTTPS"
c() { curl -sk --max-time 20 --resolve "$PD:$P_HTTPS:127.0.0.1" --resolve "$PD:$P_HTTP:127.0.0.1" "$@"; }
code() { c -o /dev/null -w '%{http_code}' "$@"; }
field() { python3 -c 'import json, sys; print(json.loads(sys.argv[1]).get(sys.argv[2]))' "$1" "$2" 2>/dev/null; }
headers() { c -D - -o /dev/null "$@" | tr -d '\r'; }
count() { printf '%s\n' "$1" | grep -ic "^$2:"; }

echo; echo "What a client and Odoo see through it (RPC blocked, upload limit 1M)"
render "" "" 1M; localise
if ! apache_restart; then
    bad "Apache did not start"; sed 's/^/      /' "$T/logs/main-error.log" 2>/dev/null | tail -5
    echo; echo "$PASS passed, $FAIL failed"; exit 1
fi

is "port 80 sends to https, path and query kept" \
   "$(c -o /dev/null -w '%{http_code} %{redirect_url}' "http://$PD:$P_HTTP/web/login?db=x")" "301 https://$PD/web/login?db=x"

J="$(c -H 'X-Forwarded-For: 6.6.6.6' -H 'X-Forwarded-Host: evil.example' -H 'X-Forwarded-Proto: http' "$URL/web?a=1")"
is "the site goes to the web port"                     "$(field "$J" port)"  "web"
is "Odoo gets the path and query unchanged"            "$(field "$J" path)"  "/web?a=1"
is "Odoo gets the client's address, not a forged one"  "$(field "$J" for)"   "['127.0.0.1']"
is "Odoo gets the site's name, not a forged one"       "$(field "$J" fhost)" "['$PD:$P_HTTPS']"
is "Odoo is told the site is HTTPS"                    "$(field "$J" proto)" "['https']"
is "Host is the site's name"                           "$(field "$J" host)"  "$PD:$P_HTTPS"

W="$(python3 "$T/ws_client.py" "$PD" "$P_HTTPS" '/websocket?version=18.0-7' 2>&1)"
is "the websocket opens and reaches the live update port" "$(field "$W" port)"    "ws"
is "websocket: path and query unchanged"                  "$(field "$W" request)" "GET /websocket?version=18.0-7 HTTP/1.1"
is "websocket: the client's address, not a forged one"    "$(field "$W" for)"     "['127.0.0.1']"
is "websocket: the site's name, not a forged one"         "$(field "$W" fhost)"   "['$PD']"
is "websocket: HTTPS"                                     "$(field "$W" proto)"   "['https']"
J="$(c "$URL/websocket/peek_notifications")"
is "plain requests under /websocket go to the live update port too" "$(field "$J" port)" "ws"

H="$(headers "$URL/web")"
for h in Strict-Transport-Security X-Frame-Options X-Content-Type-Options Referrer-Policy Permissions-Policy \
         X-Permitted-Cross-Domain-Policies Content-Security-Policy; do
    is "$h: one copy" "$(count "$H" "$h")" 1
done
is "both cookies get Secure and SameSite=Lax" "$(printf '%s\n' "$H" | grep -ic '^set-cookie:.*; Secure; SameSite=Lax$')" 2
printf '%s\n' "$H" | grep -iq '^server:.*\(werkzeug\|python\)' && bad "Odoo's Server header gets through" || ok "Odoo's Server header does not get through"
H="$(headers "$URL/own")"
is "Odoo's own X-Frame-Options is not doubled"        "$(count "$H" X-Frame-Options)" 1
is "Odoo's own X-Content-Type-Options is not doubled" "$(count "$H" X-Content-Type-Options)" 1
is "Odoo's own page policy is not doubled"            "$(count "$H" Content-Security-Policy)" 1
H="$(headers "$URL/file")"
is "Odoo's file policy is kept as it is" "$(printf '%s\n' "$H" | grep -i '^content-security-policy:' | cut -d' ' -f2-)" "default-src 'none'"
H="$(headers "$URL/missing")"
is "an Odoo 404 keeps the headers" "$(count "$H" Strict-Transport-Security)$(count "$H" X-Frame-Options)" 11
is "an Odoo 404 keeps the cookie flags" "$(printf '%s\n' "$H" | grep -ic '^set-cookie:.*; Secure; SameSite=Lax$')" 2
is "a redirect from Odoo passes as it is" "$(c -o /dev/null -w '%{http_code} %{redirect_url}' "$URL/redirect")" "303 https://$PD:$P_HTTPS/web"

for p in /xmlrpc/2/common /jsonrpc /en/xmlrpc/2/common /fr_FR/jsonrpc //xmlrpc/2/common /en//jsonrpc /%78mlrpc/2/common \
         /./xmlrpc/2/common /a/../xmlrpc/2/common \
         /web/database/manager /web/database/backup /en/web/database/selector //web//database/manager /web/%64atabase/manager \
         /website/info /en/website/info; do
    is "refused: $p" "$(code --path-as-is "$URL$p")" 403
done
is "refused: POST /xmlrpc/2/common" "$(code -X POST -d '<x/>' "$URL/xmlrpc/2/common")" 403
H="$(headers "$URL/web/database/manager")"
is "a refusal carries the headers too" "$(count "$H" Strict-Transport-Security)$(count "$H" X-Frame-Options)" 11
for p in /web/login /en/web/login /web/dataset/call_kw /website/information /web/databases; do
    is "passes: $p" "$(code "$URL$p")" 200
done

for p in big big.js; do
    H="$(c -H 'Accept-Encoding: gzip' -D - -o /dev/null "$URL/$p" | tr -d '\r')"
    is "gzip: /$p is compressed" "$(count "$H" 'content-encoding')" 1
done
H="$(c -H 'Accept-Encoding: gzip' -D - -o /dev/null "$URL/big.png" | tr -d '\r')"
is "gzip: an image is left alone" "$(count "$H" 'content-encoding')" 0

head -c 524288 /dev/zero > "$T/half"; head -c 2097152 /dev/zero > "$T/two"
for proto in --http1.1 --http2; do
    is "upload under the limit passes ($proto)" "$(code $proto -X POST --data-binary "@$T/half" "$URL/web/binary/upload")" 200
    is "upload over the limit is refused ($proto)" "$(code $proto -X POST --data-binary "@$T/two" "$URL/web/binary/upload")" 413
done

for v in tls1 tls1_1; do
    echo | openssl s_client -connect "127.0.0.1:$P_HTTPS" -servername "$PD" "-$v" 2>/dev/null | grep -q 'Cipher is [A-Z]' \
        && bad "TLS: $v accepted" || ok "TLS: $v refused"
done
for v in tls1_2 tls1_3; do
    echo | openssl s_client -connect "127.0.0.1:$P_HTTPS" -servername "$PD" "-$v" 2>/dev/null | grep -q 'Cipher is [A-Z]' \
        && ok "TLS: $v accepted" || bad "TLS: $v refused"
done

kill "$FAKE_PID" 2>/dev/null; sleep 0.5
is "Odoo down: 503 at once" "$(code --max-time 5 "$URL/web")" 503
python3 "$T/fake_odoo.py" "$P_WEB" "$P_WS" >"$T/logs/fake-odoo.log" 2>&1 &
FAKE_PID=$!; sleep 1

echo; echo "RPC opened to this machine's address only"
render "127.0.0.1" "" 1M; localise; apache_restart || bad "Apache did not start"
is "allowed address: /xmlrpc/2/common passes"    "$(code "$URL/xmlrpc/2/common")" 200
is "allowed address: /en/jsonrpc passes"         "$(code "$URL/en/jsonrpc")" 200
is "the database manager stays closed"           "$(code "$URL/web/database/manager")" 403
render "203.0.113.55 10.20.0.0/16" "" 1M; localise; apache_restart || bad "Apache did not start"
is "another address listed: /xmlrpc/2/common refused" "$(code "$URL/xmlrpc/2/common")" 403
is "the site still answers"                           "$(code "$URL/web/login")" 200

echo; echo "A limit above 32 bits (3G)"
render "" "" 3G; localise; apache_restart || bad "Apache did not start"
is "an ordinary upload passes" "$(code --http1.1 -X POST --data-binary "@$T/two" "$URL/web/binary/upload")" 200
R="$(printf 'POST /web/binary/upload HTTP/1.1\r\nHost: %s\r\nContent-Length: 6442450944\r\nConnection: close\r\n\r\n' "$PD" \
     | timeout 8 openssl s_client -quiet -connect "127.0.0.1:$P_HTTPS" -servername "$PD" 2>/dev/null | head -1 | tr -d '\r')"
is "a declared 6 GiB is refused" "$R" "HTTP/1.1 413 Request Entity Too Large"

echo; echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
