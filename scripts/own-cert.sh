#!/bin/bash
# ──────────────────────────────────────────────
# ePHEM — HTTPS with a certificate of your own
#
# For a server that cannot use Let's Encrypt: the internet does not reach it
# (Let's Encrypt has to, on ports 80 and 443), or your organisation issues
# its own certificates. You bring the files, the nginx on this server serves
# them. Let's Encrypt is not asked anything for such a domain.
#
# The files, as your authority gave them (text .pem .crt .cer .key, or their
# binary form), in any order:
#   the certificate   for the domain(s) of this server
#   its key           made together with the request; without a passphrase
#   the chain         the authority's own certificate(s), when it gave any
#                     (often called chain, ca-bundle or intermediate)
# One file that holds all of them works too.
#
# Usage:
#   bash scripts/own-cert.sh install DOMAIN[,DOMAIN2] FILE [FILE...]
#       the first time for a domain: turns HTTPS on for it, or adds it
#   bash scripts/own-cert.sh install FILE [FILE...]
#       the next certificate (a renewal): takes the place of the one in
#       use, with no downtime
#   bash scripts/own-cert.sh check [DOMAIN] FILE [FILE...]
#       reads the files and says what it finds; changes nothing
#   bash scripts/own-cert.sh list
#   bash scripts/own-cert.sh remove NAME
#       to go back to Let's Encrypt, or once its domains are gone
#
# Before anything changes the files are checked: the key belongs to the
# certificate and has no passphrase, the certificate is in date and is for
# the domain, the chain fits. Then nginx tests the result. A refusal at any
# step leaves the server exactly as it was.
#
# ePHEM keeps its own copy, inside the same store as the Let's Encrypt
# certificates: the files you gave are not needed here afterwards. The
# backups do not hold that store: keep the files somewhere safe as well.
#
# Renewing is yours: nobody can renew such a certificate for you. ePHEM
# warns from 30 days before its end, on the first screen of manage.sh and in
# the nightly backup log.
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

usage() {
    echo ""
    echo "HTTPS with a certificate of your own (where Let's Encrypt cannot be used)."
    echo ""
    echo "  bash scripts/own-cert.sh install DOMAIN FILE [FILE...]   first time for a domain"
    echo "  bash scripts/own-cert.sh install FILE [FILE...]          the next certificate (renewal)"
    echo "  bash scripts/own-cert.sh check [DOMAIN] FILE [FILE...]   read the files, change nothing"
    echo "  bash scripts/own-cert.sh list"
    echo "  bash scripts/own-cert.sh remove NAME"
    echo ""
    echo "The files: the certificate, its key (no passphrase) and the authority's chain"
    echo "file when there is one, in any order. One file that holds them all works too."
    echo ""
    echo "Example:"
    echo "  bash scripts/own-cert.sh install ephem.example.org /root/ephem.crt /root/ephem.key /root/chain.crt"
    echo ""
}

# ── The arguments: domains and files, told apart ──
DOMAINS=()
FILES=()
looks_like_file() {
    case "$1" in
        */*|*.crt|*.cer|*.pem|*.key|*.der|*.pfx|*.p12|*.p7b|*.txt|*.csr|*.bundle) return 0 ;;
    esac
    return 1
}
read_args() {
    local a d
    for a in "$@"; do
        a="${a/#\~/$HOME}"
        if [ -d "$a" ]; then
            echo -e "${RED}✗${NC} $a is a folder: name the files in it."
            exit 1
        elif [ -f "$a" ]; then
            if [ ! -r "$a" ]; then
                echo -e "${RED}✗${NC} $a cannot be read by this user. Run this as the user who owns it (or with sudo)."
                exit 1
            fi
            if [ "$(wc -c < "$a" | tr -d '[:space:]')" -gt 1048576 ]; then
                echo -e "${RED}✗${NC} $a is larger than any certificate or key: not the right file."
                exit 1
            fi
            FILES+=("$a")
        elif looks_like_file "$a"; then
            echo -e "${RED}✗${NC} No such file: $a"
            exit 1
        else
            for d in ${a//,/ }; do
                d="$(printf '%s' "$d" | tr 'A-Z' 'a-z')"
                if ! valid_domain "$d" || valid_ipv4 "$d"; then
                    echo -e "${RED}✗${NC} '$d' is neither a file on this server nor a domain name"
                    echo "  (a domain is like ephem.example.org: no http://, no address)."
                    exit 1
                fi
                in_list "$d" "${DOMAINS[@]:-}" || DOMAINS+=("$d")
            done
        fi
    done
}

need_stack() {
    nginx_in_use || exit 1
    if [ ! -f "$NGINX_ACTIVE" ]; then
        echo -e "${RED}✗${NC} nginx/active.conf not found. Run setup.sh first."
        exit 1
    fi
    if ! command -v docker >/dev/null 2>&1; then
        echo -e "${RED}✗${NC} Docker is not installed. Run setup.sh first."
        exit 1
    fi
}

# ── Reading the files ─────────────────────────
OUT=""
val()  { printf '%s\n' "$OUT" | sed -n "s/^$1=//p" | head -n1; }
vals() { printf '%s\n' "$OUT" | sed -n "s/^$1=//p"; }

# Run the check; on a refusal say why and stop. STAGE is where the result is
# written inside the certificate store, or "-" for nothing at all.
read_files() {  # read_files STAGE
    local rc line
    echo "Reading ${#FILES[@]} file(s): ${FILES[*]##*/}"
    OUT="$(own_cert_check "$1" "${DOMAINS[*]:-}" "${FILES[@]}")"; rc=$?
    if [ "$rc" -eq 10 ] && [ -n "$(val refused)" ]; then
        echo ""
        printf '%b %s\n' "${RED}✗${NC}" "$(val refused)"
        while IFS= read -r line; do [ -n "$line" ] && echo "  $line"; done < <(vals hint)
        echo ""
        echo "Nothing was changed."
        exit 1
    fi
    if [ "$rc" -ne 0 ] || [ "$(val ok)" != 1 ]; then
        echo ""
        if [ -n "$(val failed)" ]; then
            printf '%b The files could not be checked: %s.\n' "${RED}✗${NC}" "$(val failed)"
        else
            echo -e "${RED}✗${NC} The files could not be checked: the certbot container did not run."
            echo "  Look at:  docker compose run --rm --entrypoint sh certbot -c 'echo it runs'"
        fi
        echo ""
        echo "Nothing was changed."
        exit 1
    fi
    NAME="$(val name)"; NAMES="$(val names)"; END="$(val end)"
    if ! _own_safe_name "$NAME" || ! [[ "$END" =~ ^[0-9]+$ ]] || [ -z "$NAMES" ]; then
        echo -e "${RED}✗${NC} The check gave an answer this script cannot read. Nothing was changed."
        exit 1
    fi
    echo ""
    printf '%b The certificate is for:  %s\n' "${GREEN}✓${NC}" "$NAMES"
    echo    "  Issued by:               $(val issuer)"
    echo    "  Valid until:             $(val end_date)  ($(val days) days)"
    case "$(val chain)" in
        1) echo "  Chain:                   none with it (the certificate alone is sent)" ;;
        *) echo "  Chain:                   $(( $(val chain) - 1 )) certificate(s) of the authority go with it" ;;
    esac
    echo    "  Key:                     belongs to it, no passphrase"
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        echo ""
        printf '%s\n' "$line" | fold -s -w 76 | sed 's/[[:space:]]*$//' | {
            IFS= read -r first; printf '%b %s\n' "${YELLOW}!${NC}" "$first"
            while IFS= read -r rest; do echo "  $rest"; done
        }
    done < <(vals note)
    return 0
}

# ── check ─────────────────────────────────────
cmd_check() {
    read_args "$@"
    [ ${#FILES[@]} -gt 0 ] || { usage; exit 1; }
    need_stack
    echo ""
    read_files -
    echo ""
    echo "Nothing was changed. To put it in:"
    echo "  bash scripts/own-cert.sh install ${DOMAINS[*]:+$(IFS=,; echo "${DOMAINS[*]}") }${FILES[*]}"
    echo ""
}

# ── list ──────────────────────────────────────
cmd_list() {
    local n users any=0
    need_stack
    certs_refresh
    echo ""
    while IFS= read -r n; do
        [ -n "$n" ] || continue
        [ "$any" = 1 ] || { echo "Your own certificates on this server:"; echo ""; }
        any=1
        users="$(own_cert_users "$n")"
        echo -e "  ${BOLD}$n${NC}"
        echo "     for:          $(own_cert_names_of "$n")"
        echo "     valid until:  $(own_cert_state_text "$(own_cert_end_of "$n")")"
        echo "     issued by:    $(own_cert_issuer_of "$n")"
        if [ -n "$users" ]; then
            echo "     used by:      $users"
        else
            echo "     used by:      no domain (to delete it: bash scripts/own-cert.sh remove $n)"
        fi
        echo ""
    done < <(own_certs)
    if [ "$any" = 0 ]; then
        echo "No certificate of your own on this server."
        if ssl_is_configured; then
            echo "Its domains use Let's Encrypt: bash manage.sh, Web access (w)."
        fi
        echo ""
        echo "To put one in:  bash scripts/own-cert.sh install DOMAIN FILE [FILE...]"
        echo ""
    fi
}

# ── install ───────────────────────────────────
# Bring nginx back to the config it had (PREV) after a change it refused.
put_config_back() {  # put_config_back PREV-FILE
    cp "$1" "$NGINX_ACTIVE"
    if [ "$(nginx_state)" = running ]; then
        dc exec -T nginx nginx -s reload </dev/null >/dev/null 2>&1 || dc restart nginx >/dev/null 2>&1 || true
    else
        dc up -d nginx >/dev/null 2>&1 || true
    fi
}

cmd_install() {
    local d STAGE PREV HTTPS_WAS other fp shown i TABLE_NOW CHANGED
    local -a SERVE=() ADDED=() FINAL=() WILL=() USING=()
    read_args "$@"
    [ ${#FILES[@]} -gt 0 ] || { usage; exit 1; }
    need_stack

    echo ""
    echo "========================================="
    echo "  ePHEM — a certificate of your own"
    echo "========================================="
    echo ""

    HTTPS_WAS=0; ssl_is_configured && HTTPS_WAS=1
    mapfile -t CURRENT < <(active_domains)

    # ── Step 1: read and check, into a waiting place ──
    own_cert_unstage
    STAGE=".stage-$$"
    read_files "/etc/letsencrypt/own/$STAGE"
    certs_refresh

    # ── Step 2: which domains it is for on this server ──
    if [ ${#DOMAINS[@]} -gt 0 ]; then
        SERVE=("${DOMAINS[@]}")
    else
        # The domains this server serves that the certificate covers.
        local EPHEM_SAVED="$EPHEM_OWN_TABLE"
        EPHEM_OWN_TABLE="$(printf 'new\t%s\t%s\t-' "$NAMES" "$END")"
        for d in "${CURRENT[@]:-}"; do
            [ -n "$d" ] || continue
            if _own_pick "$d" >/dev/null; then SERVE+=("$d"); fi
        done
        EPHEM_OWN_TABLE="$EPHEM_SAVED"
        if [ ${#SERVE[@]} -eq 0 ]; then
            # Nothing served yet that it covers. One plain name: that is the domain.
            case "$NAMES" in
                *' '*|'*.'*)
                    own_cert_unstage
                    echo ""
                    echo -e "${RED}✗${NC} Which domain should this server answer for with it?"
                    if [ ${#CURRENT[@]} -gt 0 ]; then
                        echo "  It covers none of the domains served now (${CURRENT[*]})."
                    fi
                    echo "  Name the domain, then the files:"
                    echo "    bash scripts/own-cert.sh install DOMAIN ${FILES[*]}"
                    echo ""
                    echo "Nothing was changed."
                    exit 1 ;;
                *)  SERVE=("$NAMES") ;;
            esac
        fi
    fi
    for d in "${SERVE[@]}"; do
        in_list "$d" "${CURRENT[@]:-}" || ADDED+=("$d")
    done
    for d in "${CURRENT[@]:-}" "${ADDED[@]:-}"; do [ -n "$d" ] && FINAL+=("$d"); done
    # The domains this certificate will really serve, of every one on this
    # server: it takes over wherever the rules put it first (scripts/
    # nginx-lib.sh, "A certificate of your own"), also for a domain that was
    # not named here, and another of yours can go before it for one that was.
    # Worked out on the table as it will be.
    TABLE_NOW="$EPHEM_OWN_TABLE"
    EPHEM_OWN_TABLE="$(printf '%s\n' "$TABLE_NOW" | awk -F'\t' -v n="$NAME" '$1 != "" && $1 != n'
                       printf '%s\t%s\t%s\t-\n' "$NAME" "$NAMES" "$END")"
    for d in "${FINAL[@]}"; do
        if [ "$(_own_pick "$d" || true)" = "$NAME" ]; then WILL+=("$d"); fi
    done
    EPHEM_OWN_TABLE="$TABLE_NOW"

    echo ""
    if [ "$HTTPS_WAS" = 0 ]; then
        echo "HTTPS is turned on for: ${SERVE[*]}"
    else
        [ ${#ADDED[@]} -gt 0 ] && echo "New on this server: ${ADDED[*]}"
        CHANGED=""
        for d in "${WILL[@]:-}"; do
            [ -n "$d" ] || continue
            in_list "$d" "${ADDED[@]:-}" || CHANGED="${CHANGED:+$CHANGED }$d"
        done
        [ -n "$CHANGED" ] && echo "The certificate changes for: $CHANGED"
        if [ ${#WILL[@]} -eq 0 ] && [ ${#ADDED[@]} -eq 0 ]; then
            echo "No domain changes its certificate: each one this covers has another of"
            echo "yours that goes first (said below). It is stored for the domains to come."
        fi
    fi

    # ── Step 3: into place, the one before kept aside ──
    PREV="$(mktemp)"
    cp "$NGINX_ACTIVE" "$PREV"
    if ! own_cert_put "$NAME" "$STAGE" >/dev/null 2>&1; then
        own_cert_unstage; rm -f "$PREV"
        echo -e "${RED}✗${NC} The certificate could not be stored. Nothing was changed."
        exit 1
    fi
    certs_refresh
    if ! own_cert_exists "$NAME"; then
        own_cert_undo "$NAME" >/dev/null 2>&1; certs_refresh; rm -f "$PREV"
        echo -e "${RED}✗${NC} The stored certificate could not be read back. Nothing was changed."
        exit 1
    fi

    # ── Step 4: nginx ──
    echo ""
    echo "Updating nginx..."
    if ! render_active_conf "${FINAL[@]}" || ! nginx_apply; then
        echo ""
        echo -e "${RED}✗${NC} nginx did not take the change. Putting everything back as it was..."
        own_cert_undo "$NAME" >/dev/null 2>&1
        put_config_back "$PREV"; rm -f "$PREV"
        certs_refresh
        echo "  Done: the server runs as before. Nothing was changed."
        exit 1
    fi
    rm -f "$PREV"
    own_cert_commit "$NAME" >/dev/null 2>&1 || true

    # ── Step 5: what nginx answers with now ──
    read -ra USING <<< "$(own_cert_users "$NAME")"
    fp="$(val fingerprint)"
    for d in "${SERVE[@]}"; do
        in_list "$d" "${USING[@]:-}" && continue
        # Another of your certificates goes first for this domain.
        other="$(own_cert_serving "$d" || true)"
        echo -e "  ${YELLOW}!${NC} $d is served with your certificate '$other', not this one: that one"
        echo "     names the domain itself, or ends later. To use the new one for it, remove"
        echo "     the other:  bash scripts/own-cert.sh remove $other"
    done
    for d in "${USING[@]:-}"; do
        [ -n "$d" ] || continue
        shown=""
        for i in 1 2 3 4 5; do
            shown="$(nginx_shows "$d")"
            [ -z "$shown" ] || [ "$shown" = "$fp" ] && break
            sleep 1
        done
        if [ -n "$shown" ] && [ "$shown" = "$fp" ]; then
            echo -e "  ${GREEN}✓${NC} nginx answers for $d with this certificate"
        elif [ -n "$shown" ]; then
            echo -e "  ${YELLOW}!${NC} nginx does not show this certificate for $d yet. Look again in a minute:"
            echo "     echo | openssl s_client -connect 127.0.0.1:443 -servername $d 2>/dev/null | openssl x509 -noout -enddate"
        fi
    done

    # ── Summary ──
    echo ""
    echo "========================================="
    if [ ${#USING[@]} -eq 0 ]; then
        echo -e "${YELLOW}! Your certificate is stored, but no domain uses it${NC}  (kept as '$NAME')"
    else
        echo -e "${GREEN}✓ Your certificate is in use${NC}  (kept as '$NAME')"
        echo ""
        for d in "${USING[@]}"; do echo "  https://$d"; done
    fi
    echo ""
    echo "It ends on $(own_cert_date "$END"). Renewing it is yours: ePHEM warns from"
    echo "$OWN_CERT_WARN_DAYS days before, on the first screen of manage.sh and in the backup log."
    echo "The next one goes in the same way, with no downtime:"
    echo "  bash scripts/own-cert.sh install NEW-FILES"
    echo ""
    echo "ePHEM keeps its own copy, so the files you gave are not needed on this server"
    echo "any more. Keep them somewhere safe off this server (the backups do not hold"
    echo "them: a rebuilt server needs them again), and delete the key here."
    for d in "${USING[@]:-}"; do
        [ -n "$d" ] || continue
        if lineage_for_domain "$d" >/dev/null 2>&1; then
            echo ""
            echo "The Let's Encrypt certificate of $d stays on this server, unused. To go"
            echo "back to it:  bash scripts/own-cert.sh remove $NAME"
            break
        fi
    done
    if [ ${#ADDED[@]} -gt 0 ]; then
        echo ""
        echo -e "${BOLD}No database was created.${NC} With database routing on, each domain serves"
        echo "the database named after its first label:"
        for d in "${ADDED[@]}"; do
            printf '  https://%-38s → database: %s\n' "$d" "${d%%.*}"
        done
        echo "Restore, duplicate or create it from: bash manage.sh, Databases (d)."
    fi
    # Certificates of your own that no domain uses any more (the one this
    # replaced, when it was kept under another name).
    for d in $(own_certs); do
        [ "$d" = "$NAME" ] && continue
        if [ -z "$(own_cert_users "$d")" ]; then
            echo ""
            echo "Your certificate '$d' is no longer used by any domain. To delete it:"
            echo "  bash scripts/own-cert.sh remove $d"
        fi
    done
    echo "========================================="
    echo ""
}

# ── remove ────────────────────────────────────
cmd_remove() {
    local NAME="${1:-}" d users next C EMAIL PREV=""
    local -a USERS=() BARE=()
    need_stack
    certs_refresh
    if [ -z "$NAME" ] || ! own_cert_exists "$NAME"; then
        [ -z "$NAME" ] || echo -e "${RED}✗${NC} No certificate of your own is kept as '$NAME'."
        cmd_list
        exit 1
    fi
    mapfile -t CURRENT < <(active_domains)
    users="$(own_cert_users "$NAME")"
    read -ra USERS <<< "$users"

    echo ""
    echo "Your certificate '$NAME'  (for: $(own_cert_names_of "$NAME"); valid until $(own_cert_date "$(own_cert_end_of "$NAME")"))"
    echo ""
    if [ ${#USERS[@]} -eq 0 ]; then
        echo "No domain uses it."
    else
        echo "After it is removed:"
        for d in "${USERS[@]}"; do
            if next="$(own_cert_live_for "$d" "$NAME")"; then
                echo "  • $d   → your certificate '$next'"
            elif next="$(lineage_for_domain "$d")"; then
                echo "  • $d   → its Let's Encrypt certificate (expires $(cert_expiry_of "$next"))"
            elif next="$(own_cert_for "$d" "$NAME")"; then
                echo -e "  • $d   → your certificate '$next', ${YELLOW}which is past its end${NC}"
            else
                echo -e "  • $d   → ${YELLOW}no certificate left${NC}"
                BARE+=("$d")
            fi
        done
    fi

    # A domain with nothing else: Let's Encrypt first, or it cannot stay.
    if [ ${#BARE[@]} -gt 0 ]; then
        echo ""
        echo "Without a certificate a domain cannot stay on HTTPS. Let's Encrypt can give"
        echo "one for: ${BARE[*]}"
        echo "It needs the domain to point at this server, and the internet to reach this"
        echo "server on ports 80 and 443."
        read -r -p "Ask Let's Encrypt now? [y/N]: " C || C=n
        if [[ ! "${C:-N}" =~ ^[Yy]$ ]]; then
            echo ""
            echo "Nothing was removed. To take a domain off this server instead:"
            echo "  bash scripts/remove-domain.sh ${BARE[0]}"
            exit 1
        fi
        EMAIL="$(ssl_email)"
        if [ -z "$EMAIL" ]; then
            read -r -p "Email for the certificate's expiry notices: " EMAIL || EMAIL=""
            [ -n "$EMAIL" ] || { echo "Nothing was removed."; exit 1; }
        fi
        for d in "${BARE[@]}"; do
            echo ""
            echo -e "  ${CYAN}→${NC} certbot certonly -d $d --cert-name $d"
            if ! issue_cert "$d" "$EMAIL" 2>&1 | sed 's/^/     /'; then
                echo ""
                echo -e "${RED}✗${NC} Let's Encrypt gave no certificate for $d. Nothing was removed:"
                echo "  $d keeps your certificate '$NAME'."
                exit 1
            fi
        done
        if [ -z "$(ssl_email)" ]; then env_write_key SSL_EMAIL "$EMAIL" || true; fi
        certs_refresh
    fi

    echo ""
    read -r -p "Remove '$NAME' from this server? [y/N]: " C || C=n
    [[ "${C:-N}" =~ ^[Yy]$ ]] || { echo "Nothing was removed."; exit 0; }

    # nginx first, the files after: the config is written as if the
    # certificate were gone already (it is only left out of the table here),
    # and its files are deleted once nginx runs without them. Should nginx
    # refuse, the config it goes back to still finds every file it names.
    if [ ${#USERS[@]} -gt 0 ]; then
        PREV="$(mktemp)"; cp "$NGINX_ACTIVE" "$PREV"
        EPHEM_OWN_TABLE="$(printf '%s\n' "$EPHEM_OWN_TABLE" | awk -F'\t' -v n="$NAME" '$1 != "" && $1 != n')"
        echo ""
        echo "Updating nginx..."
        if ! render_active_conf "${CURRENT[@]}" || ! nginx_apply; then
            echo ""
            echo -e "${RED}✗${NC} nginx did not take the change. Putting everything back as it was..."
            put_config_back "$PREV"; rm -f "$PREV"
            certs_refresh
            echo "  Done: the server runs as before. Nothing was removed."
            exit 1
        fi
        rm -f "$PREV"
    fi
    if ! own_cert_delete "$NAME" >/dev/null 2>&1; then
        certs_refresh
        echo -e "${YELLOW}!${NC} nginx no longer uses '$NAME', but its files could not be deleted from the"
        echo "  certificate store. Run this again to delete them."
        exit 1
    fi
    certs_refresh
    echo ""
    echo -e "${GREEN}✓ Removed: your certificate '$NAME'${NC}"
    for d in "${USERS[@]:-}"; do
        [ -n "$d" ] || continue
        if next="$(own_cert_serving "$d")"; then
            echo "  https://$d   now with your certificate '$next'"
        else
            echo "  https://$d   now with its Let's Encrypt certificate, renewed by itself"
        fi
    done
    echo ""
}

case "${1:-}" in
    install) shift; cmd_install "$@" ;;
    check)   shift; cmd_check "$@" ;;
    list)    cmd_list ;;
    remove)  shift; cmd_remove "$@" ;;
    ""|-h|--help|help) usage ;;
    *)       echo -e "${RED}✗${NC} Unknown: $1"; usage; exit 1 ;;
esac
