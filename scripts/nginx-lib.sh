#!/bin/bash
# ──────────────────────────────────────────────
# ePHEM — nginx + Let's Encrypt helpers  (sourced, never run directly)
#
# The model: ONE certificate per domain, ONE nginx server block per domain.
#
#   /etc/letsencrypt/live/training.pheoc.com/fullchain.pem   ← its own cert
#   server { server_name training.pheoc.com; ... }           ← its own block
#
# Adding a domain issues one new certificate and appends one block; removing
# a domain deletes exactly those two things. Nothing shared has to be
# expanded, re-issued, or rebuilt — and a domain whose DNS is gone can never
# block the renewal of the certificates that are still in use.
#
# Older servers have ONE certificate covering every domain (certbot --expand).
# Those keep working: the renderer points a domain at its own certificate
# when it has one, and at the shared certificate that covers it otherwise.
# scripts/split-certs.sh migrates such a server to one certificate each.
#
# Where Let's Encrypt cannot be used, the organisation brings a certificate
# of its own (scripts/own-cert.sh): see "A certificate of your own" below.
# Such a certificate is no Let's Encrypt one: the certbot functions here
# (cert_lineages, issue_cert, delete_cert, ...) never see or touch it.
#
# Server-wide nginx settings live in .env and are rendered into every server
# block, so they survive adding or removing a domain:
#
#   NGINX_MAX_UPLOAD   client_max_body_size                        (max_upload)
#   NGINX_RPC_ALLOW    who may call /xmlrpc, /jsonrpc, server-wide  (rpc_allow)
#   NGINX_RPC_OPEN     domains whose RPC is open to everyone        (rpc_open_domains)
#
# Usage:  source "$(dirname "$0")/nginx-lib.sh"
# ──────────────────────────────────────────────

EPHEM_ROOT="${EPHEM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
NGINX_ACTIVE="$EPHEM_ROOT/nginx/active.conf"
NGINX_TEMPLATE="$EPHEM_ROOT/nginx/default.conf"

# Only define colours the sourcing script has not defined already.
RED="${RED:-\033[0;31m}"
GREEN="${GREEN:-\033[0;32m}"
YELLOW="${YELLOW:-\033[1;33m}"
CYAN="${CYAN:-\033[0;36m}"
BOLD="${BOLD:-\033[1m}"
NC="${NC:-\033[0m}"

# The base file, and the override only when it carries the settings of a
# database on another server (SERVER_DATABASE=external). nginx with the
# database in its own container has no override, and one left behind by a
# direct or demo install, which switches nginx off, is ignored as before.
# With the database elsewhere the override is part of the stack: without it
# a plain "up -d nginx" would start the local db container again and recreate
# Odoo on it.
dc() {
    if grep -q '^      PGSSLMODE: ' "$EPHEM_ROOT/docker-compose.override.yml" 2>/dev/null; then
        docker compose -f "$EPHEM_ROOT/docker-compose.yml" -f "$EPHEM_ROOT/docker-compose.override.yml" "$@"
    else
        docker compose -f "$EPHEM_ROOT/docker-compose.yml" "$@"
    fi
}

# Domains, certificates and the nginx config mean nothing on a server where
# nginx does not run: Odoo reached directly on 8069 (SERVER_ACCESS=direct in
# .env), or behind a reverse proxy we do not run (SERVER_ACCESS=proxy, on
# another machine or on this server), where the domain and its certificate live. Starting nginx here would take ports
# 80 and 443. A script that works on nginx calls this first and stops when it
# fails.
nginx_in_use() {
    case "$(_env_val SERVER_ACCESS)" in
        direct)
            echo -e "\033[0;31m✗\033[0m This server runs without nginx: Odoo is reached directly on port 8069"
            echo "  (SERVER_ACCESS=direct in .env). Domains and SSL need nginx. To switch:"
            echo "    bash setup.sh   → 1) Server deploy → 1) Reverse proxy (nginx) on this server"
            return 1 ;;
        proxy)
            case "$(_env_val PROXY_BIND_HOST)" in
                127.*) echo -e "\033[0;31m✗\033[0m This server sits behind your own reverse proxy on this server (SERVER_ACCESS=proxy" ;;
                *)     echo -e "\033[0;31m✗\033[0m This server sits behind a reverse proxy on another machine (SERVER_ACCESS=proxy" ;;
            esac
            echo "  in .env): the domain and its certificate live there. The config that proxy"
            echo "  needs is $(proxy_conf_path "$(_env_val PROXY_DOMAIN)")."
            return 1 ;;
    esac
    return 0
}

# One .env value. `|| true`: a missing key must give "", not stop a set -e
# script (grep exits 1 on no match).
_env_val() { grep "^$1=" "$EPHEM_ROOT/.env" 2>/dev/null | cut -d'=' -f2- | xargs || true; }

# ── Certificates ──────────────────────────────
#
# Read what is on disk instead of parsing `certbot certificates`. That
# listing is written for humans and its field names move between versions
# (it said "Domains:" for years, current certbot says "Identifiers:"), and
# docker adds CR line endings whenever it allocates a TTY. A parser that
# quietly returns nothing here would make every domain look uncertified, so
# this reads live/*/fullchain.pem with openssl, which does not move.

# -T and </dev/null on every container call: without them `docker compose run`
# allocates a TTY, which eats the keystrokes meant for the next prompt in this
# script and puts CR line endings on everything it prints.
#
# The certbot image's entrypoint is the renew loop — clear it to run the CLI.
#
# Only one certbot works on the store at a time; a second one stops at once
# with "Another instance of Certbot is already running". The other one is the
# renewal loop: it renews when its container starts and every 12 hours, and
# with a certificate due it first waits up to eight minutes, holding the
# lock. So a run that meets it waits for it, CERTBOT_WAIT seconds at most,
# and says so on the terminal (the callers capture the output).
CERTBOT_BUSY="Another instance of Certbot is already running"
certbot_cli() {
    local out rc waited=0
    while :; do
        rc=0
        out="$(dc run --rm -T --entrypoint "" certbot certbot "$@" </dev/null 2>&1)" || rc=$?
        if [ "$rc" -eq 0 ] || [[ "$out" != *"$CERTBOT_BUSY"* ]] || [ "$waited" -ge "${CERTBOT_WAIT:-900}" ]; then break; fi
        if [ "$waited" -eq 0 ]; then
            { echo "     The automatic renewal is at work: waiting for it to finish (a few minutes, 15 at most)..." >/dev/tty; } 2>/dev/null || true
        fi
        sleep 10; waited=$((waited + 10))
    done
    printf '%s\n' "$out"
    return "$rc"
}
# ...and it carries an openssl binary, which nginx:alpine does not.
certbot_sh()  { dc run --rm -T --entrypoint sh certbot -c "$1" </dev/null; }

# name <TAB> domain domain ... <TAB> expiry <TAB> key, one line per certificate
# key: the curve of an elliptic curve key as openssl names it (prime256v1,
# secp384r1), "rsa" and the size for an RSA key (rsa2048), or "?".
_CERT_SCAN_SH='
for d in /etc/letsencrypt/live/*/; do
  [ -f "$d/fullchain.pem" ] || continue
  n=${d%/}; n=${n##*/}
  t=$(openssl x509 -noout -text -in "$d/fullchain.pem" 2>/dev/null)
  s=$(printf "%s\n" "$t" \
      | grep -A1 "Subject Alternative Name" | tail -1 \
      | tr -d " " | tr "," "\n" | sed -n "s/^DNS://p" | tr "\n" " ")
  e=$(openssl x509 -noout -enddate -in "$d/fullchain.pem" 2>/dev/null | sed "s/notAfter=//")
  k=$(printf "%s\n" "$t" | sed -n "s/^ *ASN1 OID: *//p" | head -n 1)
  [ -n "$k" ] || k=$(printf "%s\n" "$t" | sed -n "s/^ *\(RSA \)\{0,1\}Public-Key: *(\([0-9]*\) bit.*/rsa\2/p" | head -n 1)
  [ -n "$k" ] || k=$(printf "%s\n" "$t" | sed -n "s/^ *Public Key Algorithm: *//p" | head -n 1 | tr -d " ")
  [ -n "$s" ] && printf "%s\t%s\t%s\t%s\n" "$n" "$s" "$e" "${k:-?}"
done
# Certificates of your own (below): read only when there are any.
if ls -d /etc/letsencrypt/own/*/ >/dev/null 2>&1; then python3 -I -c "$1"; fi
echo "#scanned"
'

# own/NAME <TAB> name name ... <TAB> end (seconds since 1970) <TAB> issuer <TAB> key
# key: as above, with the curve as the cryptography library names it
# (secp256r1 is prime256v1).
_OWN_SCAN_PY='
import datetime, glob, os, sys, warnings
warnings.simplefilter("ignore")
try:
    from cryptography import x509
except Exception:
    sys.exit(0)
def short(name):
    for oid in (x509.NameOID.COMMON_NAME, x509.NameOID.ORGANIZATION_NAME):
        found = name.get_attributes_for_oid(oid)
        if found:
            text = " ".join(str(found[0].value).split())
            return "".join(ch for ch in text if ch.isprintable() and ch != chr(92)) or "?"
    return "?"
def kind(cert):
    try:
        key = cert.public_key()
        curve = getattr(key, "curve", None)
        if curve is not None:
            return str(curve.name).lower()
        size = getattr(key, "key_size", None)
        if size:
            return "rsa%d" % size
        return type(key).__name__.replace("PublicKey", "").strip("_").lower() or "?"
    except Exception:
        return "?"
for d in sorted(glob.glob("/etc/letsencrypt/own/*/")):
    try:
        if not os.path.isfile(d + "privkey.pem"):
            continue
        cert = x509.load_pem_x509_certificate(open(d + "fullchain.pem", "rb").read())
        names = cert.extensions.get_extension_for_class(
            x509.SubjectAlternativeName).value.get_values_for_type(x509.DNSName)
        end = getattr(cert, "not_valid_after_utc", None) or \
            cert.not_valid_after.replace(tzinfo=datetime.timezone.utc)
        names = [n.lower() for n in names if n and all(ch.isalnum() or ch in "*.-" for ch in n)]
        if names:
            print("own/%s\t%s\t%d\t%s\t%s" % (os.path.basename(d.rstrip("/")),
                  " ".join(names), int(end.timestamp()), short(cert.issuer), kind(cert)))
    except Exception:
        continue
'

EPHEM_CERTS_TABLE=""    # Let's Encrypt:  name, domains, expiry, key
EPHEM_OWN_TABLE=""      # your own:       name, names, end, issuer, key
certs_refresh() {
    local raw
    raw="$(dc run --rm -T --entrypoint sh certbot -c "$_CERT_SCAN_SH" scan "$_OWN_SCAN_PY" </dev/null 2>/dev/null | tr -d '\r')" || true
    EPHEM_CERTS_TABLE="$(printf '%s\n' "$raw" | awk '!/^[[:space:]]*$/ && !/^own\// && !/^#/')"
    EPHEM_OWN_TABLE="$(printf '%s\n' "$raw" | awk 'sub(/^own\//, "")')"
    # The scan ran to its end: what it found is what there is, and the small
    # file the warnings read is brought in line. No answer at all (a container
    # that could not start) leaves that file as it is.
    case "$raw" in *'#scanned'*) _own_stamp_write ;; esac
    return 0
}
certs_ready() { [ -n "$EPHEM_CERTS_TABLE$EPHEM_OWN_TABLE" ] || certs_refresh; }

cert_lineages() {  # every certificate name on this server
    certs_ready
    printf '%s\n' "$EPHEM_CERTS_TABLE" | cut -f1 | grep .
}

cert_domains_of() {  # cert_domains_of LINEAGE → the names that certificate covers
    certs_ready
    printf '%s\n' "$EPHEM_CERTS_TABLE" | awk -F'\t' -v want="$1" '$1 == want { print $2; exit }' | xargs
}

cert_expiry_of() {  # cert_expiry_of LINEAGE → "Oct 27 20:08:45 2026 GMT"
    certs_ready
    printf '%s\n' "$EPHEM_CERTS_TABLE" | awk -F'\t' -v want="$1" '$1 == want { print $3; exit }'
}

cert_key_of() {  # cert_key_of LINEAGE → prime256v1, secp384r1, rsa2048...
    certs_ready
    printf '%s\n' "$EPHEM_CERTS_TABLE" | awk -F'\t' -v want="$1" '$1 == want { print $4; exit }'
}

# ── The key of a certificate ──────────────────
# A certificate proves who the server is with its key. The advisories of
# December 2026 ask to leave the 256-bit elliptic curves (P-256, and
# Curve25519 with it) and to use P-384 or RSA 3072 until certificates can be
# post-quantum (HARDENING.md, section 5f). certbot made P-256 keys by
# default until its version 5.11, so that is what a server installed before
# has. Here every new Let's Encrypt certificate is asked for with a P-384
# key, whatever the certbot in the image would choose by itself.
CERT_KEY_ARGS=(--key-type ecdsa --elliptic-curve secp384r1)
CERT_KEY_TEXT="P-384"

cert_key_is_256() {  # cert_key_is_256 KEY → 0 for a key on a 256-bit elliptic curve
    case "$(printf '%s' "${1:-}" | tr 'A-Z' 'a-z')" in
        prime256v1|secp256r1|secp256k1|ed25519|x25519) return 0 ;;
    esac
    return 1
}

cert_key_text() {  # cert_key_text KEY → how a person reads it
    local k; k="$(printf '%s' "${1:-}" | tr 'A-Z' 'a-z')"
    case "$k" in
        prime256v1|secp256r1) echo "P-256" ;;
        secp384r1)            echo "P-384" ;;
        secp521r1)            echo "P-521" ;;
        ed25519)              echo "Ed25519" ;;
        rsa[0-9]*)            echo "RSA ${k#rsa}" ;;
        ""|"?")               echo "unknown" ;;
        *)                    echo "$1" ;;
    esac
}

# Give an existing Let's Encrypt certificate a new key of the kind above,
# now. The same names, a new certificate: it counts against Let's Encrypt's
# limit of five identical certificates a week, so once is fine. certbot
# writes the new key kind into that certificate's renewal settings, and its
# later renewals keep it. --no-random-sleep-on-renew: without a terminal
# certbot waits up to eight minutes before a renewal, which is meant for
# the nightly loop and not for somebody who is waiting.
rekey_cert() {  # rekey_cert LINEAGE
    certbot_cli renew --cert-name "$1" --force-renewal "${CERT_KEY_ARGS[@]}" \
        --non-interactive --no-random-sleep-on-renew
}

# Does the renewal loop that runs ask for P-384 (docker-compose.yml)? A
# server that took the newer scripts and has not recreated the container
# since still runs the loop of before, which renews a P-256 certificate as
# P-256. One-off runs (issuing, deleting) have another entrypoint and never
# match.
certbot_loop_asks_p384() {
    local cid
    for cid in $(dc ps -aq certbot 2>/dev/null); do
        case "$(docker inspect -f '{{json .Config.Entrypoint}}' "$cid" 2>/dev/null)" in
            *"--elliptic-curve secp384r1"*) return 0 ;;
        esac
    done
    return 1
}

# The other way round, for what can be changed without being asked twice:
# a renewal container is there, and it runs the loop of before. No container
# at all is not "the one of before": nothing renews there, and nothing is
# started that was not running.
certbot_loop_is_old() {
    local cid found=1
    for cid in $(dc ps -aq certbot 2>/dev/null); do
        case "$(docker inspect -f '{{json .Config.Entrypoint}}' "$cid" 2>/dev/null)" in
            *"--elliptic-curve secp384r1"*) return 1 ;;
            *"certbot renew"*)              found=0 ;;
        esac
    done
    return $found
}

lineage_exists() { cert_lineages | grep -qx "$1"; }

# Which certificate should serve this domain? Its own if it has one, otherwise
# the shared certificate that lists it (the pre-split layout).
lineage_for_domain() {  # lineage_for_domain DOMAIN → lineage name, or empty
    local d="$1" lin
    lineage_exists "$d" && { printf '%s' "$d"; return 0; }
    for lin in $(cert_lineages); do
        if printf '%s\n' "$(cert_domains_of "$lin")" | tr ' ' '\n' | grep -qx "$d"; then
            printf '%s' "$lin"; return 0
        fi
    done
    return 1
}

# Certificates that cover more than one domain — what split-certs.sh fixes.
shared_lineages() {
    local lin
    for lin in $(cert_lineages); do
        [ "$(cert_domains_of "$lin" | wc -w)" -gt 1 ] && echo "$lin"
    done
    return 0
}

issue_cert() {  # issue_cert DOMAIN EMAIL — one certificate, one name
    local d="$1" email="$2"
    certbot_cli certonly --webroot -w /var/www/certbot \
        -d "$d" --cert-name "$d" "${CERT_KEY_ARGS[@]}" \
        --email "$email" --agree-tos --no-eff-email \
        --non-interactive --keep-until-expiring
}

# Re-issue an existing certificate with a smaller name list (used when a
# domain leaves a shared certificate). --renew-with-new-domains is what makes
# certbot accept a changed name list without asking.
reissue_cert() {  # reissue_cert LINEAGE EMAIL DOMAIN...
    local lin="$1" email="$2"; shift 2
    local args=() d out rc
    for d in "$@"; do args+=(-d "$d"); done
    out="$(certbot_cli certonly --webroot -w /var/www/certbot \
        "${args[@]}" --cert-name "$lin" "${CERT_KEY_ARGS[@]}" \
        --email "$email" --agree-tos --no-eff-email \
        --non-interactive --force-renewal --renew-with-new-domains 2>&1)"; rc=$?
    # certbot older than that flag: the same run without it, where a changed
    # name list is accepted by default rather than confirmed.
    if [ $rc -ne 0 ] && printf '%s' "$out" | grep -qi "unrecognized arguments"; then
        out="$(certbot_cli certonly --webroot -w /var/www/certbot \
            "${args[@]}" --cert-name "$lin" "${CERT_KEY_ARGS[@]}" \
            --email "$email" --agree-tos --no-eff-email \
            --non-interactive --force-renewal 2>&1)"; rc=$?
    fi
    printf '%s\n' "$out"
    return $rc
}

delete_cert() {  # delete_cert LINEAGE — removes the cert AND its renewal job
    certbot_cli delete --cert-name "$1" --non-interactive
}

# ── A certificate of your own ─────────────────
#
# Where Let's Encrypt cannot be used (the internet does not reach the server,
# or the organisation issues its own certificates), nginx serves a certificate
# the administrator brings: scripts/own-cert.sh. It is kept in the same volume
# as the Let's Encrypt ones, in a folder certbot never looks at:
#
#   /etc/letsencrypt/own/NAME/fullchain.pem   the certificate, then its chain
#   /etc/letsencrypt/own/NAME/privkey.pem     its key
#
# NAME is the first name the certificate lists (a star spelled "wildcard").
# nginx reads that volume already, so nothing about the containers changes.
#
# A domain is served with a certificate of your own when one covers it, and
# with its Let's Encrypt certificate otherwise. "Covers": the certificate
# lists the name, or lists *.rest for a name one level under it. When more
# than one of yours covers a domain:
#   1. one still in date goes before one past its end
#   2. one that lists the name itself goes before one with a star
#   3. of two alike, the one that ends later: so the next certificate takes
#      over from the one it replaces, whatever name it is kept under
# One of yours that is past its end also gives way to the domain's Let's
# Encrypt certificate, where there is one. The choice is made when the config
# is written (cert_dir_for); what nginx serves now is read back from that
# config (active_certs), never worked out a second time.
#
# Nobody renews such a certificate but the people who brought it, so its end
# is watched: own_cert_warning speaks from OWN_CERT_WARN_DAYS before it, on
# the first screen of manage.sh and in the nightly backup log. It reads a
# small file (nginx/own-certs.tsv, a copy of the table, written by every
# scan) and nginx/active.conf: no container is started to draw a menu.
OWN_CERT_STAMP="$EPHEM_ROOT/nginx/own-certs.tsv"
OWN_CERT_WARN_DAYS=30

_own_stamp_write() {
    if [ -n "$EPHEM_OWN_TABLE" ]; then
        printf '%s\n' "$EPHEM_OWN_TABLE" > "$OWN_CERT_STAMP" 2>/dev/null || true
    else
        rm -f "$OWN_CERT_STAMP" 2>/dev/null || true
    fi
    return 0
}

_own_field() {  # _own_field NAME COLUMN, from the table in memory
    printf '%s\n' "$EPHEM_OWN_TABLE" | awk -F'\t' -v want="$1" -v n="$2" '$1 == want { print $n; exit }'
}
own_certs()          { certs_ready; printf '%s\n' "$EPHEM_OWN_TABLE" | awk -F'\t' '$1 != "" { print $1 }'; }
own_cert_exists()    { certs_ready; [ -n "$(_own_field "$1" 1)" ]; }
own_cert_names_of()  { certs_ready; _own_field "$1" 2; }    # may hold *.names
own_cert_end_of()    { certs_ready; _own_field "$1" 3; }
own_cert_issuer_of() { certs_ready; _own_field "$1" 4; }
own_cert_key_of()    { certs_ready; _own_field "$1" 5; }    # secp256r1, secp384r1, rsa2048...

# The certificate of your own for DOMAIN, by the three rules above. Reads the
# table in memory only. With a second argument, that certificate is left out
# (what would serve the domain without it).
_own_pick() {  # _own_pick DOMAIN [NOT-THIS-ONE] → NAME, or nothing and 1
    printf '%s\n' "$EPHEM_OWN_TABLE" | awk -F'\t' -v d="$(printf '%s' "$1" | tr 'A-Z' 'a-z')" -v skip="${2:-}" \
            -v now="$(date +%s)" '
        BEGIN { dot = index(d, "."); rest = substr(d, dot + 1) }
        $1 == "" || $1 == skip { next }
        {
            m = split($2, names, " "); kind = 0
            for (i = 1; i <= m; i++) {
                nm = tolower(names[i])
                if (nm == d) { kind = 2; break }
                if (substr(nm, 1, 2) == "*." && dot > 0 && substr(nm, 3) == rest) kind = 1
            }
            if (!kind) next
            live = ($3 + 0 > now) ? 1 : 0
            if (best == "" || live > blive || (live == blive && (kind > bkind || (kind == bkind && $3 + 0 > bend)))) {
                best = $1; blive = live; bkind = kind; bend = $3 + 0
            }
        }
        END { if (best == "") exit 1; print best }'
}
own_cert_for() { certs_ready; _own_pick "$@"; }
own_cert_live_for() {  # the same, but only one that is still in date
    local hit end
    hit="$(own_cert_for "$@")" || return 1
    end="$(_own_field "$hit" 3)"
    [[ "$end" =~ ^[0-9]+$ ]] && [ "$end" -gt "$(date +%s)" ] || return 1
    printf '%s' "$hit"
}

# Where nginx finds the certificate of DOMAIN, under /etc/letsencrypt: one of
# your own that is in date, else its Let's Encrypt certificate, else one of
# your own past its end (nginx needs a certificate to answer at all).
cert_dir_for() {  # cert_dir_for DOMAIN → own/NAME or live/LINEAGE, or nothing and 1
    local hit
    if hit="$(own_cert_live_for "$1")"; then printf 'own/%s' "$hit"; return 0; fi
    if hit="$(lineage_for_domain "$1")"; then printf 'live/%s' "$hit"; return 0; fi
    if hit="$(own_cert_for "$1")"; then printf 'own/%s' "$hit"; return 0; fi
    return 1
}

# What nginx serves each domain with now, as its config says:
#   DOMAIN <TAB> own/NAME   or   DOMAIN <TAB> live/LINEAGE
active_certs() {
    [ -f "$NGINX_ACTIVE" ] || return 0
    awk '
        /^[[:space:]]*#/                        { next }
        /^server[[:space:]]*\{/                 { names = ""; dir = "" }
        /^[[:space:]]*server_name[[:space:]]/   { names = $0; sub(/.*server_name[[:space:]]*/, "", names); sub(/;.*/, "", names) }
        /^[[:space:]]*ssl_certificate[[:space:]]/ {
            dir = $0; sub(/.*\/etc\/letsencrypt\//, "", dir); sub(/\/fullchain\.pem.*/, "", dir)
        }
        /^}/ {
            if (dir != "") {
                n = split(names, a, /[[:space:]]+/)
                for (i = 1; i <= n; i++) if (a[i] != "" && a[i] != "_") print a[i] "\t" dir
            }
            names = ""; dir = ""
        }' "$NGINX_ACTIVE"
}
own_cert_serving() {  # own_cert_serving DOMAIN → the certificate of your own nginx serves it with, or nothing and 1
    active_certs | awk -F'\t' -v d="$1" '$1 == d && index($2, "own/") == 1 { print substr($2, 5); hit = 1; exit } END { exit !hit }'
}
own_cert_users() {  # own_cert_users NAME → the domains nginx serves with it
    active_certs | awk -F'\t' -v want="own/$1" '$2 == want { printf "%s%s", sep, $1; sep = " " }'
}

# Whole days left (0 on the last day, negative once it has expired).
own_cert_days() {  # own_cert_days END
    local left; left=$(( $1 - $(date +%s) ))
    if [ "$left" -ge 0 ]; then echo $(( left / 86400 )); else echo $(( -((-left + 86399) / 86400) )); fi
}
own_cert_date() {  # own_cert_date END → 2027-01-31
    date -u -d "@$1" +%F 2>/dev/null || date -u -r "$1" +%F 2>/dev/null || echo "?"
}
own_cert_state_text() {  # own_cert_state_text END → one line for a table
    local days; days="$(own_cert_days "$1")"
    if [ "$days" -lt 0 ]; then
        printf 'EXPIRED on %s' "$(own_cert_date "$1")"
    elif [ "$days" -lt "$OWN_CERT_WARN_DAYS" ]; then
        printf '%s, in %s day(s): renew now' "$(own_cert_date "$1")" "$days"
    else
        printf '%s (%s days)' "$(own_cert_date "$1")" "$days"
    fi
}

# The certificates of your own that nginx serves now, one line each:
#   NAME <TAB> end <TAB> days left <TAB> the domains it serves
# From the small file and nginx/active.conf, with no container started.
own_certs_in_use() {
    local EPHEM_OWN_TABLE name end doms
    [ -s "$OWN_CERT_STAMP" ] || return 0
    # nginx switched off since (Odoo on a port, or behind another machine):
    # nothing here is served, whatever the files still say.
    case "$(_env_val SERVER_ACCESS)" in direct|proxy) return 0 ;; esac
    EPHEM_OWN_TABLE="$(cat "$OWN_CERT_STAMP" 2>/dev/null)" || return 0
    while IFS=$'\t' read -r name _ end _; do
        [ -n "$name" ] && [[ "$end" =~ ^[0-9]+$ ]] || continue
        doms="$(own_cert_users "$name")"
        [ -n "$doms" ] || continue
        printf '%s\t%s\t%s\t%s\n' "$name" "$end" "$(own_cert_days "$end")" "$doms"
    done <<< "$EPHEM_OWN_TABLE"
    return 0
}

# The fewest days any of them has left; nothing when none is in use.
own_cert_least_days() {
    own_certs_in_use | awk -F'\t' 'NR == 1 || $3 + 0 < least { least = $3 + 0 } END { if (NR) print least }'
}

# The warning, as plain lines (the caller adds its own mark and indent).
# Nothing while every certificate in use has OWN_CERT_WARN_DAYS or more left.
own_cert_warning() {
    local name end days doms any=0
    while IFS=$'\t' read -r name end days doms; do
        [ -n "$name" ] || continue
        [ "$days" -lt "$OWN_CERT_WARN_DAYS" ] || continue
        any=1
        if [ "$days" -lt 0 ]; then
            echo "The HTTPS certificate of $doms expired on $(own_cert_date "$end"): browsers refuse the site."
        else
            echo "The HTTPS certificate of $doms expires in $days day(s), on $(own_cert_date "$end")."
        fi
    done < <(own_certs_in_use)
    [ "$any" = 1 ] || return 0
    echo "It is your organisation's own, so nobody renews it but you: ask your authority"
    echo "for the next one, then put it in:  bash scripts/own-cert.sh install NEW-FILES"
    return 0
}

# Read the files of a certificate of your own and say whether nginx and the
# browsers will take them: scripts/own-cert-check.py, run in the certbot
# container (it carries Python and the certificate library; the host needs
# nothing). The files go in through standard input, so the container needs no
# access to where they are. With a STAGE folder the result is written there,
# inside the certificate volume; with "-" nothing is written at all.
own_cert_check() {  # own_cert_check STAGE|- "DOMAIN ..." FILE... → its lines; 0 good, 10 refused, else it could not run
    local stage="$1" doms="$2" f; shift 2
    local -a st
    # shellcheck disable=SC2086  # the domains are separate words on purpose
    for f in "$@"; do
        printf 'EPHEM-FILE %s %s\n' "$(wc -c < "$f" | tr -d '[:space:]')" "${f##*/}"
        cat "$f"
    done | dc run --rm -T --entrypoint python3 certbot -I -c "$(cat "$EPHEM_ROOT/scripts/own-cert-check.py")" \
               "$stage" $doms 2>/dev/null | tr -d '\r'
    st=("${PIPESTATUS[@]}")
    return "${st[1]}"
}

# The moves inside the volume. A new certificate first sits in a folder of
# its own (.stage-N); own_cert_put moves it into place and keeps what was
# there as .old-NAME, own_cert_undo brings that back, own_cert_commit drops
# it. So a certificate nginx turns out to refuse never costs the one before.
# own_cert_delete is for one nginx no longer names in its config.
_own_safe_name() { [[ "$1" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]]; }
own_cert_put() {  # own_cert_put NAME STAGE
    _own_safe_name "$1" && [[ "$2" =~ ^\.stage-[0-9]+$ ]] || return 1
    certbot_sh "set -e; cd /etc/letsencrypt/own; rm -rf '.old-$1'
                if [ -d '$1' ]; then mv '$1' '.old-$1'; fi
                mv '$2' '$1'; chmod 755 . '$1'"
}
own_cert_delete() {  # own_cert_delete NAME
    _own_safe_name "$1" || return 1
    certbot_sh "rm -rf '/etc/letsencrypt/own/$1' '/etc/letsencrypt/own/.old-$1'"
}
own_cert_undo() {  # own_cert_undo NAME
    _own_safe_name "$1" || return 1
    certbot_sh "set -e; cd /etc/letsencrypt/own; rm -rf '$1'
                if [ -d '.old-$1' ]; then mv '.old-$1' '$1'; fi"
}
own_cert_commit() {  # own_cert_commit NAME
    _own_safe_name "$1" || return 1
    certbot_sh "rm -rf '/etc/letsencrypt/own/.old-$1'"
}
own_cert_unstage() { certbot_sh "rm -rf /etc/letsencrypt/own/.stage-*" >/dev/null 2>&1 || true; }

# What nginx answers with for DOMAIN, asked on this server itself: the SHA-256
# fingerprint of the certificate, lower case, no colons. Nothing when it
# cannot be asked (no openssl on this server, nginx not answering).
nginx_shows() {  # nginx_shows DOMAIN
    command -v openssl >/dev/null 2>&1 || return 0
    { timeout 10 openssl s_client -connect 127.0.0.1:443 -servername "$1" </dev/null 2>/dev/null || true; } \
        | openssl x509 -noout -fingerprint -sha256 2>/dev/null \
        | sed 's/.*=//' | tr -d ':\r\n' | tr 'A-F' 'a-f'
    return 0
}

# ── nginx config ──────────────────────────────

# Every domain of ePHEM nginx currently answers for on 443 (order preserved).
# The forwarded sites of other servers, at the end of the file, are not
# counted: forwards_live lists those.
active_domains() {
    [ -f "$NGINX_ACTIVE" ] || return 0
    awk '
        /^# ── Forwarded sites/       { exit }
        /^[[:space:]]*#/            { next }
        /listen[[:space:]]+443/     { in443 = 1 }
        /^}/                        { in443 = 0 }
        in443 && /server_name/ {
            sub(/.*server_name[[:space:]]*/, ""); sub(/;.*/, "")
            n = split($0, a, /[[:space:]]+/)
            for (i = 1; i <= n; i++) if (a[i] != "" && a[i] != "_") print a[i]
        }' "$NGINX_ACTIVE" | awk '!seen[$0]++'
}

# One grep, no pipeline. The old `grep -v | grep -q` raced under pipefail: on
# a config with a dozen domains the second grep quits at the first match, the
# first gets SIGPIPE writing the rest, and the pipeline reports "no HTTPS"
# a few percent of the time.
ssl_is_configured() {
    [ -f "$NGINX_ACTIVE" ] && grep -Eq '^[^#]*ssl_certificate' "$NGINX_ACTIVE"
}

# Membership test in plain bash. Not `printf | grep -q`: under pipefail a
# reader that quits early can fail the whole pipeline.
in_list() {  # in_list NEEDLE ITEM...
    local n="$1" x; shift
    for x in "$@"; do [ "$x" = "$n" ] && return 0; done
    return 1
}

max_upload() {
    local v; v=$(grep "^NGINX_MAX_UPLOAD=" "$EPHEM_ROOT/.env" 2>/dev/null | cut -d'=' -f2- | xargs || true)
    # A unitless value is BYTES to nginx: NGINX_MAX_UPLOAD=300 would render
    # client_max_body_size 300; and every login RPC answers 413 "request too
    # large". Only a number plus M or G is accepted; anything else falls back.
    if ! printf '%s' "${v:-}" | grep -Eq '^[0-9]+[MmGg]$'; then
        [ -n "${v:-}" ] && printf 'nginx-lib: ignoring invalid NGINX_MAX_UPLOAD=%s (use e.g. 300M); using 100M
' "$v" >&2
        v=100M
    fi
    printf '%s' "$v"
}

ssl_email() {
    local v; v=$(grep "^SSL_EMAIL=" "$EPHEM_ROOT/.env" 2>/dev/null | cut -d'=' -f2- | xargs || true)
    printf '%s' "$v"
}

# ── RPC endpoints (/xmlrpc, /jsonrpc) ─────────
#
# They take a password straight from the request: no login page, no CSRF, no
# second factor, and the web client never uses them. So they are blocked at
# nginx unless .env says otherwise, at two levels:
#
#   NGINX_RPC_ALLOW   server-wide default, every domain
#     (empty)                       deny all                    ← default
#     203.0.113.55 10.20.0.0/16     allow those, deny the rest  (space or comma separated)
#     all                           open to everyone
#
#   NGINX_RPC_OPEN    domains whose RPC is open to everyone, whatever the
#                     default says (one server block per domain, so it can
#                     be decided per tenant; HTTP-only servers have one block
#                     for every hostname and only the default applies)
#     training.pheoc.com simex.pheoc.com
#
# Changed from: bash manage.sh, Web access (w), then p (RPC endpoints). Every
# entry ends up inside the nginx config, so only an address, a CIDR range or
# a domain name gets through; anything else is refused loudly and left out.

valid_rpc_addr() {  # IPv4 (octets 0-255, /0-32) or IPv6 (/0-128), prefix optional
    local o='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
    printf '%s' "$1" | grep -Eq "^($o\.){3}$o(/([0-9]|[12][0-9]|3[0-2]))?\$" \
    || printf '%s' "$1" | grep -Eq '^([0-9A-Fa-f]{0,4}:){1,7}[0-9A-Fa-f]{0,4}(/([0-9]|[1-9][0-9]|1[01][0-9]|12[0-8]))?$'
}

rpc_allow() {  # → "" (blocked), "all", or the validated address list
    local raw a good=() bad=()
    raw=$(grep "^NGINX_RPC_ALLOW=" "$EPHEM_ROOT/.env" 2>/dev/null | cut -d'=' -f2- | tr ',' ' ' | xargs || true)
    [ -z "$raw" ] && return 0
    for a in $raw; do
        case "$a" in
            all|ALL) printf 'all'; return 0 ;;
        esac
        if valid_rpc_addr "$a"; then good+=("$a"); else bad+=("$a"); fi
    done
    [ ${#bad[@]} -gt 0 ] && printf 'nginx-lib: ignoring invalid NGINX_RPC_ALLOW entries: %s (not an IP address or CIDR range)\n' "${bad[*]}" >&2
    printf '%s' "${good[*]:-}"
}

rpc_state_text() {  # the server-wide default, one line for menus and the security check
    local v; v="$(rpc_allow 2>/dev/null)"
    case "$v" in
        "")  printf 'blocked for everyone (default)' ;;
        all) printf 'OPEN to everyone' ;;
        *)   printf 'open to %s only' "$v" ;;
    esac
}

rpc_open_domains() {  # → the validated domain list from NGINX_RPC_OPEN
    local raw d good=() bad=()
    raw=$(grep "^NGINX_RPC_OPEN=" "$EPHEM_ROOT/.env" 2>/dev/null | cut -d'=' -f2- | tr ',' ' ' | xargs || true)
    [ -z "$raw" ] && return 0
    for d in $raw; do
        if valid_domain "$d"; then
            in_list "$d" "${good[@]:-}" || good+=("$d")
        else
            bad+=("$d")
        fi
    done
    [ ${#bad[@]} -gt 0 ] && printf 'nginx-lib: ignoring invalid NGINX_RPC_OPEN entries: %s (not a domain name)\n' "${bad[*]}" >&2
    printf '%s' "${good[*]:-}"
}

rpc_domain_open() {  # rpc_domain_open DOMAIN → 0 when its RPC is open per domain
    local d; for d in $(rpc_open_domains 2>/dev/null); do [ "$d" = "$1" ] && return 0; done
    return 1
}

rpc_domain_state() {  # rpc_domain_state DOMAIN → one line
    if rpc_domain_open "$1"; then printf 'OPEN to everyone (NGINX_RPC_OPEN)'; else rpc_state_text; fi
}

# Update or append KEY=VALUE in .env without sed -i, so it also works where
# sed wants -i ''. The file is rewritten in place to keep its permissions.
env_write_key() {  # env_write_key KEY VALUE
    local f="$EPHEM_ROOT/.env" tmp
    [ -f "$f" ] || return 1
    tmp="$(mktemp)"
    awk -v k="$1" -v v="$2" '
        index($0, k "=") == 1 { print k "=" v; done = 1; next }
        { print }
        END { if (!done) print k "=" v }' "$f" > "$tmp" && cat "$tmp" > "$f"
    rm -f "$tmp"
}

# Take domains out of NGINX_RPC_OPEN (remove-domain.sh calls this): a domain
# that is added back later must not return with its RPC silently open.
# Returns 0 when the list changed, 1 when there was nothing to drop.
rpc_forget_domains() {  # rpc_forget_domains DOMAIN...
    local d keep=() dropped=0
    for d in $(rpc_open_domains 2>/dev/null); do
        if in_list "$d" "$@"; then dropped=1; else keep+=("$d"); fi
    done
    [ "$dropped" -eq 1 ] || return 1
    env_write_key NGINX_RPC_OPEN "${keep[*]:-}"
}

# The line that opens an RPC location, in both spellings: ^/(xmlrpc|jsonrpc)
# until November 2026, ^/([^/]+/)?(xmlrpc|jsonrpc) since.
_RPC_LOC_RE='^[[:space:]]*location[[:space:]]*~[[:space:]]*\^/.*\(xmlrpc\|jsonrpc\)'
_RPC_LOC_NOW='location ~ ^/([^/]+/)?(xmlrpc|jsonrpc)'

# Does the live config carry an RPC block at all? Configs rendered before the
# August 2026 hardening have none, and then nothing is blocked whatever .env
# says. Any re-render adds it.
rpc_block_present() {
    [ -f "$NGINX_ACTIVE" ] && grep -Eq "$_RPC_LOC_RE" "$NGINX_ACTIVE"
}

# Is every RPC block of the live config the current one? Until November 2026
# the block matched /xmlrpc and /jsonrpc only, and Odoo answers the same
# endpoints under a language code (/en/xmlrpc/2/common) in every database
# that has the portal or website app: a blocked server was open that way.
# Any re-render writes the current block.
rpc_block_current() {
    rpc_block_present || return 1
    [ "$(grep -Ec "$_RPC_LOC_RE" "$NGINX_ACTIVE")" = "$(grep -Fc "$_RPC_LOC_NOW" "$NGINX_ACTIVE")" ]
}

# The location block itself, indented for a server { } body. The single
# source for the HTTPS renderer (one call per domain), the HTTP-only template
# (no domain: the server-wide default alone) and the proxy mode config, whose
# upstream and rate limit zone carry names of their own.
_render_rpc_block() {  # _render_rpc_block [DOMAIN [UPSTREAM [ZONE]]]
    local d="${1:-}" up="${2:-odoo-backend}" zone="${3:-ephem_limit}" allow a
    echo "    $_RPC_LOC_NOW {"
    if [ -n "$d" ] && rpc_domain_open "$d"; then
        echo "        # $d is listed in NGINX_RPC_OPEN (.env): every address may call in"
        echo "        limit_req zone=$zone burst=60 nodelay;"
        echo "        proxy_pass http://$up;"
        echo '    }'
        return 0
    fi
    allow="$(rpc_allow)"
    case "$allow" in
        "")
            echo '        # Blocked (NGINX_RPC_ALLOW is empty in .env)'
            echo '        deny all;'
            ;;
        all)
            echo '        # NGINX_RPC_ALLOW=all in .env: every address may call in'
            echo "        limit_req zone=$zone burst=60 nodelay;"
            ;;
        *)
            echo '        # NGINX_RPC_ALLOW in .env: only these addresses may call in'
            for a in $allow; do echo "        allow $a;"; done
            echo '        deny all;'
            echo "        limit_req zone=$zone burst=60 nodelay;"
            ;;
    esac
    echo "        proxy_pass http://$up;"
    echo '    }'
}

# Swap every RPC location block in FILE for the current one. Fails (1) when
# the file has none, so a caller never believes a setting was applied to a
# config that predates the block.
_apply_rpc_block() {  # _apply_rpc_block FILE
    local f="$1" block tmp
    grep -Eq "$_RPC_LOC_RE" "$f" || return 1
    block="$(_render_rpc_block)"
    tmp="$(mktemp)"
    # ENVIRON, not awk -v: -v would read the backslashes of a block as escapes.
    BLOCK="$block" awk '
        /^[[:space:]]*location[[:space:]]*~[[:space:]]*\^\// && index($0, "(xmlrpc|jsonrpc)") { print ENVIRON["BLOCK"]; skip = 1; next }
        skip && /^[[:space:]]*}[[:space:]]*$/ { skip = 0; next }
        skip { next }
        { print }' "$f" > "$tmp" && mv "$tmp" "$f"
}

# ── Database manager (/web/database/...) ──────
#
# Create, drop, back up and restore every database, guarded only by the
# master password. Two locations, because Odoo answers the same pages under a
# language code (/en/web/database/backup) wherever the portal or website app
# is installed: the prefix one, and a regex for one leading path segment.
#
#   ODOO_LIST_DB=True    passed on to Odoo, throttled hard (10 a minute)
#   ODOO_LIST_DB=False   refused here as well (403). Odoo refuses every action
#                        by itself then, but it still serves the page and its
#                        forms, which is what a scanner reports.
#
# The switch is bash manage.sh (Database manager) and bash setup.sh; both
# re-render this config after changing it.
db_manager_open() { [ "$(_env_val ODOO_LIST_DB)" != False ]; }

_render_dbmgr_block() {  # _render_dbmgr_block [UPSTREAM [ZONE]]
    local up="${1:-odoo-backend}" zone="${2:-ephem_db_mgr}" loc
    for loc in '^~ /web/database/' '~ ^/[^/]+/web/database/'; do
        echo "    location $loc {"
        if ! db_manager_open; then
            echo '        # Closed (ODOO_LIST_DB=False in .env)'
            echo '        deny all;'
        fi
        echo "        limit_req zone=$zone burst=10 nodelay;"
        echo '        proxy_redirect off;'
        echo "        proxy_pass http://$up;"
        echo '    }'
    done
}

# Swap the database manager locations of FILE (the template) for the current
# ones. Fails (1) when the file has none.
_apply_dbmgr_block() {  # _apply_dbmgr_block FILE
    local f="$1" block tmp
    grep -q '^[[:space:]]*location[[:space:]]*\^~[[:space:]]*/web/database/' "$f" || return 1
    block="$(_render_dbmgr_block)"
    tmp="$(mktemp)"
    BLOCK="$block" awk '
        /^[[:space:]]*location[[:space:]]/ && index($0, "/web/database/") {
            if (!done) { print ENVIRON["BLOCK"]; done = 1 }
            skip = 1; next
        }
        skip && /^[[:space:]]*}[[:space:]]*$/ { skip = 0; next }
        skip { next }
        { print }' "$f" > "$tmp" && mv "$tmp" "$f"
}

# One HTTPS server block. Everything domain-specific is the server_name and
# the two certificate paths; the rest is identical for every tenant. The
# certificate is named by its folder under /etc/letsencrypt (cert_dir_for):
# live/NAME for a Let's Encrypt one, own/NAME for one of your own.
_render_https_block() {  # _render_https_block DOMAIN CERT-FOLDER MAX_UPLOAD
    local d="$1" lin="$2" max="$3"
    cat <<NGINXEOF

# ── $d ────────────────────────────────
server {
    listen 443 ssl;
    http2 on;
    server_name $d;
    server_tokens off;

    ssl_certificate     /etc/letsencrypt/$lin/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/$lin/privkey.pem;
    # Protocols, ciphers and sessions are set once for every server above.

    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
    add_header X-Frame-Options SAMEORIGIN always;
    add_header X-Content-Type-Options nosniff always;
    add_header Referrer-Policy strict-origin-when-cross-origin always;
    add_header Content-Security-Policy \$ephem_csp always;
    add_header Permissions-Policy "geolocation=(self), camera=(self), microphone=(self), payment=(), usb=()" always;
    add_header X-Permitted-Cross-Domain-Policies none always;
    # Odoo sends these two itself on some answers, with the same values; one
    # copy only, the one above, so no scanner reports a duplicate header.
    proxy_hide_header X-Content-Type-Options;
    proxy_hide_header X-Frame-Options;

    # The login session is never sent over plain HTTP and never readable by a
    # script, whatever Odoo itself decides. HttpOnly on this cookie only: the
    # web client reads the others (cids, tz, color_scheme, frontend_lang).
    # Every cookie is Secure, and SameSite=Lax said out loud (Odoo sets none,
    # so each browser fell back to its own default): sent when someone
    # follows a link here, never with a request another site makes on its own.
    proxy_cookie_flags session_id secure httponly samesite=lax;
    proxy_cookie_flags ~ secure samesite=lax;

    proxy_set_header X-Forwarded-Host  \$host;
    proxy_set_header X-Forwarded-For   \$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header X-Real-IP         \$remote_addr;

    client_max_body_size $max;
    # A client that stalls on the request headers, or stops sending a body,
    # is dropped (slowloris). Odoo's own slow work is the proxy_* timeouts.
    client_header_timeout 15s;
    client_body_timeout 60s;
    keepalive_timeout 30s;
    reset_timedout_connection on;
    proxy_read_timeout 720s;
    # Odoo is next door: a connection that is not made in seconds will not
    # be made (nginx stops at 75 s whatever is asked), so fail fast.
    proxy_connect_timeout 10s;
    proxy_send_timeout 720s;

    # Live updates. Each open browser holds one connection here for as long as
    # it is open, and Odoo serves all of them from a single process: without a
    # bound, one address opening a few hundred used up every connection that
    # process can hold and live updates stopped for everyone. 200 at a time
    # per address (an office behind one address: one per open browser), and
    # new ones no faster than any other request.
    location /websocket {
        limit_conn conn_limit 200;
        limit_req zone=ephem_limit burst=60 nodelay;
        proxy_pass http://odoo-chat;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$connection_upgrade;
        proxy_set_header X-Forwarded-Host  \$host;
        proxy_set_header X-Forwarded-For   \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header X-Real-IP         \$remote_addr;
    }

    # RPC endpoints: password auth with no login page and no CSRF — the
    # preferred credential-stuffing target. Odoo's own web client does not
    # use them, so blocking them does not affect normal browser use. Who may
    # call in is decided in .env, per domain (NGINX_RPC_OPEN) or server-wide
    # (NGINX_RPC_ALLOW), from bash manage.sh, Web access, RPC endpoints;
    # a hand edit here is lost on the next re-render.
    # One leading path segment is allowed for: with the portal or website
    # app, which every ePHEM database has, Odoo answers the same endpoints
    # under a language code (/en/xmlrpc/2/common), and those went round this
    # block. Its own limit on failed logins does not cover these endpoints.
$(_render_rpc_block "$d")

    # Slow down repeated login attempts (POST-only zone above). Password
    # reset and sign-up are the same kind of target (guessing, and mailing
    # strangers); /web/login also covers /web/login/totp, the 2FA code.
    # One leading path segment is allowed for: with the website app, Odoo
    # answers the same pages under a language code (/fr/web/login), and
    # those would otherwise go round this limit.
    location ~ ^/([^/]+/)?(web/login|web/session/authenticate|web/reset_password|web/signup) {
        limit_req zone=odoo_login burst=20 nodelay;
        proxy_redirect off;
        proxy_pass http://odoo-backend;
    }

    # The database manager, twice: ^~ so no regex location below can take a
    # URL under it, and the same pages under a language code
    # (/en/web/database/backup), which went round the throttle. Both are
    # closed here as well (403) once ODOO_LIST_DB=False in .env: Odoo then
    # refuses every action, but still serves the page and its forms.
$(_render_dbmgr_block)

    # With the website app this page lists the installed apps and their
    # versions to anyone.
    location ~ ^/([^/]+/)?website/info\$ {
        return 404;
    }

    location / {
        proxy_redirect off;
        proxy_pass http://odoo-backend;
        limit_req zone=ephem_limit burst=60 nodelay;
    }

    # Asset bundles and every module's static files (/<module>/static/...):
    # the same for every visitor. The browser keeps them as long as Odoo says
    # (a year for the bundles, whose URL changes with their content, a week
    # for the rest). They stay out of the general rate limit, so the burst of
    # files of a first visit never meets a 429 when an office shares one
    # address.
    location ^~ /web/assets/ {
        proxy_pass http://odoo-backend;
    }
    location ~ ^/[^/]+/static/ {
        proxy_pass http://odoo-backend;
    }

    # The local basemap, when this server downloaded one (bash manage.sh:
    # Local basemap). The maps read the .pmtiles file in byte ranges, dozens
    # per view, so nginx serves it from disk instead of passing each range to
    # an Odoo worker. It is an OpenStreetMap extract, public data, so it needs
    # no login. \`expires\` rather than add_header, which would drop the
    # server level security headers in this location.
    location ^~ /ephem/basemap/ {
        alias /srv/basemaps/;
        default_type application/octet-stream;
        expires 1d;
    }

    gzip on;
    gzip_types text/css text/less text/plain text/xml
               application/xml application/json application/javascript;
}
NGINXEOF
}

# ── Forwarded sites: domains of other servers ─
# This nginx holds the server's public address, so it can also be the way in
# to another application on the network (OpenHIM, a log viewer...): a domain
# of its own, a certificate of its own, and every request passed on to that
# machine. Kept in .env so that every re-render writes them again:
#   NGINX_FORWARDS=openhim.example.org=http://10.0.0.19:9000 logs.example.org=http://10.0.0.19:4000
# scripts/forward-site.sh adds and removes them (bash manage.sh, Web access).
# The address is an IPv4 one on purpose: nginx resolves a name in proxy_pass
# once, when it starts, and a name that does not resolve at that moment
# would keep nginx down, ePHEM with it.

valid_forward_url() {  # http(s)://IPv4[:port], nothing after it
    local o='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
    printf '%s' "$1" | grep -Eq "^https?://($o\.){3}$o(:[0-9]{1,5})?\$" || return 1
    local port="${1##*:}"
    case "$port" in //*) return 0 ;; esac   # no port given
    [ "$port" -ge 1 ] && [ "$port" -le 65535 ]
}

# NGINX_FORWARDS as "DOMAIN URL" lines. An entry that does not read right
# (a hand edit) is never left out without a word: it is named, and the
# status is 1, so a renderer refuses instead of dropping a site.
forwards_list() {
    local e d u rc=0 seen=" "
    for e in $(_env_val NGINX_FORWARDS); do
        d="${e%%=*}"; u="${e#*=}"
        if [ "$d" = "$e" ] || ! valid_domain "$d" || ! valid_forward_url "$u"; then
            echo -e "  ${RED}✗${NC} NGINX_FORWARDS in .env: '$e' is not DOMAIN=http://IPv4:PORT" >&2
            rc=1; continue
        fi
        case "$seen" in *" $d "*)
            echo -e "  ${RED}✗${NC} NGINX_FORWARDS in .env: $d is listed twice" >&2
            rc=1; continue ;;
        esac
        seen="$seen$d "
        printf '%s %s\n' "$d" "$u"
    done
    return "$rc"
}

forward_domains() { forwards_list 2>/dev/null | awk '{ print $1 }'; }
forward_url_of() {  # forward_url_of DOMAIN → its URL, or nothing and 1
    local d u
    while read -r d u; do [ "$d" = "$1" ] && { printf '%s' "$u"; return 0; }; done < <(forwards_list 2>/dev/null)
    return 1
}

# The forwarded domains nginx/active.conf serves now (the section after the
# marker render_active_conf writes).
forwards_live() {
    [ -f "$NGINX_ACTIVE" ] || return 0
    awk '
        /^# ── Forwarded sites/       { on = 1; next }
        /^# ── HTTP → HTTPS/          { on = 0 }
        /^[[:space:]]*#/            { next }
        on && /server_name/ { sub(/.*server_name[[:space:]]*/, ""); sub(/;.*/, ""); print }' "$NGINX_ACTIVE"
}

_render_forward_block() {  # _render_forward_block DOMAIN CERT-FOLDER URL MAX_UPLOAD
    local d="$1" lin="$2" url="$3" max="$4"
    cat <<NGINXEOF

# ── $d → $url ────────────────────────────────
server {
    listen 443 ssl;
    http2 on;
    server_name $d;
    server_tokens off;

    ssl_certificate     /etc/letsencrypt/$lin/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/$lin/privkey.pem;

    # HTTPS only, from now on, for this name. The other security headers are
    # the other application's to send: ePHEM's would break pages it does not
    # know (frames, scripts from elsewhere).
    add_header Strict-Transport-Security "max-age=31536000" always;

    client_max_body_size $max;
    client_header_timeout 15s;
    client_body_timeout 60s;
    keepalive_timeout 30s;
    reset_timedout_connection on;

    # Everything as it comes, to the other machine. Authorization, the
    # WWW-Authenticate answer and that application's own error pages pass
    # unchanged (nginx's defaults). No rate limit: such sites are often
    # APIs that other systems call many times a second.
    location / {
        proxy_pass $url;
        proxy_http_version 1.1;
        proxy_set_header Upgrade           \$http_upgrade;
        proxy_set_header Connection        \$connection_upgrade;
        proxy_set_header Host              \$host;
        proxy_set_header X-Real-IP         \$remote_addr;
        proxy_set_header X-Forwarded-For   \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header X-Forwarded-Host  \$host;
        proxy_connect_timeout 10s;
        proxy_send_timeout 300s;
        proxy_read_timeout 300s;
    }
}
NGINXEOF
}

# ── Key exchange: which group each client gets ─
# X25519MLKEM768 is the post-quantum hybrid key exchange of TLS 1.3 (ML-KEM
# with X25519). With it, traffic somebody records today stays closed to them
# when they have a quantum computer later, and it stays closed as long as
# one of its two halves holds. Current browsers offer it.
#
# For a client that does not offer it, the order matters since December
# 2026: the advisories of that month ask to leave the 256-bit elliptic
# curves (X25519, P-256) and keep P-384 until everything is post-quantum
# (HARDENING.md, section 5f). So the list is, best first:
#
#   X25519MLKEM768 / secp384r1 / X25519:prime256v1
#
# The slashes are the groups of OpenSSL 3.5: nginx takes a key exchange from
# the first group the client knows anything of, and asks the client again
# when it had guessed a later one. A plain list with colons does not do
# that: there the client's first guess wins, which is X25519 for nearly
# every client, whatever stands first (tried against nginx 1.26 and 1.31).
# The 256-bit curves stay last, for a client that knows nothing else: nobody
# is locked out.
#
# An nginx whose OpenSSL is older than 3.5 knows neither the post-quantum
# name nor the slashes, and refuses the whole config for either. So the
# nginx that will load the config is asked first, with a config of one
# server that names the list and nothing else (ssl_reject_handshake: no
# certificate needed). A running nginx is asked in its own container, a
# stopped one through its image. No answer counts as no. /tmp is the
# container's own scratch space. Such an nginx gets the plain list: with the
# server's order preferred (ssl_prefer_server_ciphers on, below) its TLS 1.2
# clients land on P-384 too, its TLS 1.3 clients stay on their first guess,
# and the Security check says to update nginx.
#
# EPHEM_NGINX_PQ=yes or no skips the question: for the test suite.
TLS_GROUP_PQ="X25519MLKEM768"
TLS_GROUP_BRIDGE="secp384r1"
TLS_GROUPS_LAST="X25519:prime256v1"
TLS_GROUPS_BEST="$TLS_GROUP_PQ/$TLS_GROUP_BRIDGE/$TLS_GROUPS_LAST"      # OpenSSL 3.5 or later
TLS_GROUPS_PQ_PLAIN="$TLS_GROUP_PQ:$TLS_GROUP_BRIDGE:$TLS_GROUPS_LAST"  # the name known, the slashes not
TLS_GROUPS_CLASSIC="$TLS_GROUP_BRIDGE:$TLS_GROUPS_LAST"                 # an older nginx

nginx_takes_groups() {  # nginx_takes_groups LIST → 0 when this server's nginx loads a config with it
    case "${EPHEM_NGINX_PQ:-}" in
        yes) return 0 ;;
        no)  case "$1" in *"$TLS_GROUP_PQ"*|*/*) return 1 ;; *) return 0 ;; esac ;;
    esac
    local conf run
    conf="pid /tmp/ephem-pq.pid; error_log stderr; events {} http { server { listen 127.0.0.1:65443 ssl; ssl_reject_handshake on; ssl_ecdh_curve $1; } }"
    # shellcheck disable=SC2016  # $1 and $f are for the shell in the container
    run='f=/tmp/ephem-pq.conf; printf "%s\n" "$1" > "$f" && nginx -t -q -c "$f"; rc=$?; rm -f "$f" /tmp/ephem-pq.pid; exit $rc'
    if [ "$(nginx_state)" = running ]; then
        dc exec -T nginx sh -c "$run" sh "$conf" </dev/null >/dev/null 2>&1
    else
        dc run --rm --no-deps -T --entrypoint sh nginx -c "$run" sh "$conf" </dev/null >/dev/null 2>&1
    fi
}

nginx_knows_pq() { nginx_takes_groups "$TLS_GROUP_PQ"; }

tls_groups() {  # → the list for ssl_ecdh_curve: the best one this server's nginx takes
    local list
    for list in "$TLS_GROUPS_BEST" "$TLS_GROUPS_PQ_PLAIN"; do
        if nginx_takes_groups "$list"; then echo "$list"; return 0; fi
    done
    echo "$TLS_GROUPS_CLASSIC"
}

# The list in the config nginx serves from (the file, no container asked).
tls_groups_in_conf() {
    awk '$1 == "ssl_ecdh_curve" { sub(/;.*/, "", $2); print $2; exit }' "$NGINX_ACTIVE" 2>/dev/null
}

# Is the post-quantum group in that list?
tls_pq_in_conf() {
    case ":$(tls_groups_in_conf | tr '/' ':'):" in *":$TLS_GROUP_PQ:"*) return 0 ;; esac
    return 1
}

# Write the config again when its key exchange line is not the one this
# server's nginx should have: after nginx itself changed (a new image), or
# after an update of these scripts changed the list. Nothing is touched on a
# server without HTTPS, or when the line is already right.
tls_groups_catch_up() {
    nginx_in_use >/dev/null 2>&1 || return 0
    ssl_is_configured || return 0
    local has want
    has="$(tls_groups_in_conf)"; want="$(tls_groups)"
    [ "$has" = "$want" ] && return 0
    case "$has|$want" in
        *"$TLS_GROUP_PQ"*"|"*"$TLS_GROUP_PQ"*)
            echo -e "  ${CYAN}→${NC} The key exchange line of the nginx config is an older one (P-384 now goes before the 256-bit curves): writing its config again" ;;
        *"|"*"$TLS_GROUP_PQ"*)
            echo -e "  ${CYAN}→${NC} This nginx knows the post-quantum key exchange ($TLS_GROUP_PQ): writing its config again" ;;
        *"$TLS_GROUP_PQ"*"|"*)
            echo -e "  ${CYAN}→${NC} This nginx does not know the key exchange group its config names ($TLS_GROUP_PQ): writing its config again" ;;
        *)
            echo -e "  ${CYAN}→${NC} The key exchange line of the nginx config is an older one (P-384 now goes first): writing its config again" ;;
    esac
    rerender_active_conf
}

# ── Encryption from before ────────────────────
# A git pull changes these scripts, not the server: what was set up before
# stays as it was until somebody applies the newer way. What can be behind,
# each found without changing anything:
#
#   nginx-image    the server's nginx is too old for the key exchange list
#                  of today (OpenSSL older than 3.5): a newer image is needed
#   nginx-conf     the nginx config was written before: its key exchange
#                  line is not the one this nginx should have
#   renewal-loop   the certbot container still runs the renewal of before
#   cert NAME      a Let's Encrypt certificate nginx serves, with a key on a
#                  256-bit curve
#
# and what only a person can change, which is named and never touched:
#
#   own NAME       a certificate of your own that nginx serves, with such a key
#   backup-key     backups encrypted to a classic age key
#
# enc_pending prints them, one "KIND <TAB> NAME" a line, and
# scripts/encryption-update.sh applies the first four. That script is update
# 1 of this server's setup (scripts/updates/, scripts/server-update.sh).

enc_pending() {  # → the lines above; 2 when the server could not be asked (Docker down, no nginx image)
    local want has dir lin
    case "$(_env_val SERVER_ACCESS)" in direct|proxy) return 0 ;; esac
    ssl_is_configured || return 0
    want="$(tls_groups)"
    if [ "$want" != "$TLS_GROUPS_BEST" ]; then
        # No answer counts as no (nginx_takes_groups). Before nginx is called
        # too old: the same question with the list every nginx takes. Refused
        # as well means that nobody answered.
        nginx_takes_groups "$TLS_GROUPS_CLASSIC" || return 2
        printf 'nginx-image\t\n'
    fi
    has="$(tls_groups_in_conf)"
    if [ "$has" != "$want" ]; then printf 'nginx-conf\t%s\n' "$has"; fi
    if certbot_loop_is_old; then printf 'renewal-loop\t\n'; fi
    # HTTPS is on, so there is at least one certificate: an empty scan is a
    # scan that did not run.
    certs_refresh
    [ -n "$EPHEM_CERTS_TABLE$EPHEM_OWN_TABLE" ] || return 2
    for dir in $(active_certs | cut -f2 | awk '!seen[$0]++'); do
        case "$dir" in
            live/*) lin="${dir#live/}"; if cert_key_is_256 "$(cert_key_of "$lin")"; then printf 'cert\t%s\n' "$lin"; fi ;;
            own/*)  lin="${dir#own/}";  if cert_key_is_256 "$(own_cert_key_of "$lin")"; then printf 'own\t%s\n' "$lin"; fi ;;
        esac
    done
    case "$(_env_val BACKUP_AGE_RECIPIENT)" in
        ""|age1pq1*) ;;
        *)           printf 'backup-key\t\n' ;;
    esac
    return 0
}

# Of such lines on stdin, the ones scripts/encryption-update.sh applies.
enc_todo() { awk -F'\t' '$1 == "nginx-image" || $1 == "nginx-conf" || $1 == "renewal-loop" || $1 == "cert"'; }

# Write nginx/active.conf from scratch for exactly these domains.
# Each domain is served by its own certificate when it has one; a domain
# still riding a shared certificate keeps using it. A domain with no
# certificate at all is skipped loudly — nginx refuses to start otherwise.
render_active_conf() {  # render_active_conf DOMAIN...
    local domains=("$@") max d u lin rendered=0 fwd
    [ ${#domains[@]} -eq 0 ] && { echo -e "${RED}✗${NC} render_active_conf: no domains"; return 1; }
    # The forwarded sites (NGINX_FORWARDS) come along on every render. One
    # that does not read right stops it: nothing is changed.
    if ! fwd="$(forwards_list)"; then
        echo -e "  ${RED}✗${NC} Nothing was changed: fix NGINX_FORWARDS in .env (or bash scripts/forward-site.sh list)."
        return 1
    fi
    local fwd_domains=()
    [ -n "$fwd" ] && mapfile -t fwd_domains < <(printf '%s\n' "$fwd" | awk '{ print $1 }')
    max="$(max_upload)"
    local groups; groups="$(tls_groups)"

    local tmp; tmp="$(mktemp)"
    cat > "$tmp" <<NGINXEOF
# ──────────────────────────────────────────────
# GENERATED FILE — do not edit by hand.
# Written by scripts/ssl-setup.sh, add-domain.sh, remove-domain.sh,
# split-certs.sh and manage.sh (via scripts/nginx-lib.sh). Any manual change
# is lost the next time a domain is added or removed or a setting changes;
# the settings themselves live in .env (NGINX_MAX_UPLOAD, NGINX_RPC_ALLOW,
# NGINX_RPC_OPEN).
#
# Generated: $(date '+%Y-%m-%d %H:%M:%S')
# Domains:   ${domains[*]}
# Forwarded: ${fwd_domains[*]:-(none)}  (NGINX_FORWARDS: sites of other servers)
# ──────────────────────────────────────────────

# ── Rate Limiting ──────────────────────────────
# General zone: DoS mitigation only, sized for a real Odoo login (dozens of
# parallel images/RPCs; 10r/s burst 20 measurably 429'd half of them). The
# credential zones below stay strict, they are the actual protection.
limit_req_zone \$binary_remote_addr zone=ephem_limit:10m rate=30r/s;
limit_conn_zone \$binary_remote_addr zone=conn_limit:10m;
# The database manager is protected only by the Odoo master password — throttle
# it hard so the password can't be brute-forced. Normal use is a handful of
# requests; also set ODOO_LIST_DB=False in .env once your databases exist.
limit_req_zone \$binary_remote_addr zone=ephem_db_mgr:10m rate=10r/m;
# Throttle ONLY credential submissions (POST). Requests with an empty limit
# key are not counted, so GETs of the login page are never limited — which
# matters when a whole office shares one public address.
map \$request_method \$odoo_login_limit_key {
    default "";
    POST    \$binary_remote_addr;
}
limit_req_zone \$odoo_login_limit_key zone=odoo_login:10m rate=30r/m;
limit_req_status 429;
# The same answer when one address holds too many live update connections.
limit_conn_status 429;

# ── Upstreams ─────────────────────────────────
upstream odoo-backend {
    server odoo:8069;
}
upstream odoo-chat {
    server odoo:8072;
}

map \$http_upgrade \$connection_upgrade {
    default upgrade;
    ''      close;
}

# Odoo sends its own Content-Security-Policy on pages (frame-ancestors) and on
# files (default-src 'none', which stops an uploaded HTML or SVG file from
# running scripts). Ours goes only on answers that carry none, so there is one
# policy per answer and Odoo's file policy is never replaced. An empty value
# adds no header.
map \$upstream_http_content_security_policy \$ephem_csp {
    ""      "frame-ancestors 'self'";
    default "";
}

# ── TLS, for every HTTPS server below ─────────
# One place, in the http context, so the catch-all server and each domain
# negotiate alike (a connection is set up before nginx knows which server
# it is for). TLS 1.2 with forward secrecy and AEAD ciphers only (the list
# of Mozilla "intermediate"); TLS 1.3 uses its own fixed suites. The
# server's order counts (prefer_server_ciphers on): that is what lets a
# TLS 1.2 client be given P-384 below, and it is why the 256-bit ciphers
# stand first. Every cipher of the list is a sound one.
ssl_protocols TLSv1.2 TLSv1.3;
ssl_ciphers ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256;
ssl_prefer_server_ciphers on;
# Key exchange, best first. X25519MLKEM768 is the post-quantum hybrid: what
# is recorded today stays closed to a quantum computer later. A browser
# that offers it gets it. Any other client gets P-384 (secp384r1), and a
# 256-bit curve (X25519, P-256) only when it knows nothing else: those are
# the curves the advisories of December 2026 ask to leave. The slashes make
# that order hold whatever the client guessed first; they and the first
# name are written only when this server's nginx knows them (OpenSSL 3.5
# or later). bash setup.sh writes this file again after nginx was updated.
ssl_ecdh_curve ${groups};
ssl_session_cache shared:SSL:10m;
ssl_session_timeout 1d;
ssl_session_tickets off;

# ── Port 80 for a name that is not ours: the ACME challenge only ──
# default_server, so a domain being added answers the Let's Encrypt check
# before it has an HTTPS block of its own. Anything else asked by IP address
# or under a name this server does not serve gets no answer at all. (The
# redirect to HTTPS used to live here and repeated whatever Host a request
# carried; it is now at the end of this file, for our own domains only.)
server {
    listen 80 default_server;
    server_name _;
    server_tokens off;

    location /.well-known/acme-challenge/ {
        root /var/www/certbot;
    }

    location / {
        return 444;
    }
}

# ── Anything on 443 that is not one of our domains ──
# Without this, the first domain below answers for every name and for the
# bare IP address: it hands its certificate (and so the tenant's name) to
# any scanner, and passes a forged Host header on to Odoo. A handshake for an
# unknown name is refused outright; a request whose Host does not match
# the name it connected with (the handshake already done for a real domain)
# gets no answer at all.
server {
    listen 443 ssl default_server;
    server_name _;
    server_tokens off;
    ssl_reject_handshake on;
    return 444;
}
NGINXEOF

    # Refuse to write a config that serves fewer domains than asked for. A
    # certificate this code cannot see (an unreadable volume, a certbot
    # output format it does not understand) would otherwise silently take
    # tenants offline — the failure that must never happen here.
    local missing=()
    for d in "${domains[@]}" "${fwd_domains[@]:-}"; do
        [ -n "$d" ] || continue
        cert_dir_for "$d" >/dev/null || missing+=("$d")
    done
    if [ ${#missing[@]} -gt 0 ] && [ "${EPHEM_ALLOW_DROP:-0}" != "1" ]; then
        rm -f "$tmp"
        echo -e "  ${RED}✗${NC} No certificate found for: ${missing[*]}"
        echo -e "  ${RED}✗${NC} Nothing was changed — nginx keeps serving every domain it serves now."
        echo "     Certificates this server can see:"
        { cert_lineages; own_certs | sed 's/$/   (your own)/'; } | sed 's/^/       • /' | grep . \
            || echo "       (none — could the certbot container not start?)"
        echo "     Fix the certificate, or drop those domains deliberately with:"
        echo "       EPHEM_ALLOW_DROP=1 <the same command>"
        return 1
    fi

    local served=()
    for d in "${domains[@]}"; do
        # A forwarded site is written below, as one, never as an ePHEM domain.
        in_list "$d" "${fwd_domains[@]:-}" && continue
        if ! lin="$(cert_dir_for "$d")"; then
            echo -e "  ${YELLOW}!${NC} $d has no certificate — dropped (EPHEM_ALLOW_DROP=1)"
            continue
        fi
        _render_https_block "$d" "$lin" "$max" >> "$tmp"
        served+=("$d")
        rendered=$((rendered + 1))
    done

    if [ "$rendered" -eq 0 ]; then
        rm -f "$tmp"
        echo -e "  ${RED}✗${NC} No domain had a usable certificate — nginx config left untouched."
        return 1
    fi

    # Sites of other servers, after ePHEM's own: active_domains stops at the
    # marker line, so they are never taken for a domain of ePHEM.
    if [ -n "$fwd" ]; then
        printf '\n# ── Forwarded sites: domains of other servers (NGINX_FORWARDS in .env) ──\n' >> "$tmp"
        while read -r d u; do
            if ! lin="$(cert_dir_for "$d")"; then
                echo -e "  ${YELLOW}!${NC} $d (forwarded) has no certificate — dropped (EPHEM_ALLOW_DROP=1)"
                continue
            fi
            _render_forward_block "$d" "$lin" "$u" "$max" >> "$tmp"
            served+=("$d")
        done <<< "$fwd"
    fi

    # Plain HTTP for the domains served above: on to HTTPS, same name. Last in
    # the file, so the first server_name a reader meets is an HTTPS one.
    cat >> "$tmp" <<NGINXEOF

# ── HTTP → HTTPS, for the domains above only ──
server {
    listen 80;
    server_name ${served[*]};
    server_tokens off;

    location /.well-known/acme-challenge/ {
        root /var/www/certbot;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}
NGINXEOF

    _install_active_conf "$tmp"
}

# Put a rendered file in place of nginx/active.conf, keeping the .bak that
# nginx_apply rolls back to. Written INTO the existing file (cp), never
# renamed over it (mv): docker mounts a single file by inode, so a container
# started on the old inode keeps reading it after a rename, and `nginx -s
# reload` would then test and load the previous config. That is why an
# earlier version needed a container restart before a change showed.
_install_active_conf() {  # _install_active_conf TMPFILE
    [ -f "$NGINX_ACTIVE" ] && cp "$NGINX_ACTIVE" "$NGINX_ACTIVE.bak"
    cp "$1" "$NGINX_ACTIVE" && rm -f "$1"
    chmod 644 "$NGINX_ACTIVE"
}

# Write nginx/active.conf for a server WITHOUT HTTPS: the template with the
# .env settings applied (upload limit, RPC access). A bare copy of the
# template would silently reset both. Used when the last domain is removed,
# when ssl-setup.sh has to fall back, and when a setting changes on an
# HTTP-only server.
render_http_only_conf() {
    local tmp max
    if [ -n "$(forward_domains)" ]; then
        echo -e "  ${YELLOW}!${NC} The forwarded sites ($(forward_domains | xargs)) need HTTPS here too: they are"
        echo "     off until ePHEM has a domain again, and come back with it (NGINX_FORWARDS keeps them)."
    fi
    max="$(max_upload)"
    tmp="$(mktemp)"
    if ! sed "s|client_max_body_size[[:space:]]*[0-9]*[MmGg];|client_max_body_size ${max};|g" \
            "$NGINX_TEMPLATE" > "$tmp"; then
        rm -f "$tmp"
        echo -e "  ${RED}✗${NC} Could not read $NGINX_TEMPLATE"
        return 1
    fi
    if ! _apply_rpc_block "$tmp"; then
        rm -f "$tmp"
        echo -e "  ${RED}✗${NC} nginx/default.conf has no RPC block. Is the repo up to date? (git pull)"
        return 1
    fi
    if ! _apply_dbmgr_block "$tmp"; then
        rm -f "$tmp"
        echo -e "  ${RED}✗${NC} nginx/default.conf has no database manager block. Is the repo up to date? (git pull)"
        return 1
    fi
    _install_active_conf "$tmp"
}

# Re-render the live config as it is (same domains, or HTTP-only), picking
# up the current .env settings, then reload. What a settings change needs.
#
# Two independent signs of HTTPS are checked: an ssl_certificate line, and
# any 443 server block with names. Either one selects the HTTPS renderer.
# The HTTP-only template is written only over a config that shows neither,
# because writing it over an HTTPS config would take every tenant off HTTPS.
rerender_active_conf() {
    local domains=()
    mapfile -t domains < <(active_domains)
    if ssl_is_configured || [ ${#domains[@]} -gt 0 ]; then
        if [ ${#domains[@]} -eq 0 ]; then
            echo -e "  ${RED}✗${NC} The HTTPS config lists no domains; nothing was re-rendered."
            return 1
        fi
        certs_refresh
        render_active_conf "${domains[@]}" || return 1
    else
        render_http_only_conf || return 1
    fi
    nginx_apply
}

# ── Proxy mode: the config for the nginx on the other machine ──
#
# SERVER_ACCESS=proxy: this server runs Odoo only, and an nginx on another
# machine (often a ministry's edge proxy, run by someone else) holds the
# domain and its certificate. That nginx is not ours to change, so this
# writes the config it needs into nginx/proxy/DOMAIN.conf, to copy there.
# It carries the protections of the nginx this stack runs itself, from the
# same .env settings (NGINX_MAX_UPLOAD, NGINX_RPC_ALLOW, NGINX_RPC_OPEN), and
# closes the database manager outright: databases are managed from manage.sh
# on this server.
#
# What differs from active.conf, and why:
#   names    that nginx serves other sites too, so every zone, upstream, map,
#            cache and log format carries a prefix made from the domain
#   headers  Host is the domain, and X-Forwarded-For is set to the client's
#            address rather than appended to: that nginx is the edge, nothing
#            a client writes into the header counts
#   cookies  Secure is added with proxy_cookie_path, which every nginx
#            version knows (proxy_cookie_flags needs 1.19.3, and Ubuntu 20.04
#            ships 1.18)
#   cache    the asset bundles and module static files are kept at the proxy:
#            across a network, every file of a first visit would otherwise
#            cross to Odoo again. Never /web/image or /web/content, which
#            answer under access rules
#   http2    the `listen ... http2` form, which every version still in use
#            accepts (1.25.1 and later only warn)
#
# PROXY_DOMAIN names the site and PROXY_BIND_HOST is the address of this
# server where Odoo answers it (8069 web, 8072 live updates), both in .env.

proxy_conf_path() {  # proxy_conf_path DOMAIN
    printf '%s/nginx/proxy/%s.conf' "$EPHEM_ROOT" "$1"
}

valid_ipv4() {  # a single IPv4 address, no prefix
    local o='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
    printf '%s' "$1" | grep -Eq "^($o\.){3}$o\$"
}

# Writes nginx/proxy/$PROXY_DOMAIN.conf (nginx) and, next to it,
# $PROXY_DOMAIN.apache.conf (Apache) from .env: the proxy machine takes the
# one for what it runs. Refuses (1), writing nothing, when the domain or the
# address is missing or malformed: both end up inside the configs.
render_proxy_conf() {
    local d bind max p rpc f tmp
    d="$(_env_val PROXY_DOMAIN)"; bind="$(_env_val PROXY_BIND_HOST)"
    if ! valid_domain "$d"; then
        echo -e "  ${RED}✗${NC} PROXY_DOMAIN in .env is '${d}': the domain the proxy serves is needed (e.g. ephem.health.gov.xx)."
        return 1
    fi
    if ! valid_ipv4 "$bind" || [ "$bind" = 0.0.0.0 ]; then
        echo -e "  ${RED}✗${NC} PROXY_BIND_HOST in .env is '${bind}': the IPv4 address of this server the proxy connects to is needed."
        return 1
    fi
    max="$(max_upload)"
    p="ephem_$(printf '%s' "$d" | tr -c 'A-Za-z0-9' '_')"
    rpc="$(_render_rpc_block "$d" "${p}_odoo" "${p}_general")"
    f="$(proxy_conf_path "$d")"
    mkdir -p "$(dirname "$f")"
    tmp="$(mktemp)"
    # The values are checked above and hold no sed or awk metacharacter that
    # matters here (letters, digits, dots, hyphens, a size like 100M).
    _proxy_conf_template \
        | sed -e "s|@D@|$d|g" -e "s|@P@|$p|g" -e "s|@BIND@|$bind|g" -e "s|@MAX@|$max|g" \
              -e "s|@DATE@|$(date '+%Y-%m-%d %H:%M')|g" \
        | awk -v block="$rpc" '$0 == "@RPC@" { print block; next } { print }' > "$tmp"
    cp "$tmp" "$f" && rm -f "$tmp" && chmod 644 "$f" || return 1
    # The same settings for an Apache.
    rpc="$(_render_rpc_block_apache "$d")"
    f="$(proxy_conf_path_apache "$d")"
    tmp="$(mktemp)"
    _proxy_conf_template_apache \
        | sed -e "s|@D@|$d|g" -e "s|@P@|$p|g" -e "s|@BIND@|$bind|g" -e "s|@MAX@|$max|g" \
              -e "s|@MAXBYTES@|$(_max_upload_bytes "$max")|g" \
              -e "s|@DATE@|$(date '+%Y-%m-%d %H:%M')|g" \
        | BLOCK="$rpc" awk '$0 == "@RPC@" { print ENVIRON["BLOCK"]; next } { print }' > "$tmp"
    cp "$tmp" "$f" && rm -f "$tmp" && chmod 644 "$f" || return 1
}

# The config with @placeholders@, in a quoted heredoc so that every nginx
# $variable stays as written (no backslash before each one).
_proxy_conf_template() {
    cat <<'PROXYEOF'
# ──────────────────────────────────────────────
# @D@: the nginx in front of ePHEM (Odoo 18) on @BIND@
# (ephem-deploy, SERVER_ACCESS=proxy). On another machine, or on the Odoo
# server itself when that address is 127.0.0.1.
#
# GENERATED by ephem-deploy on the Odoo server, @DATE@. Its settings live in
# that server's .env (PROXY_DOMAIN, PROXY_BIND_HOST, NGINX_MAX_UPLOAD,
# NGINX_RPC_ALLOW, NGINX_RPC_OPEN) and bash manage.sh rewrites this file when
# one changes. Edit there and copy the file again; a hand edit here is lost.
#
# For a proxy that is nginx. One that is Apache takes
# @D@.apache.conf, written next to this file. Use one of the two, never both.
#
# What this machine must reach on the Odoo server:
#   @BIND@ port 8069   the site itself
#   @BIND@ port 8072   chat, notifications and live updates (/websocket)
# Both, or the site opens and the chat stays silent.
#
# Install on the machine that runs the proxy:
#   sudo nginx -v           (1.25.1 or newer: see the note on listen below)
#   sudo cp @D@.conf /etc/nginx/sites-available/@D@
#   sudo ln -sf /etc/nginx/sites-available/@D@ /etc/nginx/sites-enabled/@D@
#   sudo mkdir -p /var/cache/nginx/@P@ && sudo chown www-data: /var/cache/nginx/@P@
#   sudo nginx -t && sudo systemctl reload nginx
# Keep a copy of the file it replaces outside /etc/nginx, where no include
# picks it up. The certificate is expected where certbot puts it
# (/etc/letsencrypt/live/@D@/); change the two ssl_certificate lines if this
# machine keeps it elsewhere. After the first install: sudo certbot renew --dry-run
#
# Everything above the first server block sits in nginx's http context,
# shared with every other site on that nginx, so every name starts with @P@.
# Never add an add_header inside a location below: nginx then drops every
# security header of the server block for that location.
# ──────────────────────────────────────────────

# Timing in the access log: urt = the time Odoo took, rt = the whole request.
# A slow page with a small urt is the network or the browser, a large urt is
# Odoo. ucs = HIT or MISS of the static cache below.
log_format @P@_timing '$remote_addr [$time_local] "$request" $status $body_bytes_sent '
                      'rt=$request_time urt=$upstream_response_time ucs=$upstream_cache_status '
                      '"$http_referer" "$http_user_agent"';

# ── Rate limiting ─────────────────────────────
# General zone: protection against floods only. One Odoo screen fires dozens
# of requests at once, so it is generous; the login zone is the real
# protection. Both count per client address: if every user reaches this
# nginx through one NAT address, they count as one.
limit_req_zone $binary_remote_addr zone=@P@_general:10m rate=30r/s;
# Only credential submissions (POST) count. GETs of the login page never do,
# which matters when a whole office shares one public address.
map $request_method $@P@_login_key {
    default "";
    POST    $binary_remote_addr;
}
limit_req_zone $@P@_login_key zone=@P@_login:10m rate=30r/m;
# Live update connections held open at once, per client address (see /websocket).
limit_conn_zone $binary_remote_addr zone=@P@_conn:10m;

# ── Odoo ──────────────────────────────────────
# No upstream keepalive on purpose: Odoo's web workers close the connection
# after every answer, so a pool would never fill.
upstream @P@_odoo {
    server @BIND@:8069;
}
# The live update websocket (Odoo's gevent_port, served when workers > 0).
upstream @P@_odoo_ws {
    server @BIND@:8072;
}

map $http_upgrade $@P@_connection_upgrade {
    default upgrade;
    ''      close;
}

# Odoo sends its own Content-Security-Policy on pages (frame-ancestors) and on
# files (default-src 'none', which stops an uploaded HTML or SVG file from
# running scripts). Ours goes only on answers that carry none, so there is one
# policy per answer and Odoo's file policy is never replaced. An empty value
# adds no header.
map $upstream_http_content_security_policy $@P@_csp {
    ""      "frame-ancestors 'self'";
    default "";
}

# Copies of the asset bundles and module static files only (see below).
proxy_cache_path /var/cache/nginx/@P@ levels=1:2 keys_zone=@P@_static:10m
                 max_size=1g inactive=7d use_temp_path=off;

# ── HTTP: redirect only ───────────────────────
server {
    listen 80;
    listen [::]:80;
    server_name @D@;
    server_tokens off;

    return 301 https://@D@$request_uri;
}

# ── HTTPS ─────────────────────────────────────
server {
    # nginx 1.25.1 or newer: write `listen 443 ssl;` and add `http2 on;` (the
    # form below still works there, nginx -t only warns).
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name @D@;
    server_tokens off;

    ssl_certificate /etc/letsencrypt/live/@D@/fullchain.pem; # managed by Certbot
    ssl_certificate_key /etc/letsencrypt/live/@D@/privkey.pem; # managed by Certbot

    # Mozilla "intermediate": TLS 1.2 with forward secrecy and AEAD ciphers
    # only, TLS 1.3 with its own fixed suites; the client picks among them.
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305;
    ssl_prefer_server_ciphers off;
    # Key exchange: left to this machine's OpenSSL (no ssl_ecdh_curve line).
    # With OpenSSL 3.5 or later nginx then offers the post-quantum hybrid
    # X25519MLKEM768 by itself, and X25519 to a client that does not know it.
    # An older OpenSSL offers X25519 only, and would refuse a config that
    # names the new group. Which one this machine has: openssl version
    # P-384 in place of X25519 for a client without the hybrid (the
    # advisories of December 2026 ask to leave the 256-bit curves) takes
    # two lines here, with OpenSSL 3.5 or later only: they are in the
    # ePHEM repository, HARDENING.md, section 5f.
    # A resumed TLS session skips most of the handshake: one round trip less
    # per reconnect, which counts on slow links.
    ssl_session_cache shared:@P@_ssl:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;

    # ── Security headers ──────────────────────
    # HSTS: browsers never try plain HTTP again for a year, so the session
    # cookie and the tokens in emailed links cannot leak on a first hop over
    # port 80. includeSubDomains left out: names under this one are not ours
    # to promise.
    add_header Strict-Transport-Security "max-age=31536000" always;
    add_header X-Frame-Options SAMEORIGIN always;
    add_header X-Content-Type-Options nosniff always;
    add_header Referrer-Policy strict-origin-when-cross-origin always;
    add_header Content-Security-Policy $@P@_csp always;
    add_header Permissions-Policy "geolocation=(self), camera=(self), microphone=(self), payment=(), usb=()" always;
    add_header X-Permitted-Cross-Domain-Policies none always;
    # Odoo sends these two itself on some answers, with the same values; one
    # copy only, the one above, so no scanner reports a duplicate header.
    proxy_hide_header X-Content-Type-Options;
    proxy_hide_header X-Frame-Options;
    # Odoo 18 never marks its cookies Secure and sets no SameSite
    # (session_id is already HttpOnly). This adds both to every cookie it sets
    # on path /, which is all of them. Lax: sent when someone follows a link
    # to the site, never with a request another site makes on its own.
    proxy_cookie_path / "/; Secure; SameSite=Lax";

    # ── To Odoo ───────────────────────────────
    # X-Forwarded-Host is what makes Odoo apply proxy_mode: without it Odoo
    # ignores every X-Forwarded header, sees all users as this nginx's address
    # and believes the site is plain HTTP.
    proxy_set_header Host              $host;
    proxy_set_header X-Forwarded-Host  $host;
    proxy_set_header X-Forwarded-Proto https;
    proxy_set_header X-Forwarded-For   $remote_addr;
    proxy_set_header X-Real-IP         $remote_addr;
    proxy_redirect off;

    # nginx takes the whole answer quickly and feeds it to a slow client
    # itself, so an Odoo worker is free in milliseconds instead of waiting on
    # a phone on 3G. Bigger buffers keep large JSON answers in memory.
    proxy_buffering on;
    proxy_buffers 16 64k;
    proxy_buffer_size 16k;

    client_max_body_size @MAX@;
    # A client that stalls on its headers or stops sending a body is dropped
    # (slowloris). Odoo's own slow work (reports, imports) is the proxy_*
    # timeouts.
    client_header_timeout 15s;
    client_body_timeout 60s;
    send_timeout 60s;
    keepalive_timeout 75s;
    reset_timedout_connection on;
    # Fail fast when Odoo is not there; wait long when it is busy working.
    proxy_connect_timeout 10s;
    proxy_send_timeout 720s;
    proxy_read_timeout 720s;

    limit_req_status 429;
    limit_conn_status 429;

    access_log /var/log/nginx/@D@.access.log @P@_timing;
    error_log  /var/log/nginx/@D@.error.log warn;

    gzip on;
    gzip_comp_level 5;
    gzip_min_length 1024;
    gzip_proxied any;
    gzip_vary on;
    gzip_types text/plain text/css text/xml text/javascript
               application/javascript application/json application/xml image/svg+xml;

    # ── Live updates (bus, chat, notifications) ──
    # A location with its own proxy_set_header inherits none of the server
    # ones, so they are all repeated here.
    # Each open browser holds one connection here for as long as it is open,
    # and Odoo serves all of them from a single process: without a bound, one
    # address opening a few hundred used up every connection that process can
    # hold and live updates stopped for everyone. 200 at a time per address,
    # and new ones no faster than any other request.
    location /websocket {
        limit_conn @P@_conn 200;
        limit_req zone=@P@_general burst=60 nodelay;
        proxy_pass http://@P@_odoo_ws;
        proxy_http_version 1.1;
        proxy_set_header Upgrade           $http_upgrade;
        proxy_set_header Connection        $@P@_connection_upgrade;
        proxy_set_header Host              $host;
        proxy_set_header X-Forwarded-Host  $host;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header X-Forwarded-For   $remote_addr;
        proxy_set_header X-Real-IP         $remote_addr;
    }

    # ── RPC endpoints ─────────────────────────
    # Password login with no login page and no CSRF token: the favourite
    # target of credential stuffing. The Odoo web client never uses them.
    # Opened per address from manage.sh on the Odoo server (Web access, RPC
    # endpoints), which rewrites this file.
    # One leading path segment is allowed for, here and in the locations
    # after this one: with the portal or website app, which every ePHEM
    # database has, Odoo answers the same pages under a language code
    # (/en/xmlrpc/2/common, /en/web/database/backup).
@RPC@

    # ── Database manager: closed ──────────────
    # Create, drop, back up (the whole database with its files) and restore,
    # guarded only by the master password. From the internet it has no use:
    # manage.sh on the Odoo server does all of this (Databases and backups).
    # ^~ so no regex location below can take a URL under it.
    location ^~ /web/database/ {
        deny all;
        proxy_pass http://@P@_odoo;
    }
    location ~ ^/[^/]+/web/database/ {
        deny all;
        proxy_pass http://@P@_odoo;
    }

    # Lists installed apps and versions when the website app is installed.
    location ~ ^/([^/]+/)?website/info$ {
        return 404;
    }

    # ── Credential submissions: throttled ─────
    # Password reset and sign up are the same kind of target (guessing, and
    # mailing strangers); /web/login also covers /web/login/totp, the 2FA code.
    # One leading path segment is allowed for: with the website app, Odoo
    # answers the same pages under a language code (/fr/web/login), and
    # those would otherwise go round this limit.
    location ~ ^/([^/]+/)?(web/login|web/session/authenticate|web/reset_password|web/signup) {
        limit_req zone=@P@_login burst=20 nodelay;
        proxy_pass http://@P@_odoo;
    }

    # ── Static files: cached here ─────────────
    # Only files that are the same for every visitor. /web/image and
    # /web/content are not cached: they carry attachments and record images
    # under access rules, and an anonymous request for the same URL gets a
    # placeholder or a 404 that a shared cache would then hand to logged in
    # users. A response that sets a cookie is never stored either (nginx's
    # own rule), so a visitor without a session never seeds the cache.
    #
    # Asset bundles: the URL holds a hash of the content, so a copy is kept as
    # long as Odoo says (a year, immutable) and is never stale. Odoo's own
    # headers decide, so debug bundles (max-age=0) are never stored.
    location ^~ /web/assets/ {
        proxy_pass http://@P@_odoo;
        proxy_cache @P@_static;
        proxy_cache_valid 200 1d;
        proxy_cache_lock on;
        proxy_cache_use_stale error timeout updating http_502 http_503 http_504;
    }

    # Module static files (/<module>/static/...): public by design, but not
    # hashed, so a module update can change a file under the same name. This
    # copy lasts an hour; the browser still gets Odoo's own headers (a week).
    location ~ ^/[^/]+/static/ {
        proxy_pass http://@P@_odoo;
        proxy_cache @P@_static;
        proxy_ignore_headers Cache-Control Expires;
        proxy_cache_valid 200 60m;
        proxy_cache_lock on;
        proxy_cache_use_stale error timeout updating http_502 http_503 http_504;
    }

    # ── Everything else ───────────────────────
    location / {
        limit_req zone=@P@_general burst=60 nodelay;
        proxy_pass http://@P@_odoo;
    }
}
PROXYEOF
}

# ── Proxy mode: the same config for an Apache ──
#
# Written next to the nginx one, as nginx/proxy/DOMAIN.apache.conf, from the
# same .env settings: a ministry's proxy machine is as often Apache as nginx.
# It routes the same two ports and carries the same headers, cookie flags,
# closed paths, upload limit and gzip. What it cannot carry is said in its
# own header: Apache ships no limit on requests per address, so logins are
# not throttled there, and no copy of the static files is kept.
#
# Three things Apache does its own way, each found by running it:
#   upload limit   LimitRequestBody is not applied to proxied requests
#                  (2.4.52), so the declared Content-Length is compared in a
#                  rewrite condition. `expr`, not `-gt`: the latter counts in
#                  32 bits and a limit of 2G or more would refuse everything
#   forwarded      mod_proxy adds its values to whatever the client sent in
#                  X-Forwarded-For and X-Forwarded-Host, so the client's are
#                  removed first
#   websocket      chosen by the Upgrade header, the form every 2.4 knows;
#                  the other URLs under /websocket go to 8072 as plain HTTP

proxy_conf_path_apache() {  # proxy_conf_path_apache DOMAIN
    printf '%s/nginx/proxy/%s.apache.conf' "$EPHEM_ROOT" "$1"
}

# max_upload's two forms in bytes: 100M → 104857600, 2G → 2147483648.
_max_upload_bytes() {  # _max_upload_bytes SIZE
    local v="$1" n
    n="${v%[MmGg]}"
    case "$v" in
        *[Gg]) echo $(( 10#$n * 1073741824 )) ;;
        *)     echo $(( 10#$n * 1048576 )) ;;
    esac
}

# The decision of _render_rpc_block, in Apache's words. The pattern allows
# for repeated slashes: Apache before 2.4.39 does not merge them.
_render_rpc_block_apache() {  # _render_rpc_block_apache DOMAIN
    local d="${1:-}" allow
    echo '    <LocationMatch "^/+([^/]+/+)?(xmlrpc|jsonrpc)">'
    if [ -n "$d" ] && rpc_domain_open "$d"; then
        echo "        # $d is listed in NGINX_RPC_OPEN (.env): every address may call in"
        echo '        Require all granted'
    else
        # 2>/dev/null: the nginx render just said which entries are invalid.
        allow="$(rpc_allow 2>/dev/null)"
        case "$allow" in
            "")
                echo '        # Blocked (NGINX_RPC_ALLOW is empty in .env)'
                echo '        Require all denied'
                ;;
            all)
                echo '        # NGINX_RPC_ALLOW=all in .env: every address may call in'
                echo '        Require all granted'
                ;;
            *)
                echo '        # NGINX_RPC_ALLOW in .env: only these addresses may call in'
                echo "        Require ip $allow"
                ;;
        esac
    fi
    echo '    </LocationMatch>'
}

# The config with @placeholders@, in a quoted heredoc so that $1 and
# ${APACHE_LOG_DIR} stay as written.
_proxy_conf_template_apache() {
    cat <<'APACHEEOF'
# ──────────────────────────────────────────────
# @D@: the Apache in front of ePHEM (Odoo 18) on @BIND@
# (ephem-deploy, SERVER_ACCESS=proxy). On another machine, or on the Odoo
# server itself when that address is 127.0.0.1.
#
# GENERATED by ephem-deploy on the Odoo server, @DATE@. Its settings live in
# that server's .env (PROXY_DOMAIN, PROXY_BIND_HOST, NGINX_MAX_UPLOAD,
# NGINX_RPC_ALLOW, NGINX_RPC_OPEN) and bash manage.sh rewrites this file when
# one changes. Edit there and copy the file again; a hand edit here is lost.
#
# For a proxy that is Apache. One that is nginx takes @D@.conf,
# written next to this file. Use one of the two, never both.
#
# What this machine must reach on the Odoo server:
#   @BIND@ port 8069   the site itself
#   @BIND@ port 8072   chat, notifications and live updates (/websocket)
# Both, or the site opens and the chat stays silent.
#
# Install on the machine that runs the proxy (Debian or Ubuntu):
#   sudo a2enmod ssl proxy proxy_http proxy_wstunnel rewrite headers deflate http2
#   sudo cp @D@.apache.conf /etc/apache2/sites-available/@D@.conf
#   sudo a2ensite @D@
#   sudo apachectl configtest && sudo systemctl reload apache2
# On RHEL, Alma or Rocky: sudo dnf install mod_ssl, copy the file to
# /etc/httpd/conf.d/@D@.conf and write logs/ in place of ${APACHE_LOG_DIR}/
# in the two log lines.
# The certificate is expected where certbot puts it
# (/etc/letsencrypt/live/@D@/); change the two SSLCertificate lines if this
# machine keeps it elsewhere.
# Checked on Apache 2.4.52 (Ubuntu 22.04), not on older ones.
#
# What the nginx file does and this one cannot, with the modules Apache
# ships:
#   - No limit on requests per address: logins are not throttled here and a
#     flood is not slowed down. On the internet, add mod_evasive, mod_qos or
#     fail2ban on this machine.
#   - No copy of the static files is kept on this machine. Browsers keep
#     their own.
# ──────────────────────────────────────────────

# Timing in the access log: us = the time the whole request took, in
# microseconds. Apache cannot log Odoo's own share of it.
LogFormat "%a %t \"%r\" %>s %B us=%D \"%{Referer}i\" \"%{User-Agent}i\"" @P@_timing

# ── HTTP: redirect only ───────────────────────
<VirtualHost *:80>
    ServerName @D@
    ServerSignature Off
    Redirect permanent / https://@D@/
</VirtualHost>

# ── HTTPS ─────────────────────────────────────
<VirtualHost *:443>
    ServerName @D@
    # No Apache version on its error pages. The Server header belongs to the
    # whole Apache: ServerTokens Prod in its main config shortens it.
    ServerSignature Off

    # HTTP/2 where this Apache has it (mod_http2, not with the prefork MPM).
    <IfModule http2_module>
        Protocols h2 http/1.1
    </IfModule>

    SSLEngine on
    SSLCertificateFile    /etc/letsencrypt/live/@D@/fullchain.pem
    SSLCertificateKeyFile /etc/letsencrypt/live/@D@/privkey.pem

    # Mozilla "intermediate": TLS 1.2 with forward secrecy and AEAD ciphers
    # only, TLS 1.3 with its own fixed suites; the client picks among them.
    SSLProtocol all -SSLv3 -TLSv1 -TLSv1.1
    SSLCipherSuite ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305
    SSLHonorCipherOrder off
    SSLSessionTickets off
    # Key exchange: left to this machine's OpenSSL. With OpenSSL 3.5 or later
    # Apache then offers the post-quantum hybrid X25519MLKEM768 by itself, and
    # X25519 to a client that does not know it. Which one this machine has:
    # openssl version
    # P-384 in place of X25519 for a client without the hybrid (the
    # advisories of December 2026 ask to leave the 256-bit curves): see the
    # ePHEM repository, HARDENING.md, section 5f.

    # ── Security headers ──────────────────────
    # HSTS: browsers never try plain HTTP again for a year, so the session
    # cookie and the tokens in emailed links cannot leak on a first hop over
    # port 80. includeSubDomains left out: names under this one are not ours
    # to promise.
    # "always": also on the answers Apache makes itself (403, 503).
    Header always set Strict-Transport-Security "max-age=31536000"
    Header always set X-Frame-Options "SAMEORIGIN"
    Header always set X-Content-Type-Options "nosniff"
    Header always set Referrer-Policy "strict-origin-when-cross-origin"
    Header always set Permissions-Policy "geolocation=(self), camera=(self), microphone=(self), payment=(), usb=()"
    Header always set X-Permitted-Cross-Domain-Policies "none"
    # Odoo sends these two itself on some answers, with the same values; one
    # copy only, the one above, so no scanner reports a duplicate header.
    Header unset X-Frame-Options
    Header unset X-Content-Type-Options
    # Odoo's own Server header names its Python version. Without it Apache
    # sends its own.
    Header unset Server
    # Odoo sends its own Content-Security-Policy on pages (frame-ancestors)
    # and on files (default-src 'none', which stops an uploaded HTML or SVG
    # file from running scripts). Ours goes only on answers that carry none,
    # so Odoo's file policy is never replaced.
    Header setifempty Content-Security-Policy "frame-ancestors 'self'"
    # Odoo 18 never marks its cookies Secure and sets no SameSite
    # (session_id is already HttpOnly). This adds both to every cookie it
    # sets. Lax: sent when someone follows a link to the site, never with a
    # request another site makes on its own.
    Header edit Set-Cookie ^(.*)$ "$1; Secure; SameSite=Lax"

    # ── To Odoo ───────────────────────────────
    # X-Forwarded-Host is what makes Odoo apply proxy_mode: without it Odoo
    # ignores every X-Forwarded header, sees all users as this machine's
    # address and believes the site is plain HTTP. Apache adds it and
    # X-Forwarded-For itself, but to whatever a client wrote there: the
    # client's are removed first, so nothing a client writes counts.
    ProxyRequests Off
    ProxyPreserveHost On
    RequestHeader unset X-Forwarded-For
    RequestHeader unset X-Forwarded-Host
    RequestHeader unset X-Forwarded-Server
    RequestHeader set X-Forwarded-Proto "https"
    # Odoo's slow work (reports, imports) may take this long, in seconds.
    ProxyTimeout 720

    RewriteEngine On
    # Upload limit: @MAX@, in bytes. Apache does not apply LimitRequestBody
    # to what it passes on (2.4.52), so the size the client declares is
    # compared here, before anything is read. The LimitRequestBody line is
    # for an Apache that does apply it.
    RewriteCond expr "%{HTTP:Content-Length} -gt @MAXBYTES@"
    RewriteRule ^ - [R=413,L]
    LimitRequestBody @MAXBYTES@

    # Live updates (bus, chat, notifications): Odoo serves them on a port of
    # their own. The websocket itself, then the few plain requests under the
    # same path, then everything else. No connection is kept for reuse:
    # Odoo's web workers close theirs after every answer.
    # connectiontimeout: fail fast when Odoo is not there.
    RewriteCond %{HTTP:Upgrade} websocket [NC]
    RewriteRule ^/websocket(.*)$ ws://@BIND@:8072/websocket$1 [P,L]
    ProxyPass /websocket http://@BIND@:8072/websocket connectiontimeout=10 disablereuse=On
    ProxyPass /          http://@BIND@:8069/          connectiontimeout=10 disablereuse=On

    # A client that stalls on its headers or stops sending a body is dropped
    # (slowloris).
    <IfModule reqtimeout_module>
        RequestReadTimeout header=15-30,MinRate=500 body=60,MinRate=500
    </IfModule>

    ErrorLog  ${APACHE_LOG_DIR}/@D@.error.log
    CustomLog ${APACHE_LOG_DIR}/@D@.access.log @P@_timing

    # gzip for text. Odoo compresses nothing itself.
    AddOutputFilterByType DEFLATE text/html text/plain text/css text/xml text/javascript application/javascript application/json application/xml image/svg+xml
    DeflateCompressionLevel 5

    # ── RPC endpoints ─────────────────────────
    # Password login with no login page and no CSRF token: the favourite
    # target of credential stuffing. The Odoo web client never uses them.
    # Opened per address from manage.sh on the Odoo server (Web access, RPC
    # endpoints), which rewrites this file.
    # One leading path segment is allowed for, here and in the two blocks
    # after this one: with the portal or website app, which every ePHEM
    # database has, Odoo answers the same pages under a language code
    # (/en/xmlrpc/2/common, /en/web/database/backup).
@RPC@

    # ── Database manager: closed ──────────────
    # Create, drop, back up (the whole database with its files) and restore,
    # guarded only by the master password. From the internet it has no use:
    # manage.sh on the Odoo server does all of this (Databases and backups).
    <LocationMatch "^/+([^/]+/+)?web/database/">
        Require all denied
    </LocationMatch>

    # Lists installed apps and versions when the website app is installed.
    <LocationMatch "^/+([^/]+/+)?website/info$">
        Require all denied
    </LocationMatch>
</VirtualHost>
APACHEEOF
}

nginx_state() {
    local cid; cid=$(dc ps -aq nginx 2>/dev/null | head -1)
    [ -z "$cid" ] && { echo absent; return; }
    case "$(docker inspect -f '{{.State.Status}}' "$cid" 2>/dev/null)" in
        running) echo running ;;
        "")      echo absent ;;
        *)       echo stopped ;;
    esac
}

# Does the running container read the same bytes that are on the host? See
# _install_active_conf: after a rename (mv, sed -i, most editors) it does
# not, and a reload would silently apply the previous file.
nginx_sees_host_conf() {
    local inside host
    inside=$(dc exec -T nginx md5sum /etc/nginx/conf.d/default.conf </dev/null 2>/dev/null | tr -d '\r' | cut -d' ' -f1)
    host=$(md5sum "$NGINX_ACTIVE" 2>/dev/null | cut -d' ' -f1)
    [ -n "$inside" ] && [ "$inside" = "$host" ]
}

# Test the new config in a throwaway container that mounts the host file
# fresh, for the case where the running one cannot see it.
nginx_test_fresh() {
    dc run --rm --no-deps -T --entrypoint nginx nginx -t </dev/null 2>&1
}

# Test the new config and reload without dropping connections. On failure the
# previous config (.bak) goes back and nginx is reloaded again, so a bad
# render never takes the server down. When the running container still reads
# an older inode of the file, a reload cannot pick the change up: the config
# is tested in a fresh container and nginx is restarted instead (about a
# second of downtime, said so on screen).
nginx_apply() {
    local out
    if [ "$(nginx_state)" != running ]; then
        dc up -d nginx >/dev/null 2>&1 || true
        sleep 3
        if [ "$(nginx_state)" = running ]; then
            echo -e "  ${GREEN}✓${NC} nginx started with the new config"
            return 0
        fi
        echo -e "  ${RED}✗${NC} nginx did not start — check: docker compose logs nginx"
        return 1
    fi

    if nginx_sees_host_conf; then
        if dc exec -T nginx nginx -t </dev/null >/dev/null 2>&1 && \
           dc exec -T nginx nginx -s reload </dev/null >/dev/null 2>&1; then
            echo -e "  ${GREEN}✓${NC} nginx reloaded (no downtime)"
            return 0
        fi
        echo -e "  ${RED}✗${NC} nginx rejected the new config:"
        dc exec -T nginx nginx -t </dev/null 2>&1 | sed 's/^/     /'
        if [ -f "$NGINX_ACTIVE.bak" ]; then
            cp "$NGINX_ACTIVE.bak" "$NGINX_ACTIVE"
            dc exec -T nginx nginx -s reload </dev/null >/dev/null 2>&1 || dc restart nginx >/dev/null 2>&1
            echo -e "  ${YELLOW}!${NC} Rolled back to the previous config — the site is still up."
        fi
        return 1
    fi

    echo -e "  ${YELLOW}!${NC} The running nginx still reads an older copy of active.conf (the file"
    echo "     was replaced rather than rewritten), so a reload would not see the change."
    if out="$(nginx_test_fresh)"; then
        echo -e "  ${CYAN}→${NC} docker compose restart nginx"
        dc restart nginx >/dev/null 2>&1
        sleep 2
        if [ "$(nginx_state)" = running ] && nginx_sees_host_conf; then
            echo -e "  ${GREEN}✓${NC} nginx restarted with the new config (about a second of downtime)"
            return 0
        fi
        echo -e "  ${RED}✗${NC} nginx did not come back with the new config, check: docker compose logs nginx"
        return 1
    fi
    echo -e "  ${RED}✗${NC} nginx rejected the new config:"
    printf '%s\n' "$out" | sed 's/^/     /'
    if [ -f "$NGINX_ACTIVE.bak" ]; then
        cp "$NGINX_ACTIVE.bak" "$NGINX_ACTIVE"
        echo -e "  ${YELLOW}!${NC} Rolled back to the previous config; nginx never loaded the bad one."
    fi
    return 1
}

# ── Domain checks ─────────────────────────────

valid_domain() {
    printf '%s' "$1" | grep -Eq '^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?)+$'
}

server_ip() {
    hostname -I 2>/dev/null | awk '{print $1}' || ipconfig getifaddr en0 2>/dev/null || echo "127.0.0.1"
}

# 0 = points here, 1 = does not resolve, 2 = resolves elsewhere (prints the IP)
dns_check() {  # dns_check DOMAIN
    local d="$1" ip resolved
    ip="$(server_ip)"
    resolved=$(dig +short "$d" 2>/dev/null | grep -E '^[0-9.]+$' | head -1)
    [ -z "$resolved" ] && return 1
    [ "$resolved" = "$ip" ] && return 0
    printf '%s' "$resolved"
    return 2
}
