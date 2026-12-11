#!/bin/bash
# ──────────────────────────────────────────────
# ePHEM: sites of other servers, through this server's nginx
#
# This server holds the public address and nginx on 80/443. Another
# application on the network (OpenHIM, a log viewer, a dashboard) can be
# reached through it as well: its own domain, its own Let's Encrypt
# certificate (or a certificate of your own that covers it), and every
# request passed on to that machine, websockets and Authorization included.
#
# The list lives in .env (NGINX_FORWARDS), so adding or removing an ePHEM
# domain, or changing any nginx setting, writes these sites again.
#
# Usage:
#   bash scripts/forward-site.sh list
#   bash scripts/forward-site.sh add DOMAIN URL     add one, or point it at a new URL
#   bash scripts/forward-site.sh remove DOMAIN
#
#   bash scripts/forward-site.sh add openhim.example.org http://10.0.0.19:9000
#
# URL: http:// or https://, an IPv4 address, a port. No name: nginx looks a
# name up once, when it starts, and one that does not resolve then would keep
# nginx down, ePHEM with it. A service on this server itself: its LAN address,
# not 127.0.0.1 (that is nginx's own container).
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

usage() { sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

# Re-render with the ePHEM domains as they are, and reload. On any failure
# NGINX_FORWARDS goes back to what it was, so .env never lists a site that
# nginx does not serve.
apply_forwards() {  # apply_forwards OLD-NGINX_FORWARDS
    local old="$1" current=()
    mapfile -t current < <(active_domains)
    certs_refresh
    if render_active_conf "${current[@]}" && nginx_apply; then
        return 0
    fi
    env_write_key NGINX_FORWARDS "$old"
    echo -e "  ${YELLOW}!${NC} NGINX_FORWARDS in .env is back to what it was."
    return 1
}

# Can this server open a connection to the URL's address and port? A warning
# only: the other application may be down for a moment.
reachable() {  # reachable URL
    local hp host port
    hp="${1#*://}"; host="${hp%%:*}"
    case "$hp" in
        *:*) port="${hp##*:}" ;;
        *)   case "$1" in https://*) port=443 ;; *) port=80 ;; esac ;;
    esac
    timeout 5 bash -c ": </dev/tcp/$host/$port" 2>/dev/null
}

cmd_list() {
    local d u live state lin
    local -a lives=()
    nginx_in_use || exit 1
    mapfile -t lives < <(forwards_live)
    echo -e "${BOLD}Sites of other servers, through this nginx${NC} (NGINX_FORWARDS in .env)"
    if ! forwards_list >/dev/null; then
        echo ""
    fi
    if [ -z "$(forward_domains)" ]; then
        echo "  (none)"
        return 0
    fi
    certs_refresh
    while read -r d u; do
        if in_list "$d" "${lives[@]:-}"; then live="served"; else live="${YELLOW}not in nginx yet${NC}"; fi
        if lin="$(cert_dir_for "$d")"; then
            case "$lin" in
                own/*)  state="your own certificate ${lin#own/}" ;;
                *)      state="certificate until $(cert_expiry_of "${lin#live/}")" ;;
            esac
        else
            state="${YELLOW}no certificate${NC}"
        fi
        echo -e "  ${d}  →  ${u}   (${live}, ${state})"
    done < <(forwards_list 2>/dev/null)
}

cmd_add() {
    local d="${1:-}" url="${2:-}" old new e current=() email out rc ip lin
    [ -n "$d" ] && [ -n "$url" ] || usage
    nginx_in_use || exit 1
    url="${url%/}"
    if ! valid_domain "$d"; then
        echo -e "${RED}✗${NC} '$d' is not a domain name."
        exit 1
    fi
    if ! valid_forward_url "$url"; then
        echo -e "${RED}✗${NC} '$url' is not http://IPv4:PORT or https://IPv4:PORT."
        echo "     An address, not a name: nginx looks a name up once, when it starts, and one"
        echo "     that does not resolve then would keep nginx down, and ePHEM with it."
        exit 1
    fi
    case "$url" in
        *://127.*)
            echo -e "${RED}✗${NC} 127.x is nginx's own container, not this server. For a service on this server,"
            echo "     give the server's LAN address ($(server_ip)), with the port it listens on."
            exit 1 ;;
    esac
    if [ ! -f "$NGINX_ACTIVE" ] || ! ssl_is_configured; then
        echo -e "${RED}✗${NC} ePHEM has no HTTPS domain yet. Set that up first (bash manage.sh, Web access),"
        echo "     then forward other sites through the same nginx."
        exit 1
    fi
    mapfile -t current < <(active_domains)
    if in_list "$d" "${current[@]:-}"; then
        echo -e "${RED}✗${NC} $d is a domain of ePHEM on this server. Remove it there first if it should go elsewhere."
        exit 1
    fi
    old="$(_env_val NGINX_FORWARDS)"
    if ! forwards_list >/dev/null; then
        echo "     Fix NGINX_FORWARDS in .env first."
        exit 1
    fi

    echo ""
    echo -e "${BOLD}Forward $d to $url${NC}"
    if [ "$(forward_url_of "$d")" = "$url" ]; then
        echo -e "${GREEN}✓${NC} Already so. Nothing to do."
        exit 0
    fi

    if reachable "$url"; then
        echo -e "  ${GREEN}✓${NC} This server reaches ${url#*://}"
    else
        echo -e "  ${YELLOW}!${NC} This server cannot open a connection to ${url#*://} (down, a firewall, a wrong port?)."
        read -r -p "     Add it anyway? [y/N]: " C
        [[ "${C:-N}" =~ ^[Yy]$ ]] || { echo "  Cancelled. Nothing changed."; exit 0; }
    fi

    # A certificate first: nginx refuses a site without one.
    certs_refresh
    if lin="$(cert_dir_for "$d")"; then
        echo -e "  ${GREEN}✓${NC} Certificate found (${lin})"
    else
        ip="$(server_ip)"
        out="$(dns_check "$d")"; rc=$?
        case $rc in
            0)  echo -e "  ${GREEN}✓${NC} $d points at this server ($ip)" ;;
            1)  echo -e "  ${RED}✗${NC} $d does not resolve. Ask IT for a DNS A record to this server's public address."
                exit 1 ;;
            2)  echo -e "  ${YELLOW}!${NC} $d resolves to $out, not $ip (fine behind NAT, where this server only sees its LAN address)."
                read -r -p "     Ask Let's Encrypt anyway? [y/N]: " C
                [[ "${C:-N}" =~ ^[Yy]$ ]] || { echo "  Cancelled. Nothing changed."; exit 0; } ;;
        esac
        email="$(ssl_email)"
        if [ -z "$email" ]; then
            read -r -p "  Email for certificate expiry notices: " email
            [ -n "${email:-}" ] || { echo "  Cancelled. Nothing changed."; exit 1; }
        fi
        echo -e "  ${CYAN}→${NC} certbot certonly -d $d --cert-name $d"
        if ! issue_cert "$d" "$email" 2>&1 | sed 's/^/     /'; then
            echo -e "  ${RED}✗${NC} No certificate for $d. Nothing changed."
            echo "     It must point at this server, and port 80 must reach it from the internet."
            echo "     With a certificate of your own: bash scripts/own-cert.sh install $d FILE [FILE...]"
            exit 1
        fi
    fi

    # NGINX_FORWARDS: this entry replaced, or added at the end.
    new=""
    for e in $old; do
        [ "${e%%=*}" = "$d" ] && continue
        new="${new:+$new }$e"
    done
    new="${new:+$new }$d=$url"
    env_write_key NGINX_FORWARDS "$new"
    echo ""
    echo "Updating nginx..."
    apply_forwards "$old" || exit 1
    echo ""
    echo -e "${GREEN}✓${NC} https://$d now goes to $url"
    echo "  Its certificate renews with the others. The application there may need to know its"
    echo "  public address (https://$d) for links and redirects."
}

cmd_remove() {
    local d="${1:-}" old new e lin
    [ -n "$d" ] || usage
    nginx_in_use || exit 1
    old="$(_env_val NGINX_FORWARDS)"
    if ! forward_url_of "$d" >/dev/null; then
        echo -e "${YELLOW}!${NC} $d is not a forwarded site here. bash scripts/forward-site.sh list shows them."
        exit 0
    fi
    echo ""
    echo -e "${BOLD}Will stop forwarding:${NC} $d → $(forward_url_of "$d")"
    read -r -p "  Continue? [y/N]: " C
    [[ "${C:-N}" =~ ^[Yy]$ ]] || { echo "  Cancelled."; exit 0; }
    new=""
    for e in $old; do
        [ "${e%%=*}" = "$d" ] && continue
        new="${new:+$new }$e"
    done
    env_write_key NGINX_FORWARDS "$new"
    # nginx first: a certificate still named in the config cannot go.
    echo ""
    echo "Updating nginx..."
    apply_forwards "$old" || exit 1
    # Its own Let's Encrypt certificate goes with it. One shared with other
    # names, or a certificate of your own, stays.
    certs_refresh
    lin="$(lineage_for_domain "$d")" || lin=""
    if [ -n "$lin" ] && [ "$(cert_domains_of "$lin")" = "$d" ]; then
        if delete_cert "$lin" >/dev/null 2>&1; then
            echo -e "  ${GREEN}✓${NC} certificate '$lin' deleted"
        else
            echo -e "  ${YELLOW}!${NC} certificate '$lin' could not be deleted: it stays, renewed but unused."
        fi
    fi
    echo -e "${GREEN}✓${NC} $d is no longer forwarded"
}

case "${1:-}" in
    list)   cmd_list ;;
    add)    shift; cmd_add "$@" ;;
    remove) shift; cmd_remove "$@" ;;
    *)      usage ;;
esac
