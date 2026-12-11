#!/bin/bash
# ──────────────────────────────────────────────
# ePHEM — Add domain(s)
#
# Gives each domain its OWN Let's Encrypt certificate and its own nginx
# server block. Nothing shared is expanded, so a later removal is a clean
# delete and one broken domain can never block another one's renewal.
#
# A domain that a certificate of your own covers (scripts/own-cert.sh, for
# servers that cannot use Let's Encrypt) is added with that certificate:
# Let's Encrypt is not asked, and its DNS record is not looked at.
#
# This adds routing only. It never creates a database: point the domain at a
# database of the same first label (training.pheoc.com → 'training') that you
# restore, duplicate or create from the Databases menu in manage.sh.
#
# Usage:
#   ./scripts/add-domain.sh training.pheoc.com
#   ./scripts/add-domain.sh training.pheoc.com simex.pheoc.com staging.pheoc.com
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
nginx_in_use || exit 1

if [ $# -lt 1 ]; then
    echo ""
    echo "Usage: ./scripts/add-domain.sh DOMAIN [DOMAIN2] [DOMAIN3] ..."
    echo ""
    echo "Examples:"
    echo "  ./scripts/add-domain.sh training.pheoc.com"
    echo "  ./scripts/add-domain.sh training.pheoc.com simex.pheoc.com"
    echo ""
    exit 1
fi

NEW_DOMAINS=("$@")

echo ""
echo "========================================="
echo "  ePHEM — Add domain(s)"
echo "========================================="
echo ""
echo "Requested: ${NEW_DOMAINS[*]}"
echo ""

# ── Step 1: prerequisites ────────────────────
if [ ! -f "$NGINX_ACTIVE" ]; then
    echo -e "${RED}✗${NC} nginx/active.conf not found. Run setup.sh first."
    exit 1
fi

if ! ssl_is_configured; then
    echo -e "${RED}✗${NC} HTTPS is not set up yet, so there is nothing to add a domain to."
    echo "  This server answers on every hostname over HTTP already. Set up SSL"
    echo "  for all of your domains in one go:"
    echo ""
    echo "    bash scripts/ssl-setup.sh $(IFS=,; echo "${NEW_DOMAINS[*]}") you@example.org"
    echo ""
    exit 1
fi

# ── Step 2: which of them are actually new ───
mapfile -t CURRENT < <(active_domains)
echo "Currently served: ${CURRENT[*]:-(none)}"
echo ""

certs_refresh

CANDIDATES=()
for d in "${NEW_DOMAINS[@]}"; do
    if ! valid_domain "$d"; then
        echo -e "${RED}✗${NC} '$d' is not a valid domain name — skipping"
        continue
    fi
    if printf '%s\n' "${CURRENT[@]:-}" | grep -qx "$d"; then
        echo -e "${YELLOW}!${NC} $d is already served — skipping"
        continue
    fi
    if forward_url_of "$d" >/dev/null; then
        echo -e "${YELLOW}!${NC} $d is forwarded to another server ($(forward_url_of "$d")): bash scripts/forward-site.sh remove $d first — skipping"
        continue
    fi
    if printf '%s\n' "${CANDIDATES[@]:-}" | grep -qx "$d"; then
        continue   # listed twice on the command line
    fi
    CANDIDATES+=("$d")
done

if [ ${#CANDIDATES[@]} -eq 0 ]; then
    echo ""
    echo "Nothing to do — every domain given is already configured."
    exit 0
fi

# A domain that a certificate of your own covers needs nothing from Let's
# Encrypt, and no DNS record the internet can see: it goes straight to nginx.
OWN_ADD=()
LE_CANDIDATES=()
for d in "${CANDIDATES[@]}"; do
    if OWN_NAME="$(own_cert_live_for "$d")"; then
        echo -e "${GREEN}✓${NC} $d: covered by your own certificate '$OWN_NAME' (valid until $(own_cert_date "$(own_cert_end_of "$OWN_NAME")")). Let's Encrypt is not asked."
        OWN_ADD+=("$d")
    else
        LE_CANDIDATES+=("$d")
    fi
done

# ── Step 3: DNS ──────────────────────────────
TO_ADD=()
if [ ${#LE_CANDIDATES[@]} -gt 0 ]; then
    echo ""
    echo "Checking DNS (each domain must point at this server: $(server_ip))..."
    for d in "${LE_CANDIDATES[@]}"; do
        OTHER_IP="$(dns_check "$d")"; RC=$?
        case $RC in
            0)  echo -e "  ${GREEN}✓${NC} $d" ;;
            1)  echo -e "  ${RED}✗${NC} $d does not resolve — ask IT for a DNS A record. Skipping."
                continue ;;
            2)  echo -e "  ${YELLOW}!${NC} $d resolves to $OTHER_IP, not $(server_ip)"
                read -r -p "     Try it anyway? [y/N]: " REPLY
                [[ "${REPLY:-N}" =~ ^[Yy]$ ]] || { echo "     Skipping $d"; continue; } ;;
        esac
        TO_ADD+=("$d")
    done
fi

if [ ${#TO_ADD[@]} -eq 0 ] && [ ${#OWN_ADD[@]} -eq 0 ]; then
    echo ""
    echo -e "${RED}✗ No domain was ready to add.${NC}"
    echo "  With a certificate of your own instead of Let's Encrypt (a server the"
    echo "  internet does not reach, or your organisation's own authority):"
    echo "    bash scripts/own-cert.sh install DOMAIN FILE [FILE...]"
    exit 1
fi

ISSUED=()
FAILED=()
if [ ${#TO_ADD[@]} -gt 0 ]; then
    # ── Step 4: email for the certificates ───────
    EMAIL="$(ssl_email)"
    if [ -z "$EMAIL" ]; then
        read -r -p "Email for certificate expiry notices: " EMAIL
        [ -z "${EMAIL:-}" ] && { echo "Cancelled."; exit 1; }
    fi

    # ── Step 5: one certificate per domain ───────
    echo ""
    echo -e "${BOLD}Issuing one certificate per domain${NC} (Let's Encrypt, webroot)"
    for d in "${TO_ADD[@]}"; do
        echo ""
        echo -e "  ${CYAN}→${NC} certbot certonly -d $d --cert-name $d"
        if issue_cert "$d" "$EMAIL" 2>&1 | sed 's/^/     /'; then
            ISSUED+=("$d")
        else
            echo -e "  ${RED}✗${NC} Certificate for $d failed — skipping this domain."
            FAILED+=("$d")
        fi
    done
fi

if [ ${#ISSUED[@]} -eq 0 ] && [ ${#OWN_ADD[@]} -eq 0 ]; then
    echo ""
    echo -e "${RED}✗ No certificate was issued — nothing changed.${NC}"
    echo "  Check that the domains point here and ports 80/443 are open."
    echo "  With a certificate of your own instead of Let's Encrypt:"
    echo "    bash scripts/own-cert.sh install DOMAIN FILE [FILE...]"
    exit 1
fi

# ── Step 6: rewrite nginx and reload ─────────
echo ""
echo "Updating nginx..."
certs_refresh
ALL=("${CURRENT[@]:-}" "${ISSUED[@]:-}" "${OWN_ADD[@]:-}")
CLEAN=()
for d in "${ALL[@]}"; do [ -n "$d" ] && CLEAN+=("$d"); done

render_active_conf "${CLEAN[@]}" || exit 1
nginx_apply || exit 1

# ── Summary ──────────────────────────────────
echo ""
echo "========================================="
ADDED=()
for d in "${ISSUED[@]:-}" "${OWN_ADD[@]:-}"; do [ -n "$d" ] && ADDED+=("$d"); done
echo -e "${GREEN}✓ Added: ${ADDED[*]}${NC}"
[ ${#FAILED[@]} -gt 0 ] && echo -e "${RED}✗ Failed: ${FAILED[*]}${NC}"
echo ""
if [ ${#ISSUED[@]} -gt 0 ]; then
    [ ${#OWN_ADD[@]} -gt 0 ] && echo "From Let's Encrypt: ${ISSUED[*]}"
    echo "Each one now has its own certificate, renewed on its own schedule."
fi
if [ ${#OWN_ADD[@]} -gt 0 ]; then
    echo "With your own certificate: ${OWN_ADD[*]}"
    echo "Renewing that one is yours: bash scripts/own-cert.sh list says when it ends."
fi
echo ""
echo -e "${BOLD}No database was created.${NC} With dbfilter on (subdomain = database"
echo "name), each domain serves the database named after its first label:"
echo ""
for d in "${ADDED[@]}"; do
    printf '  https://%-38s → database: %s\n' "$d" "${d%%.*}"
done
echo ""
echo "Put a database there with bash manage.sh, Databases (d):"
echo "  • Restore    — a snapshot or a VM migration"
echo "  • Duplicate  — a copy of an existing tenant"
echo "  • Create     — a fresh empty database"
echo "========================================="
echo ""
