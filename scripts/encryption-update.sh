#!/bin/bash
# ──────────────────────────────────────────────
# ePHEM: bring this server's encryption up to what these scripts set up today
#
# A git pull changes the scripts, not the server. A server set up before
# keeps what it had: an nginx too old for the post-quantum key exchange, an
# nginx config written before, certificates with a key on a 256-bit curve
# (HARDENING.md, section 5f). This finds what is behind and applies it, in
# this order:
#
#   1. nginx itself, when it is too old (OpenSSL older than 3.5): a newer
#      image is downloaded, the config this server has is tried on it, and
#      nginx is started again with it. The one step with an interruption:
#      a few seconds without the site. An image that does not start is
#      taken back and the nginx of before runs again.
#   2. The nginx config, when it was written before: written again, tested
#      first, reloaded. A refused config is rolled back.
#   3. The renewal of certificates, when the certbot container still runs
#      the command of before.
#   4. Each Let's Encrypt certificate nginx serves with a key on a 256-bit
#      curve: a new one with a P-384 key (scripts/rekey-certs.sh).
#
# Odoo is not restarted and no database is touched. What only a person can
# change is named at the end and left alone: a certificate of your own with
# such a key, and backups encrypted to a classic key.
#
# Usage:  bash scripts/encryption-update.sh           what is behind, one question, then all of it
#         bash scripts/encryption-update.sh --check   what is behind; changes nothing (exit 3 when something is)
#         bash scripts/encryption-update.sh --yes     no question
#
# This is update 1 of a server's setup: bash scripts/server-update.sh, or
# bash manage.sh, u (Update), then s, runs it with the updates that came
# after it and records that it was applied (scripts/updates/). Run by
# itself it does the same work and records nothing.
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

MODE=ask
for a in "$@"; do
    case "$a" in
        --check)   MODE=check ;;
        --yes|-y)  MODE=yes ;;
        -h|--help) sed -n '2,34p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)         echo -e "${RED}✗${NC} Unknown option: $a (see: bash scripts/encryption-update.sh --help)"; exit 1 ;;
    esac
done

# ── Is there anything of this kind on this server? ──
case "$(_env_val SERVER_ACCESS)" in
    direct)
        echo -e "${GREEN}✓${NC} Nothing to bring up to date: this server runs without nginx, so there is no HTTPS here."
        exit 0 ;;
    proxy)
        case "$(_env_val PROXY_BIND_HOST)" in
            127.*) echo -e "${CYAN}→${NC} HTTPS is held by your own reverse proxy on this server: nothing to change in ePHEM's containers." ;;
            *)     echo -e "${CYAN}→${NC} HTTPS is held by the reverse proxy on another machine: nothing to change on this server." ;;
        esac
        echo "  The two lines that give that proxy the same key exchange order: HARDENING.md, section 5f."
        exit 0 ;;
esac
if ! ssl_is_configured; then
    echo -e "${GREEN}✓${NC} Nothing to bring up to date: HTTPS is not set up on this server."
    echo "  When it is (bash manage.sh, w, then s), it starts with the settings of today."
    exit 0
fi
if ! docker info >/dev/null 2>&1; then
    echo -e "${RED}✗${NC} Docker does not answer, so the server cannot be asked. Is it running? (docker ps)"
    exit 1
fi

# ── What is behind ────────────────────────────
PENDING=""; IMG=0; CONF=0; CONF_HAS=""; LOOP=0; CERTS=(); OWN=(); BKEY=0
look() {  # asks the server; 1 when it could not be asked
    local kind name
    PENDING="$(enc_pending)" || return 1
    IMG=0; CONF=0; CONF_HAS=""; LOOP=0; CERTS=(); OWN=(); BKEY=0
    while IFS="$(printf '\t')" read -r kind name; do
        case "$kind" in
            nginx-image)  IMG=1 ;;
            nginx-conf)   CONF=1; CONF_HAS="$name" ;;
            renewal-loop) LOOP=1 ;;
            cert)         CERTS+=("$name") ;;
            own)          OWN+=("$name") ;;
            backup-key)   BKEY=1 ;;
        esac
    done <<< "$PENDING"
    return 0
}
todo_count() { echo $(( IMG + CONF + LOOP + ${#CERTS[@]} )); }

show_todo() {
    local n=0
    if [ "$IMG" = 1 ]; then
        n=$((n + 1))
        echo -e "  ${BOLD}$n. nginx itself${NC} is too old for the post-quantum key exchange (it needs OpenSSL 3.5)."
        echo "     A newer nginx image is downloaded and nginx is started again with it:"
        echo "     a few seconds without the site. Its config is then written again."
    fi
    if [ "$CONF" = 1 ] && [ "$IMG" = 0 ]; then
        n=$((n + 1))
        echo -e "  ${BOLD}$n. The nginx config${NC} was written before: its key exchange line is"
        echo "     ${CONF_HAS:-(none)}"
        echo "     It is written again, tested first, and reloaded: no downtime."
    fi
    if [ "$LOOP" = 1 ]; then
        n=$((n + 1))
        echo -e "  ${BOLD}$n. The renewal of certificates${NC} still runs the command of before, which keeps"
        echo "     a P-256 key at every renewal. The certbot container is started again with the new one."
    fi
    if [ ${#CERTS[@]} -gt 0 ]; then
        n=$((n + 1))
        echo -e "  ${BOLD}$n. Certificates with a key on a 256-bit curve${NC}: ${CERTS[*]}"
        echo "     A new certificate with a $CERT_KEY_TEXT key for each, from Let's Encrypt: no downtime."
    fi
}

show_yours() {
    local n
    [ $(( ${#OWN[@]} + BKEY )) -gt 0 ] || return 0
    echo ""
    echo -e "  ${BOLD}Left for you${NC} (nothing here changes them):"
    for n in ${OWN[@]+"${OWN[@]}"}; do
        echo -e "  ${YELLOW}!${NC} Your own certificate $n has a key on a 256-bit curve. Ask whoever issues it"
        echo "     for one with a P-384 or an RSA 3072 key, then put it in: bash manage.sh, w, then o"
    done
    if [ "$BKEY" = 1 ]; then
        echo -e "  ${YELLOW}!${NC} Backups are encrypted to a classic key, which rests on a 256-bit curve alone."
        echo "     A post-quantum key: README → Backups, \"A post-quantum key\""
    fi
}

echo ""
echo "========================================="
echo "  ePHEM: encryption, brought up to date"
echo "========================================="
echo ""
if ! look; then
    echo -e "${RED}✗${NC} The server could not be asked: nginx or the certificate store gave no answer."
    echo "  docker compose ps shows what runs. Nothing was changed."
    exit 1
fi

if [ "$(todo_count)" -eq 0 ]; then
    echo -e "${GREEN}✓${NC} Nothing to apply: nginx, its config, the renewal and the certificates it serves"
    echo "  are as these scripts set them up today."
    show_yours
    exit 0
fi

echo "  What these scripts set up today, and this server does not have yet:"
echo ""
show_todo
show_yours
echo ""
echo "  Odoo is not restarted, and no database is touched."

if [ "$MODE" = check ]; then
    echo "  To apply: bash scripts/encryption-update.sh"
    exit 3
fi
if [ "$MODE" = ask ]; then
    echo ""
    read -r -p "  Apply now? [Y/n]: " C || C=n
    if [[ "${C:-Y}" =~ ^[Nn] ]]; then echo "  Nothing was changed."; exit 0; fi
fi

# ── 1. nginx itself ───────────────────────────
# The image that runs is remembered: when the newer one refuses this
# server's config, or does not start, its name is given back to the one of
# before, so that nothing started later picks up an nginx that does not work
# here.
update_nginx() {
    local cid name old new out i
    cid="$(dc ps -aq nginx 2>/dev/null | head -n 1)"
    name="$(docker inspect -f '{{.Config.Image}}' "$cid" 2>/dev/null)"
    old="$(docker inspect -f '{{.Image}}' "$cid" 2>/dev/null)"
    if [ -z "$name" ] || [ -z "$old" ]; then
        echo -e "  ${RED}✗${NC} No nginx container to update (docker compose ps)."
        return 1
    fi
    echo -e "  ${CYAN}→${NC} docker compose pull nginx"
    if ! out="$(dc pull -q nginx </dev/null 2>&1)"; then
        printf '%s\n' "$out" | tail -n 4 | sed 's/^/     /'
        echo -e "  ${RED}✗${NC} No nginx image could be downloaded (does this server reach Docker Hub?). nginx runs on as it is."
        return 1
    fi
    new="$(docker image inspect -f '{{.Id}}' "$name" 2>/dev/null)"
    if [ -z "$new" ] || [ "$new" = "$old" ]; then
        echo -e "  ${RED}✗${NC} There is no newer $name than the one that runs. nginx runs on as it is."
        return 1
    fi
    if ! out="$(nginx_test_fresh)"; then
        printf '%s\n' "$out" | tail -n 4 | sed 's/^/     /'
        docker tag "$old" "$name" >/dev/null 2>&1
        echo -e "  ${RED}✗${NC} The newer nginx refuses the config this server has. It was not started: nginx runs on as it is."
        return 1
    fi
    echo -e "  ${CYAN}→${NC} docker compose up -d --no-deps nginx   (the site is away for a few seconds)"
    dc up -d --no-deps nginx </dev/null >/dev/null 2>&1
    for i in 1 2 3 4 5 6 7 8 9 10; do
        [ "$(nginx_state)" = running ] && break
        sleep 1
    done
    sleep 1
    if [ "$(nginx_state)" != running ]; then
        docker tag "$old" "$name" >/dev/null 2>&1
        dc up -d --no-deps nginx </dev/null >/dev/null 2>&1
        echo -e "  ${RED}✗${NC} nginx did not start on the newer image. The one of before was started again (docker compose ps)."
        return 1
    fi
    echo -e "  ${GREEN}✓${NC} nginx runs on the newer image"
    return 0
}

FAILED=0
if [ "$IMG" = 1 ]; then
    echo ""
    echo -e "${BOLD}nginx itself${NC}"
    if update_nginx; then
        if [ "$(tls_groups)" != "$TLS_GROUPS_BEST" ]; then
            echo -e "  ${YELLOW}!${NC} That nginx does not know the post-quantum key exchange either. The config gets the best list it takes."
        fi
    else
        FAILED=1
    fi
fi

# ── 2. The nginx config ───────────────────────
# Asked again: a newer nginx takes a better list than the one that ran when
# the look above was taken.
if [ "$(tls_groups_in_conf)" != "$(tls_groups)" ]; then
    echo ""
    echo -e "${BOLD}The nginx config${NC}"
    tls_groups_catch_up || true
    if [ "$(tls_groups_in_conf)" = "$(tls_groups)" ]; then
        echo -e "  ${GREEN}✓${NC} key exchange line: $(tls_groups_in_conf)"
    else
        echo -e "  ${RED}✗${NC} The config was not changed (the lines above say why)."
        FAILED=1
    fi
fi

# ── 3. The certificates ───────────────────────
# Before the renewal container is started again: it renews as soon as it
# starts, and only one certbot can work at a time.
if [ ${#CERTS[@]} -gt 0 ]; then
    bash "$SCRIPT_DIR/scripts/rekey-certs.sh" "${CERTS[@]}" || FAILED=1
fi

# ── 4. The renewal of certificates ────────────
if [ "$LOOP" = 1 ]; then
    echo ""
    echo -e "${BOLD}The renewal of certificates${NC}"
    echo -e "  ${CYAN}→${NC} docker compose up -d --no-deps certbot"
    dc up -d --no-deps certbot </dev/null >/dev/null 2>&1
    if certbot_loop_asks_p384; then
        echo -e "  ${GREEN}✓${NC} the renewal now asks for $CERT_KEY_TEXT keys"
    else
        echo -e "  ${RED}✗${NC} The certbot container still runs the command of before (docker compose ps; docker compose logs certbot)."
        FAILED=1
    fi
fi

# ── What is left ──────────────────────────────
echo ""
if ! look; then
    echo -e "${YELLOW}!${NC} The server could not be asked again. See what is left with: bash scripts/encryption-update.sh --check"
    exit 1
fi
if [ "$(todo_count)" -eq 0 ] && [ "$FAILED" = 0 ]; then
    echo -e "${GREEN}✓${NC} Done: nginx, its config, the renewal and the certificates it serves are as these"
    echo "  scripts set them up today."
    show_yours
    exit 0
fi
echo -e "${RED}✗${NC} Not everything could be applied. Still behind:"
echo ""
show_todo
show_yours
echo ""
echo "  The lines above say why. Nothing is worse than before: what could not be"
echo "  changed runs as it did. Run this again once the reason is gone."
exit 1
