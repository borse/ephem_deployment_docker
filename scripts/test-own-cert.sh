#!/bin/bash
# ──────────────────────────────────────────────
# ePHEM — a certificate of your own: checks (developer machine, not the server)
#
# What scripts/own-cert.sh rests on, tried against real certificate files:
#   - scripts/own-cert-check.py: what it accepts, what it refuses and why
#   - the store inside the certificate volume: put, undo, commit, the scan
#   - which certificate serves which domain (your own before Let's Encrypt,
#     a star for one level, the name itself before a star, the later end
#     first, one past its end last)
#   - the nginx config written for it, tested by the real nginx, and the
#     chain a client is sent, checked with only the authority's root trusted
#   - the warning before the end
#
# Nothing on this machine is touched: a throwaway directory stands in for the
# repo root, and a Docker volume and network of this run's own (named
# ephem-owncert-test-N, removed at the end) stand in for the certificate
# store. The certificates are made here, by an authority made here.
#
# Needs: docker (nginx:alpine and certbot/certbot are pulled if missing).
# Usage: bash scripts/test-own-cert.sh
# ──────────────────────────────────────────────
set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
VOL="ephem-owncert-test-$$"
NET="ephem-owncert-test-$$"
WEB="ephem-owncert-test-$$-nginx"
cleanup() {
    docker rm -f -v "$WEB" >/dev/null 2>&1
    docker volume rm "$VOL" >/dev/null 2>&1
    docker network rm "$NET" >/dev/null 2>&1
    rm -rf "$T"
}
trap cleanup EXIT
mkdir -p "$T/nginx" "$T/scripts" "$T/fx" "$T/out"
cp "$REPO/nginx/default.conf" "$T/nginx/default.conf"
cp "$REPO/scripts/own-cert-check.py" "$T/scripts/"
printf 'NGINX_MAX_UPLOAD=100M\n' > "$T/.env"
docker volume create "$VOL" >/dev/null || { echo "docker is needed for this check"; exit 1; }
docker network create "$NET" >/dev/null || exit 1

export EPHEM_ROOT="$T"
# shellcheck source=nginx-lib.sh
source "$REPO/scripts/nginx-lib.sh"

# No compose project here. The one kind of call the certificate functions
# make, "dc run --rm -T --entrypoint X certbot ...", goes to the certbot
# image with this run's volume as its store, and with no network at all.
dc() {
    if [ "$1" = run ] && [ "${6:-}" = certbot ]; then
        local entry="$5"; shift 6
        docker run --rm -i --network none --read-only --cap-drop ALL \
            -v "$VOL:/etc/letsencrypt" --entrypoint "$entry" certbot/certbot "$@"
    else
        echo "test: unexpected compose call: $*" >&2; return 1
    fi
}
in_store() { docker run --rm --network none -v "$VOL:/etc/letsencrypt" --entrypoint sh certbot/certbot -c "$1"; }

# The key exchange line of the configs rendered below follows what this
# machine's nginx:alpine can do, as it does on a server: the question of
# scripts/nginx-lib.sh, with docker run standing in for docker compose.
if ( dc() {
         case "$*" in
             "ps -aq nginx") ;;
             "run --rm --no-deps -T --entrypoint sh nginx "*) shift 7; docker run --rm --network none --entrypoint sh nginx:alpine "$@" ;;
             *) return 1 ;;
         esac
     }
     EPHEM_NGINX_PQ="" nginx_knows_pq ); then export EPHEM_NGINX_PQ=yes; else export EPHEM_NGINX_PQ=no; fi

PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); printf '  \033[0;32m✓\033[0m %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  \033[0;31m✗\033[0m %s\n' "$1"; }
is()   { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2', wanted '$3'"; fi; }

# ── The files: an authority with a root and an issuing certificate, and what
# it hands out, in the shapes such files come in ──
docker run --rm -i --network none --user "$(id -u):$(id -g)" -v "$T/fx:/out" \
    --entrypoint python3 certbot/certbot -I - /out <<'FIXTURES' || { echo "could not make the test certificates"; exit 1; }
import datetime, os, sys
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, ed25519, rsa
from cryptography.x509.oid import NameOID

OUT = sys.argv[1]
NOW = datetime.datetime.now(datetime.timezone.utc)
DAY = datetime.timedelta(days=1)
PEM = serialization.Encoding.PEM
DER = serialization.Encoding.DER
PKCS8 = serialization.PrivateFormat.PKCS8
OLD = serialization.PrivateFormat.TraditionalOpenSSL
OPEN = serialization.NoEncryption()

def name(cn):
    return x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, cn)])

def write(fname, data):
    with open(os.path.join(OUT, fname), "wb") as out:
        out.write(data)

def cert(subject, issuer, pub, signer, names=(), ca=False, start=-1, days=400):
    b = (x509.CertificateBuilder().subject_name(name(subject)).issuer_name(name(issuer))
         .public_key(pub).serial_number(x509.random_serial_number())
         .not_valid_before(NOW + start * DAY).not_valid_after(NOW + days * DAY)
         .add_extension(x509.BasicConstraints(ca=ca, path_length=None), critical=True))
    if names:
        b = b.add_extension(x509.SubjectAlternativeName([x509.DNSName(n) for n in names]), critical=False)
    return b.sign(signer, hashes.SHA256())

def rsa_key(bits=2048):
    return rsa.generate_private_key(public_exponent=65537, key_size=bits)

root_k, int_k, other_k = rsa_key(), rsa_key(), rsa_key()
root = cert("Test Root Authority", "Test Root Authority", root_k.public_key(), root_k, ca=True, days=3650)
inter = cert("Test Issuing Authority", "Test Root Authority", int_k.public_key(), root_k, ca=True, days=1800)
other = cert("Another Authority", "Another Authority", other_k.public_key(), other_k, ca=True, days=3650)
write("root.crt", root.public_bytes(PEM))
write("chain.crt", inter.public_bytes(PEM))
write("chain-with-root.crt", inter.public_bytes(PEM) + root.public_bytes(PEM))
write("other-root.crt", other.public_bytes(PEM))

def leaf(tag, names, k=None, signer=int_k, issuer="Test Issuing Authority", **kw):
    k = k or rsa_key()
    c = cert(names[0] if names else tag, issuer, k.public_key(), signer, names=names, **kw)
    write(tag + ".crt", c.public_bytes(PEM))
    write(tag + ".key", k.private_bytes(PEM, PKCS8, OPEN))
    return c, k

a, a_k = leaf("a", ["a.example.org"])
leaf("a-new", ["a.example.org"], k=a_k, days=800)        # its renewal: same key, later end
leaf("a-other-key", ["a.example.org"])                    # a renewal with a new key
leaf("multi", ["b.example.org", "c.example.org"], days=300)
leaf("wild", ["*.example.org", "example.org"], days=600)
leaf("soon", ["soon.example.org"], days=12)
leaf("expired", ["old.example.org"], start=-400, days=-2)
leaf("future", ["future.example.org"], start=3)
leaf("nosan", [])
leaf("direct", ["direct.example.org"], signer=root_k, issuer="Test Root Authority")
leaf("small", ["small.example.org"], k=rsa_key(1024))
ec_k = ec.generate_private_key(ec.SECP256R1())
leaf("ec", ["ec.example.org"], k=ec_k)
write("ec-sec1.key", ec_k.private_bytes(PEM, OLD, OPEN))
self_k = rsa_key()
c = cert("self.example.org", "self.example.org", self_k.public_key(), self_k, names=["self.example.org"])
write("self.crt", c.public_bytes(PEM)); write("self.key", self_k.private_bytes(PEM, PKCS8, OPEN))

# The same certificate in the other shapes it is handed over in.
write("a.locked.key", a_k.private_bytes(PEM, PKCS8, serialization.BestAvailableEncryption(b"secret")))
write("a.locked-old.key", a_k.private_bytes(PEM, OLD, serialization.BestAvailableEncryption(b"secret")))
write("a.rsa.key", a_k.private_bytes(PEM, OLD, OPEN))
write("a.der", a.public_bytes(DER))
write("a.key.der", a_k.private_bytes(DER, PKCS8, OPEN))
write("a.all.pem", a_k.private_bytes(PEM, PKCS8, OPEN) + root.public_bytes(PEM) + inter.public_bytes(PEM) + a.public_bytes(PEM))
write("a.screen.crt", b"\r\n".join(b"    " + line for line in a.public_bytes(PEM).splitlines()) + b"\r\n")
write("a.damaged.crt", a.public_bytes(PEM).replace(b"MII", b"M!I", 1))
write("a.csr", x509.CertificateSigningRequestBuilder().subject_name(name("a.example.org"))
      .sign(a_k, hashes.SHA256()).public_bytes(PEM))
write("empty.crt", b"")
write("notes.txt", b"not a certificate\n")
FIXTURES
F="$T/fx"

OUT=""
val() { printf '%s\n' "$OUT" | sed -n "s/^$1=//p" | head -n1; }
check() {  # check "DOMAIN ..." FILE... → OUT and RC; nothing is written
    local doms="$1" f; shift
    local -a files=()
    for f in "$@"; do files+=("$F/$f"); done
    OUT="$(own_cert_check - "$doms" "${files[@]}")"; RC=$?
}
accepts() {  # accepts LABEL "DOMAINS" FILE...
    local label="$1"; shift
    check "$@"
    if [ "$RC" -eq 0 ] && [ "$(val ok)" = 1 ]; then ok "accepted: $label"; else bad "accepted: $label (exit $RC: $(val refused)$(val failed))"; fi
}
refuses() {  # refuses LABEL WORDS-OF-THE-REASON "DOMAINS" FILE...
    local label="$1" words="$2"; shift 2
    check "$@"
    if [ "$RC" -eq 10 ] && printf '%s' "$(val refused)" | grep -qi -- "$words"; then ok "refused: $label"
    else bad "refused: $label (exit $RC, said: '$(val refused)$(val failed)', wanted: '$words')"; fi
}

echo "What the check accepts"
accepts "certificate, key and chain, in three files"   "a.example.org" a.crt a.key chain.crt
is      "   stored under its first name"                "$(val name)" a.example.org
is      "   the chain goes with it"                     "$(val chain)" 2
accepts "the same files in another order, the root among them" "" chain-with-root.crt a.key a.crt
is      "   the root is left out of what nginx sends"   "$(val chain)" 2
is      "   an authority browsers do not know is said so" "$(val trust)" private
accepts "one file that holds key, chain and certificate" "" a.all.pem
is      "   read the same"                              "$(val name) $(val chain)" "a.example.org 2"
accepts "the certificate alone, its chain missing"      "" a.crt a.key
is      "   and the missing chain is said"              "$(printf '%s' "$OUT" | grep -c '^note=.*chain file')" 1
accepts "issued by the root itself, no chain to send"   "" direct.crt direct.key root.crt
is      "   one certificate is sent"                    "$(val chain)" 1
accepts "self signed"                                   "" self.crt self.key
is      "   and said to be so"                          "$(val trust)" selfsigned
accepts "a star, asked for a name under it and the bare name it also lists" "a.example.org example.org" wild.crt wild.key chain.crt
is      "   stored as wildcard.example.org"             "$(val name)" wildcard.example.org
accepts "binary certificate and binary key"             "" a.der a.key.der chain.crt
accepts "a key in the older RSA form"                   "" a.crt a.rsa.key chain.crt
accepts "an elliptic curve key in its older form"       "" ec.crt ec-sec1.key chain.crt
is      "   with no remark about the kind of key"       "$(printf '%s' "$OUT" | grep -c 'neither RSA')" 0
accepts "text copied from a screen (indented, other line ends)" "" a.screen.crt a.key chain.crt
accepts "the old certificate and its renewal together"  "" a.crt a-new.crt a.key chain.crt
is      "   the one that ends last is taken"            "$(( $(val days) > 700 ))" 1
accepts "a chain of another authority among the files"  "" a.crt a.key chain.crt other-root.crt
is      "   left out, and said"                         "$(printf '%s' "$OUT" | grep -c '^note=.*left out')" 1
accepts "twelve days left"                              "" soon.crt soon.key chain.crt
is      "   and the short time is said"                 "$(printf '%s' "$OUT" | grep -c '^note=It expires in')" 1

echo; echo "What it refuses, and that it says why"
refuses "a key locked with a passphrase"                "passphrase"           "" a.crt a.locked.key
refuses "the same in the older form"                    "passphrase"           "" a.crt a.locked-old.key
refuses "the key of another certificate"                "does not belong"      "" a.crt a-other-key.key chain.crt
refuses "two different keys"                            "different keys"       "" a.crt a.key a-other-key.key
refuses "no key (the request given instead)"            "No key"               "" a.crt chain.crt a.csr
refuses "no certificate"                                "No certificate"       "" a.key
refuses "an expired certificate"                        "expired on"           "" expired.crt expired.key chain.crt
refuses "one that is not valid yet"                     "valid only from"      "" future.crt future.key chain.crt
refuses "one that names no site"                        "names no site"        "" nosan.crt nosan.key chain.crt
refuses "a 1024 bit key"                                "1024 bits"            "" small.crt small.key chain.crt
refuses "a domain it is not for"                        "not for c.example.org" "c.example.org" a.crt a.key chain.crt
refuses "a star asked for two levels down"              "not for a.b.example.org" "a.b.example.org" wild.crt wild.key chain.crt
refuses "a damaged certificate"                         "damaged"              "" a.damaged.crt a.key
refuses "an empty file"                                 "empty"                "" empty.crt a.key
refuses "a file that is no certificate"                 "not a certificate or a key" "" notes.txt a.key
is "nothing was written by any of this" "$(in_store 'ls -A /etc/letsencrypt | wc -l')" 0

echo; echo "The store, and the scan that reads it"
N=0
install() {  # install FILE... → NAME; the moves own-cert.sh makes, nginx aside
    local f; local -a files=()
    for f in "$@"; do files+=("$F/$f"); done
    N=$((N + 1))
    OUT="$(own_cert_check "/etc/letsencrypt/own/.stage-$N" "" "${files[@]}")" || return 1
    own_cert_put "$(val name)" ".stage-$N" >/dev/null 2>&1 || return 1
    certs_refresh
}
# A Let's Encrypt certificate beside it, as certbot leaves one.
in_store 'mkdir -p /etc/letsencrypt/live/le.example.net && cd /etc/letsencrypt/live/le.example.net &&
          openssl req -x509 -newkey rsa:2048 -nodes -days 60 -subj "/CN=le.example.net" \
              -addext "subjectAltName=DNS:le.example.net,DNS:a.example.org" -keyout privkey.pem -out fullchain.pem 2>/dev/null'
certs_refresh
is "before any: no certificate of your own"            "$(own_certs | wc -l | tr -d ' ')" 0
is "the Let's Encrypt one is seen as before"           "$(cert_lineages | xargs)" le.example.net
is "and no file for the warnings"                      "$([ -e "$OWN_CERT_STAMP" ] && echo there || echo none)" none
install a.crt a.key chain.crt && ok "a certificate put in" || bad "a certificate could not be put in"
is "it is listed"                                      "$(own_certs | xargs)" a.example.org
is "with its names"                                    "$(own_cert_names_of a.example.org)" a.example.org
is "its issuer"                                        "$(own_cert_issuer_of a.example.org)" "Test Issuing Authority"
is "its key"                                           "$(own_cert_key_of a.example.org)" rsa2048
is "the key of the Let's Encrypt one"                  "$(cert_key_of le.example.net)" rsa2048
END_A="$(own_cert_end_of a.example.org)"
[[ "$END_A" =~ ^[0-9]+$ ]] && is "and its end, in days" "$(own_cert_days "$END_A")" 399 || bad "its end is not a number: '$END_A'"
is "the Let's Encrypt list does not show it"           "$(cert_lineages | xargs)" le.example.net
is "split-certs sees nothing shared in it"             "$(shared_lineages | xargs)" le.example.net
is "the file for the warnings is written"              "$(cut -f1 "$OWN_CERT_STAMP" 2>/dev/null | xargs)" a.example.org
is "the key is kept for root only"                     "$(in_store 'stat -c %a /etc/letsencrypt/own/a.example.org/privkey.pem')" 600
is "the chain is stored after the certificate"         "$(in_store 'grep -c BEGIN /etc/letsencrypt/own/a.example.org/fullchain.pem')" 2
is "nothing is left waiting"                           "$(in_store 'ls -A /etc/letsencrypt/own | xargs')" a.example.org

install a-new.crt a.key chain.crt
END_NEW="$(own_cert_end_of a.example.org)"
is "the next one takes its place"                      "$(own_cert_days "$END_NEW")" 799
is "the one before is kept aside"                      "$(in_store 'ls -A /etc/letsencrypt/own | sort | xargs')" ".old-a.example.org a.example.org"
is "and is not listed"                                 "$(own_certs | xargs)" a.example.org
own_cert_undo a.example.org >/dev/null 2>&1; certs_refresh
is "undo brings the one before back"                   "$(own_cert_end_of a.example.org)" "$END_A"
install a-new.crt a.key chain.crt; own_cert_commit a.example.org >/dev/null 2>&1; certs_refresh
is "commit drops the one before"                       "$(in_store 'ls -A /etc/letsencrypt/own | xargs')" a.example.org
is "and the new one stays"                             "$(own_cert_end_of a.example.org)" "$END_NEW"
own_cert_delete a.example.org >/dev/null 2>&1; certs_refresh
is "deleted: not listed"                               "$(own_certs | wc -l | tr -d ' ')" 0
is "its files are gone"                                "$(in_store 'ls -A /etc/letsencrypt/own | wc -l')" 0
is "and so is the file for the warnings"               "$([ -e "$OWN_CERT_STAMP" ] && echo there || echo none)" none
install a-new.crt a.key chain.crt && own_cert_commit a.example.org >/dev/null 2>&1; certs_refresh
is "put in again"                                      "$(own_certs | xargs)" a.example.org
own_cert_delete '../live' >/dev/null 2>&1 && bad "a delete outside the folder of your own was taken" || ok "a delete outside the folder of your own is refused"
own_cert_put '../x' .stage-1 >/dev/null 2>&1 && bad "a name with a path in it was taken" || ok "a name with a path in it is refused"
own_cert_put a.example.org 'x; rm -rf /' >/dev/null 2>&1 && bad "a waiting place that is no such thing was taken" || ok "a waiting place that is no such thing is refused"

echo; echo "Which certificate serves which domain"
install wild.crt wild.key chain.crt; own_cert_commit wildcard.example.org >/dev/null 2>&1
install multi.crt multi.key chain.crt; own_cert_commit b.example.org >/dev/null 2>&1
certs_refresh
is "three of your own now"                             "$(own_certs | xargs)" "a.example.org b.example.org wildcard.example.org"
pick() { own_cert_for "$@" || echo none; }
is "the one that lists the name"                       "$(pick a.example.org)" a.example.org
is "a name only the star covers"                       "$(pick x.example.org)" wildcard.example.org
is "the name itself before a star that ends later"     "$(pick b.example.org)" b.example.org
is "the bare name, listed beside the star"             "$(pick example.org)" wildcard.example.org
is "two levels under the star: none"                   "$(pick a.b.example.org)" none
is "another domain: none"                              "$(pick a.example.net)" none
is "capitals in the name do not matter"                "$(pick B.Example.ORG)" b.example.org
is "without the one that lists it: the star"           "$(pick b.example.org b.example.org)" wildcard.example.org
is "without the star: none for a name only it covers"  "$(pick x.example.org wildcard.example.org)" none
is "your own before Let's Encrypt"                     "$(cert_dir_for a.example.org)" own/a.example.org
is "Let's Encrypt where you have none"                 "$(cert_dir_for le.example.net)" live/le.example.net
cert_dir_for a.example.net >/dev/null && bad "a domain with no certificate got one" || ok "a domain with no certificate: none"
is "the Let's Encrypt one still answers for its name"  "$(lineage_for_domain a.example.org)" le.example.net
# The table as it would read once some of them are past their end.
KEEP_TABLE="$EPHEM_OWN_TABLE"
PAST="$(( $(date +%s) - 3600 ))"; LATER="$(( $(date +%s) + 86400 ))"; LATEST="$(( $(date +%s) + 2 * 86400 ))"
EPHEM_OWN_TABLE="$(printf 'one\ta.example.org\t%s\tX\ntwo\ta.example.org\t%s\tX\nthree\ta.example.org\t%s\tX' "$LATER" "$LATEST" "$PAST")"
is "of two alike, the one that ends later"             "$(pick a.example.org)" two
EPHEM_OWN_TABLE="$(printf 'name\ta.example.org\t%s\tX\nstar\t*.example.org\t%s\tX' "$PAST" "$LATER")"
is "a star in date before the name past its end"       "$(pick a.example.org)" star
EPHEM_OWN_TABLE="$(printf 'name\ta.example.org z.example.org\t%s\tX' "$PAST")"
is "past its end, and nothing else: still the one"     "$(pick z.example.org)" name
own_cert_live_for z.example.org >/dev/null && bad "one past its end counted as in date" || ok "but it is not counted as in date"
is "past its end, with a Let's Encrypt one there: that one" "$(cert_dir_for a.example.org)" live/le.example.net
is "past its end, with no other: served all the same"  "$(cert_dir_for z.example.org)" own/name
EPHEM_OWN_TABLE="$KEEP_TABLE"

echo; echo "The nginx config, and what a client is sent"
if render_active_conf a.example.org x.example.org le.example.net >/dev/null; then
    ok "rendered for three domains"
    cp "$NGINX_ACTIVE" "$T/out/three.conf"
    is "a.example.org: your own"      "$(grep -c 'ssl_certificate     /etc/letsencrypt/own/a.example.org/fullchain.pem;' "$NGINX_ACTIVE")" 1
    is "x.example.org: the star"      "$(grep -c 'ssl_certificate     /etc/letsencrypt/own/wildcard.example.org/fullchain.pem;' "$NGINX_ACTIVE")" 1
    is "le.example.net: Let's Encrypt" "$(grep -c 'ssl_certificate     /etc/letsencrypt/live/le.example.net/fullchain.pem;' "$NGINX_ACTIVE")" 1
    is "each with its key"            "$(grep -c 'ssl_certificate_key /etc/letsencrypt/\(own\|live\)/' "$NGINX_ACTIVE")" 3
    is "seen as an HTTPS config"      "$(ssl_is_configured && echo yes || echo no)" yes
    is "its domains read back"        "$(active_domains | xargs)" "a.example.org x.example.org le.example.net"
    is "and what each is served with" "$(active_certs | tr '\t' '=' | xargs)" \
       "a.example.org=own/a.example.org x.example.org=own/wildcard.example.org le.example.net=live/le.example.net"
    is "asked for one domain"         "$(own_cert_serving x.example.org)" wildcard.example.org
    own_cert_serving le.example.net >/dev/null && bad "a Let's Encrypt domain counted as served with your own" \
                                                || ok "a Let's Encrypt domain is not counted as yours"
    is "asked for one certificate"    "$(own_cert_users a.example.org)" a.example.org
    is "one that no domain uses"      "$(own_cert_users b.example.org)" ""
else
    bad "render failed"
fi
render_active_conf a.example.org nothing.example.net >/dev/null 2>&1 && bad "rendered for a domain with no certificate" \
                                                                    || ok "a domain with no certificate: nothing rendered"
cp "$T/out/three.conf" "$NGINX_ACTIVE"
if docker run -d --name "$WEB" --network "$NET" --add-host odoo:127.0.0.1 \
       -v "$NGINX_ACTIVE:/etc/nginx/conf.d/default.conf:ro" -v "$VOL:/etc/letsencrypt:ro" nginx:alpine >/dev/null 2>&1; then
    sleep 2
    out="$(docker exec "$WEB" nginx -t 2>&1)" && ok "nginx -t" || { bad "nginx -t"; printf '%s\n' "$out" | sed 's/^/      /'; }
    # A client that trusts the authority's root and nothing else: it can only
    # be satisfied when nginx sends the issuing certificate along.
    seen() {  # seen DOMAIN → "verify code, sha256 fingerprint of what was shown"
        docker run --rm -i --network "$NET" -v "$F:/fx:ro" --entrypoint sh certbot/certbot -c "
            openssl s_client -connect $WEB:443 -servername $1 -CAfile /fx/root.crt </dev/null 2>/dev/null > /tmp/s
            printf '%s, ' \"\$(sed -n 's/.*Verify return code: \\([0-9]*\\).*/\\1/p' /tmp/s | head -n1)\"
            openssl x509 -in /tmp/s -noout -fingerprint -sha256 2>/dev/null | sed 's/.*=//' | tr -d ':' | tr A-F a-f" 2>/dev/null
    }
    fp() { check "" "$@"; val fingerprint; }
    is "a.example.org: verified up to the root, the renewed certificate" "$(seen a.example.org)" "0, $(fp a-new.crt a.key chain.crt)"
    is "x.example.org: verified, the star"                               "$(seen x.example.org)" "0, $(fp wild.crt wild.key chain.crt)"
    got="$(seen le.example.net)"
    [ "${got%%,*}" != 0 ] && [ -n "${got##*, }" ] && ok "le.example.net: its Let's Encrypt stand-in (not from this authority)" || bad "le.example.net: '$got'"
    # Whose certificate it is changes nothing for the key exchange. A current
    # client (the curl of the nginx image, which trusts the authority's root
    # here) is given the post-quantum group with a certificate of your own.
    if [ "$EPHEM_NGINX_PQ" = yes ]; then
        docker cp "$F/root.crt" "$WEB:/tmp/root.crt" >/dev/null 2>&1
        for d in a.example.org x.example.org; do
            got="$(docker exec -i "$WEB" curl -sv -o /dev/null --cacert /tmp/root.crt --resolve "$d:443:127.0.0.1" "https://$d/" 2>&1)" \
                && printf '%s\n' "$got" | grep -q 'SSL connection using TLSv1.3.*X25519MLKEM768' \
                && ok "$d: verified, over the post-quantum key exchange" \
                || bad "$d over the post-quantum key exchange: $(printf '%s\n' "$got" | grep -i 'SSL connection using\|curl:' | tr -d '\r' | xargs)"
        done
    fi
    got="$(seen unknown.example.net)"
    is "a name this server does not serve: no certificate at all" "${got##*, }" ""
    docker rm -f -v "$WEB" >/dev/null 2>&1
else
    bad "could not start nginx with the rendered config"
fi

echo; echo "The warning before the end"
least() { own_cert_least_days; }
is "over 30 days left on every one in use: no warning"  "$(own_cert_warning | wc -l | tr -d ' ')" 0
is "the fewest days in use"                              "$(least)" 599
install soon.crt soon.key chain.crt; own_cert_commit soon.example.org >/dev/null 2>&1; certs_refresh
is "12 days left, but no domain uses it: no warning"     "$(own_cert_warning | wc -l | tr -d ' ')" 0
render_active_conf a.example.org soon.example.org >/dev/null
W="$(own_cert_warning)"
is "in use now: the warning is three lines"              "$(printf '%s\n' "$W" | wc -l | tr -d ' ')" 3
is "it names the domain and the days"                    "$(printf '%s\n' "$W" | head -n1 | grep -c 'soon.example.org expires in 11 day(s), on 20')" 1
is "and says how to put the next one in"                 "$(printf '%s\n' "$W" | grep -c 'bash scripts/own-cert.sh install NEW-FILES')" 1
is "the fewest days in use"                              "$(least)" 11
is "what is in use, as a list"                           "$(own_certs_in_use | cut -f1,4 | tr '\t' '=' | xargs)" "a.example.org=a.example.org soon.example.org=soon.example.org"
printf 'SERVER_ACCESS=direct\n' >> "$T/.env"
is "nginx switched off on this server: no warning"       "$(own_cert_warning | wc -l | tr -d ' ')" 0
printf 'NGINX_MAX_UPLOAD=100M\n' > "$T/.env"
# Past its end: the file as a scan would have left it some days ago.
cp "$OWN_CERT_STAMP" "$T/out/stamp.keep"
awk -F'\t' -v OFS='\t' -v past="$(( $(date +%s) - 3 * 86400 - 60 ))" '$1 == "soon.example.org" { $3 = past } { print }' "$T/out/stamp.keep" > "$OWN_CERT_STAMP"
W="$(own_cert_warning)"
is "past its end: said so"                               "$(printf '%s\n' "$W" | head -n1 | grep -c 'soon.example.org expired on 20.*browsers refuse')" 1
is "and counted below zero"                              "$(least)" -4
is "for a table"                                         "$(own_cert_state_text "$(( $(date +%s) - 60 ))" | cut -c1-10)" "EXPIRED on"
is "for a table, days left"                              "$(own_cert_state_text "$(( $(date +%s) + 45 * 86400 + 60 ))" | sed 's/^[0-9-]* //')" "(45 days)"
is "for a table, the last weeks"                         "$(own_cert_state_text "$(( $(date +%s) + 5 * 86400 + 60 ))" | sed 's/^[0-9-]*, //')" "in 5 day(s): renew now"
cp "$T/out/stamp.keep" "$OWN_CERT_STAMP"
render_http_only_conf >/dev/null
is "back on plain HTTP: no warning, nothing is served"   "$(own_cert_warning | wc -l | tr -d ' ')" 0
rm -f "$OWN_CERT_STAMP"
is "no file: no warning, and no error"                   "$(own_cert_warning 2>&1 | wc -l | tr -d ' ')" 0

echo; echo "The key of a certificate (what the Security check names: HARDENING.md, section 5f)"
install ec.crt ec-sec1.key chain.crt && ok "a certificate with a P-256 key put in" || bad "the P-256 certificate could not be put in"
is "its key is read"                                     "$(own_cert_key_of ec.example.org)" secp256r1
cert_key_is_256 "$(own_cert_key_of ec.example.org)" && ok "and counts as a 256-bit curve" || bad "secp256r1 is not seen as a 256-bit curve"
cert_key_is_256 "$(own_cert_key_of a.example.org)" && bad "an RSA key is taken for a 256-bit curve" || ok "an RSA key does not"
is "said for people"                                     "$(cert_key_text "$(own_cert_key_of ec.example.org)") / $(cert_key_text "$(own_cert_key_of a.example.org)")" "P-256 / RSA 2048"

echo; echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
