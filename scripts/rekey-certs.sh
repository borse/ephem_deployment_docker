#!/bin/bash
# ──────────────────────────────────────────────
# ePHEM: give the Let's Encrypt certificates a P-384 key
#
# A certificate proves who the server is with its key. certbot made keys on
# the curve P-256 by default for years, and the advisories of December 2026
# ask to leave the 256-bit elliptic curves (HARDENING.md, section 5f). Since
# then every new certificate here is asked for with a P-384 key, and an
# existing one changes by itself at its next renewal. This does it now.
#
# Usage:  bash scripts/rekey-certs.sh             every certificate whose key is on a 256-bit curve
#         bash scripts/rekey-certs.sh DOMAIN...   those certificates, whatever key they have
#         bash scripts/rekey-certs.sh --all       every certificate whose key is not P-384 (RSA too)
#         bash scripts/rekey-certs.sh --list      the key of each certificate; changes nothing
#
# Each one is a new certificate for the same name. Let's Encrypt gives five
# of those a week for one name, so running this once costs nothing. The site
# stays up: nginx loads the new certificate with a reload.
#
# A certificate of your own (scripts/own-cert.sh) is listed and never
# touched: its key is made by whoever issues it.
# ──────────────────────────────────────────────

set -uo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
EPHEM_ROOT="$SCRIPT_DIR"
# shellcheck source=scripts/nginx-lib.sh
source "$SCRIPT_DIR/scripts/nginx-lib.sh"

MODE=weak
NAMES=()
for a in "$@"; do
    case "$a" in
        --list)    MODE=list ;;
        --all)     MODE=all ;;
        -h|--help) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*)        echo -e "${RED}✗${NC} Unknown option: $a (see: bash scripts/rekey-certs.sh --help)"; exit 1 ;;
        *)         NAMES+=("$(printf '%s' "$a" | tr 'A-Z' 'a-z')") ;;
    esac
done
[ ${#NAMES[@]} -gt 0 ] && [ "$MODE" = weak ] && MODE=named

nginx_in_use || exit 1
if [ ! -f "$NGINX_ACTIVE" ] || ! ssl_is_configured; then
    echo -e "${RED}✗${NC} HTTPS is not set up on this server: there is no certificate to change."
    exit 1
fi

certs_refresh
mapfile -t LINEAGES < <(cert_lineages)
mapfile -t OWN < <(own_certs)

key_mark() {  # key_mark KEY → the key as a person reads it, coloured by what it is
    if cert_key_is_256 "$1"; then
        echo -e "${YELLOW}$(cert_key_text "$1")${NC}  a 256-bit curve"
    else
        echo -e "${GREEN}$(cert_key_text "$1")${NC}"
    fi
}

show_list() {
    local lin
    echo -e "${BOLD}Let's Encrypt certificates${NC}"
    if [ ${#LINEAGES[@]} -eq 0 ]; then echo "  none"; fi
    for lin in ${LINEAGES[@]+"${LINEAGES[@]}"}; do
        echo -e "  $lin   $(key_mark "$(cert_key_of "$lin")")"
    done
    if [ ${#OWN[@]} -gt 0 ]; then
        echo -e "${BOLD}Certificates of your own${NC} (not changed here: ask whoever issues them)"
        for lin in "${OWN[@]}"; do
            echo -e "  $lin   $(key_mark "$(own_cert_key_of "$lin")")"
        done
    fi
}

if [ "$MODE" = list ]; then
    show_list
    exit 0
fi

if [ ${#LINEAGES[@]} -eq 0 ]; then
    echo -e "${GREEN}✓${NC} No Let's Encrypt certificate on this server."
    [ ${#OWN[@]} -gt 0 ] && show_list
    exit 0
fi

TODO=()
case "$MODE" in
    named)
        for n in "${NAMES[@]}"; do
            if lineage_exists "$n"; then
                TODO+=("$n")
            else
                echo -e "${RED}✗${NC} No Let's Encrypt certificate named $n. What is there:"
                show_list | sed 's/^/  /'
                exit 1
            fi
        done ;;
    all)
        for lin in "${LINEAGES[@]}"; do
            [ "$(cert_key_of "$lin")" = secp384r1 ] || TODO+=("$lin")
        done ;;
    *)
        for lin in "${LINEAGES[@]}"; do
            cert_key_is_256 "$(cert_key_of "$lin")" && TODO+=("$lin")
        done ;;
esac

if [ ${#TODO[@]} -eq 0 ]; then
    if [ "$MODE" = all ]; then
        echo -e "${GREEN}✓${NC} Every Let's Encrypt certificate already has a $CERT_KEY_TEXT key."
    else
        echo -e "${GREEN}✓${NC} No Let's Encrypt certificate has a key on a 256-bit curve."
    fi
    show_list | sed 's/^/  /'
    exit 0
fi

echo ""
echo -e "${BOLD}A new certificate with a $CERT_KEY_TEXT key for:${NC} ${TODO[*]}"
DONE=(); FAILED=(); BUSY=0
for lin in "${TODO[@]}"; do
    if [ "$BUSY" = 1 ]; then FAILED+=("$lin"); continue; fi
    echo ""
    echo -e "  ${CYAN}→${NC} certbot renew --cert-name $lin --force-renewal  (key: $CERT_KEY_TEXT, was $(cert_key_text "$(cert_key_of "$lin")"))"
    if OUT="$(rekey_cert "$lin" 2>&1)"; then
        DONE+=("$lin")
    else
        printf '%s\n' "$OUT" | tail -n 12 | sed 's/^/     /'
        echo -e "  ${RED}✗${NC} $lin: no new certificate. The one it has is untouched and still served."
        FAILED+=("$lin")
        # It was waited for already (certbot_cli): the next ones would wait
        # as long, each of them, for the same answer.
        if [[ "$OUT" == *"$CERTBOT_BUSY"* ]]; then BUSY=1; fi
    fi
done

if [ ${#DONE[@]} -gt 0 ]; then
    echo ""
    if [ "$(nginx_state)" = running ]; then
        if dc exec -T nginx nginx -s reload </dev/null >/dev/null 2>&1; then
            echo -e "  ${GREEN}✓${NC} nginx reloaded: it serves the new certificates (no downtime)"
        else
            echo -e "  ${YELLOW}!${NC} nginx did not reload. It reloads by itself within 6 hours, or: docker compose restart nginx"
        fi
    fi
    certs_refresh
    for lin in "${DONE[@]}"; do
        NOW="$(cert_key_of "$lin")"
        if [ "$NOW" = secp384r1 ]; then
            echo -e "  ${GREEN}✓${NC} $lin: $(cert_key_text "$NOW")"
        else
            echo -e "  ${RED}✗${NC} $lin: certbot gave a new certificate, and its key is $(cert_key_text "$NOW"), not $CERT_KEY_TEXT"
            FAILED+=("$lin")
        fi
    done
fi

if [ ${#FAILED[@]} -gt 0 ]; then
    echo ""
    echo -e "${RED}✗${NC} Not changed: ${FAILED[*]}"
    if [ "$BUSY" = 1 ]; then
        echo "  Another certbot is still at work, so the rest was not tried. Run this"
        echo "  again later. Whether one is running: docker top ephem-certbot"
        exit 1
    fi
    echo "  Each of them changes at its next renewal all the same, when the reason"
    echo "  is gone (often: the domain no longer points here, or Let's Encrypt's"
    echo "  weekly limit). The renewal log: docker compose logs certbot"
    exit 1
fi
exit 0
