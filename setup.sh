#!/bin/bash
# ──────────────────────────────────────────────
# ePHEM Setup Script
# Run this once after cloning the repo.
# ──────────────────────────────────────────────

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

# Shared with manage.sh and the scripts/ tools: the mode record (EPHEM_MODE in
# .env), compose files per mode, the instance roster. scripts/stack-lib.sh
EPHEM_ROOT="$(cd "$(dirname "$0")" && pwd)"

# ── macOS: a bash that can run this ───────────
# macOS still ships bash 3.2, and scripts/stack-lib.sh needs bash 4: loaded
# by 3.2, this script stopped right here with "declare: -A: invalid option".
# On a Mac only: go on under Homebrew's bash, which
# scripts/macos/newer-bash.sh finds or offers to install.
if [ "$(uname -s 2>/dev/null)" = Darwin ] && [ "${BASH_VERSINFO[0]:-0}" -lt 4 ]; then
    NEWER_BASH="$(bash "$EPHEM_ROOT/scripts/macos/newer-bash.sh")" || exit 1
    exec "$NEWER_BASH" "$0" "$@"
fi

# shellcheck source=scripts/stack-lib.sh
source "$EPHEM_ROOT/scripts/stack-lib.sh"
ephem_mode    # what this checkout is now (from .env, else from the files)

# Single modes mount addons/ and the ePHEM clone lives inside it as
# addons/$CORE_NAME (ePHEM-core). Repositories added later from manage.sh
# sit next to it. dev-multi uses odcaN/ the same way.
ADDONS_PARENT="$EPHEM_ROOT/addons"
CORE_TARGET="$ADDONS_PARENT/$CORE_NAME"
MIGRATED_SINGLE=false      # the old custom-addons/ layout was moved this run

get_server_ip() {
    # Try each source in turn, checking OUTPUT (not exit code): on macOS
    # `hostname -I` fails but the awk pipeline still exits 0, so an exit-code
    # `||` chain would never reach the BSD/`ipconfig` fallbacks.
    local ip=""
    ip=$(hostname -I 2>/dev/null | awk '{print $1}') || true
    [ -n "$ip" ] || ip=$(ipconfig getifaddr en0 2>/dev/null) || true   # macOS (Ethernet/primary)
    [ -n "$ip" ] || ip=$(ipconfig getifaddr en1 2>/dev/null) || true   # macOS (Wi-Fi on some models)
    [ -n "$ip" ] || ip=$(ip route get 1 2>/dev/null | awk '{print $7; exit}') || true
    [ -n "$ip" ] || ip="127.0.0.1"
    printf '%s\n' "$ip"
}

# Developer mode: make sure .env says where the dev Odoo ports listen.
# 0.0.0.0 (every interface) by default so a phone or a colleague on the LAN
# can open the instance; a developer who wants it local sets 127.0.0.1.
ensure_dev_bind_host() {
    [ -f .env ] || return 0
    if ! grep -q "^DEV_BIND_HOST=" .env; then
        printf '\n# Developer mode: where the dev Odoo ports listen. 0.0.0.0 = every interface\n# (phones and colleagues on the LAN can open it), 127.0.0.1 = this machine only.\nDEV_BIND_HOST=0.0.0.0\n' >> .env
        echo -e "  ${GREEN}✓${NC} DEV_BIND_HOST=0.0.0.0 added to .env (dev ports open on the LAN; set 127.0.0.1 to keep them local)"
    fi
}

# The address other devices on the LAN use. Under WSL2 the ports are published
# by Docker Desktop on the Windows host, so its adapter address is the right one.
get_lan_ip() {
    local ip=""
    if command -v ipconfig.exe >/dev/null 2>&1; then
        # </dev/null: a Windows program started from WSL drains the script's own
        # input, and the answers to the prompts that follow go with it.
        ip=$(ipconfig.exe 2>/dev/null </dev/null | tr -d '\r' | awk '/IPv4/ {print $NF}' \
             | grep -vE '^(127\.|169\.254\.|172\.(1[6-9]|2[0-9]|3[01])\.)' | head -n1) || true
    fi
    [ -n "$ip" ] || ip=$(get_server_ip)
    printf '%s\n' "$ip"
}

# Cross-platform URL opener: macOS `open`, WSL `wslview`/`explorer.exe`,
# Linux `xdg-open`. Returns non-zero if no opener is available.
open_url() {
    local url="$1"
    if command -v open >/dev/null 2>&1; then open "$url" >/dev/null 2>&1
    elif command -v wslview >/dev/null 2>&1; then wslview "$url" >/dev/null 2>&1
    elif command -v explorer.exe >/dev/null 2>&1; then explorer.exe "$url" >/dev/null 2>&1
    elif command -v xdg-open >/dev/null 2>&1; then xdg-open "$url" >/dev/null 2>&1
    else return 1; fi
}

# ── Secrets ───────────────────────────────────
# Random hex: no character that sed, psql, xargs or the odoo.conf parser could
# mangle, so a generated password survives every hop from .env to the database.
gen_secret() {  # gen_secret [BYTES]
    openssl rand -hex "${1:-24}" 2>/dev/null \
        || head -c "${1:-24}" /dev/urandom | od -An -tx1 | tr -d ' \n'
}

env_val() { grep "^$1=" .env 2>/dev/null | cut -d'=' -f2- | xargs || true; }

# The application's database role (POSTGRES_USER in .env, odoo when empty).
db_role() { local u; u=$(env_val POSTGRES_USER); printf '%s' "${u:-odoo}"; }

# Odoo's master password as the pbkdf2-sha512 hash Odoo verifies (passlib's
# format), so odoo.conf, which the container user has to be able to read, does
# not hold it in clear. The password goes in through the environment, never
# the command line. With this server's own python3, else with the one in the
# app image once that image is here (a server without python3, such as a
# minimal RHEL 8). Fails, and the caller keeps the plain value, with neither.
hash_admin_password() {  # hash_admin_password PASSWORD
    local img py='
import base64, hashlib, os
rounds = 600000
salt = os.urandom(16)
digest = hashlib.pbkdf2_hmac("sha512", os.environ["ODOO_PW"].encode(), salt, rounds)
ab64 = lambda raw: base64.b64encode(raw).decode().rstrip("=").replace("+", ".")
print("$pbkdf2-sha512$%d$%s$%s" % (rounds, ab64(salt), ab64(digest)))
'
    if command -v python3 >/dev/null 2>&1; then
        ODOO_PW="$1" python3 -I -c "$py"
        return
    fi
    img=$(stack_image)
    docker image inspect "$img" >/dev/null 2>&1 || return 1
    ODOO_PW="$1" docker run --rm --network none -e ODOO_PW --entrypoint python3 "$img" -I -c "$py" </dev/null
}

# Can the app image take the database password from its environment
# (PGPASSWORD) instead of Odoo's command line? Every published borrs/ephem
# release can, so an image that is not here yet counts as yes; an image that
# IS here is looked at, because with one that cannot (an old local build) the
# empty db_password line in odoo.conf would stop Odoo from starting.
image_reads_pgpassword() {
    local img; img=$(stack_image)
    docker image inspect "$img" >/dev/null 2>&1 || return 0
    docker run --rm --network none --entrypoint sh "$img" -c \
        'grep -q PGPASSWORD /usr/local/bin/wait-for-psql.py && grep -q "if ! grep" /entrypoint.sh' \
        </dev/null >/dev/null 2>&1
}

# Does the role exist in the running db container? Over the unix socket inside
# the container, which needs no password.
pg_role_exists() {  # pg_role_exists AS_ROLE ROLE
    [ "$(docker compose exec -T db psql -U "$1" -d postgres -Atc \
        "SELECT 1 FROM pg_roles WHERE rolname = '${2//\'/}'" </dev/null 2>/dev/null | tr -d '[:space:]')" = 1 ]
}

# Give a role the password .env holds. The statement goes in on stdin: the
# password is never on a command line (ps) and, quotes doubled, cannot end the
# string it sits in.
pg_set_password() {  # pg_set_password AS_ROLE ROLE PASSWORD
    local as="$1" role="$2" pw="$3"
    [[ "$role" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    pw="${pw//\'/\'\'}"
    printf 'ALTER ROLE "%s" PASSWORD '"'"'%s'"'"';\n' "$role" "$pw" \
        | docker compose exec -T db psql -U "$as" -d postgres -v ON_ERROR_STOP=1 >/dev/null 2>&1
}

# A server that follows "latest" moves to a newer release at any download,
# with nobody having chosen it. Asked once: stay on the release this server
# has now, and updates happen when someone picks a version in bash manage.sh.
# The release number is the image's own label, taken only when Docker Hub has
# a tag of that name (older images carry a label that is no release, and a
# pin nobody can download would stop the next update). No is remembered as
# EPHEM_IMAGE_TAG=latest. The tag is added here on the machine as well, so
# nothing is downloaded again.
pin_app_image() {
    local img="borrs/ephem:latest" ver office A
    if ! docker image inspect "$img" >/dev/null 2>&1; then
        echo "Downloading the app image…"
        docker_pull_with_diagnosis odoo || return 0
    fi
    ver=$(docker image inspect "$img" --format '{{index .Config.Labels "org.opencontainers.image.version"}}' 2>/dev/null) || ver=""
    if ! [[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || ! docker manifest inspect "borrs/ephem:$ver" >/dev/null 2>&1 </dev/null; then
        echo -e "${YELLOW}!${NC} The app image follows 'latest': its release number could not be confirmed on"
        echo "   Docker Hub (no internet, or an image from before the numbered releases)."
        echo "   Pin a release later: bash manage.sh, Update (u), then i."
        return 0
    fi
    echo ""
    echo "This server runs release $ver of the app image and follows 'latest': any later"
    echo "download would move it to a newer release without anyone choosing it."
    read -p "Keep it on $ver until you choose an update (bash manage.sh, u, then i)? [Y/n]: " A
    if [[ "${A:-Y}" =~ ^[Nn] ]]; then
        set_env_key EPHEM_IMAGE_TAG latest
        echo -e "${GREEN}✓${NC} Stays on 'latest' (EPHEM_IMAGE_TAG=latest in .env); not asked again"
        return 0
    fi
    docker tag "$img" "borrs/ephem:$ver"
    # The converter is released under the same number. Without one for this
    # release (here or on Docker Hub) it keeps following its own tag, so the
    # start below cannot fail on an image that does not exist.
    if office_converter_on && [ -z "$(env_val EPHEM_OFFICE_TAG)" ]; then
        office=$(docker image inspect borrs/ephem-office:latest --format '{{index .Config.Labels "org.opencontainers.image.version"}}' 2>/dev/null) || office=""
        if [ "$office" = "$ver" ]; then
            docker tag borrs/ephem-office:latest "borrs/ephem-office:$ver"
        elif ! docker manifest inspect "borrs/ephem-office:$ver" >/dev/null 2>&1 </dev/null; then
            set_env_key EPHEM_OFFICE_TAG latest
            echo -e "${YELLOW}!${NC} No office converter image for release $ver: the converter stays on 'latest' (EPHEM_OFFICE_TAG)"
        fi
    fi
    set_env_key EPHEM_IMAGE_TAG "$ver"
    echo -e "${GREEN}✓${NC} App image pinned to release $ver (EPHEM_IMAGE_TAG=$ver in .env)"
}

# Server mode: .env still has CHANGE_ME. Offer to fill the three secrets with
# random values (a person typing passwords into a production .env picks
# shorter ones). Returns 1 when declined, and the manual instructions follow.
offer_server_secrets() {
    echo ""
    echo -e "${YELLOW}!${NC} .env still has placeholder passwords."
    read -p "  Generate strong random passwords for the database and Odoo now? [Y/n]: " GEN_SECRETS
    [[ "${GEN_SECRETS:-Y}" =~ ^[Nn]$ ]] && return 1
    local master; master=$(gen_secret 16)
    set_env_key POSTGRES_PASSWORD "$(gen_secret)"
    set_env_key POSTGRES_ADMIN_PASSWORD "$(gen_secret)"
    set_env_key ODOO_ADMIN_PASSWORD "$master"
    chmod 600 .env 2>/dev/null || true
    echo -e "  ${GREEN}✓${NC} Passwords generated and saved in .env (readable by you only)"
    echo ""
    echo -e "  Odoo master password (needed once, to create the first database):"
    echo -e "     ${BOLD}${GREEN}$master${NC}"
    echo "  It is also in .env. The database passwords never need to be typed."
    return 0
}

# Server mode: the secrets in .env must be separate and long enough to hold.
server_secrets() {
    local pg adm mst
    if [ "$(env_val POSTGRES_USER)" = "postgres" ]; then
        echo -e "${RED}✗${NC} POSTGRES_USER=postgres: the application would run as the database superuser."
        echo "  Remove the line (the default, odoo, is an unprivileged role) and run setup again."
        ERRORS=$((ERRORS + 1))
    fi
    pg=$(env_val POSTGRES_PASSWORD); adm=$(env_val POSTGRES_ADMIN_PASSWORD); mst=$(env_val ODOO_ADMIN_PASSWORD)
    # The superuser has a password of its own. Sharing the application's would
    # hand the superuser to anything that holds the application's credential.
    if [ -z "$adm" ] || [ "$adm" = "$pg" ]; then
        set_env_key POSTGRES_ADMIN_PASSWORD "$(gen_secret)"
        echo -e "${GREEN}✓${NC} POSTGRES_ADMIN_PASSWORD set to its own random value (it used to be the application's password)"
    fi
    if [ -z "$mst" ]; then
        mst=$(gen_secret 16)
        set_env_key ODOO_ADMIN_PASSWORD "$mst"
        echo -e "${GREEN}✓${NC} ODOO_ADMIN_PASSWORD was empty: generated ${BOLD}$mst${NC} (saved in .env)"
    elif [ "${#mst}" -lt 12 ]; then
        echo -e "${YELLOW}!${NC} ODOO_ADMIN_PASSWORD is only ${#mst} characters. It is the only protection of the database manager"
        echo "   (create, drop and download every database) until that is switched off."
        read -p "  Replace it with a strong random one now? [Y/n]: " ROTATE_MASTER
        if [[ ! "${ROTATE_MASTER:-Y}" =~ ^[Nn]$ ]]; then
            mst=$(gen_secret 16)
            set_env_key ODOO_ADMIN_PASSWORD "$mst"
            echo -e "  ${GREEN}✓${NC} New Odoo master password: ${BOLD}${GREEN}$mst${NC}  (saved in .env)"
        fi
    fi
    [ "${#pg}" -ge 16 ] || echo -e "${YELLOW}!${NC} POSTGRES_PASSWORD is shorter than 16 characters; consider a longer one (openssl rand -hex 24)."
}

# Echoes the platform family: mac | windows | wsl | linux | unknown.
detect_platform() {
    case "$(uname -s 2>/dev/null || echo unknown)" in
        Darwin) echo mac ;;
        MINGW*|MSYS*|CYGWIN*) echo windows ;;
        Linux) if is_wsl; then echo wsl; else echo linux; fi ;;
        *) echo unknown ;;
    esac
}

# Under WSL the Windows drives (C:, D:, ...) appear as /mnt/c, /mnt/d. A
# checkout there does not work: on some drives git cannot set file
# permissions, so the clone of the ePHEM modules stops with "chmod ...
# Operation not permitted" (sed -i on .env fails the same way), and on the
# others every bind mount is much slower. findmnt knows such a drive by its
# drvfs mount (9p with aname=drvfs on WSL 2, drvfs on WSL 1); the path is the
# fallback when findmnt is missing.
on_windows_drive() {  # on_windows_drive DIR
    is_wsl || return 1
    local fs="" opts=""
    if command -v findmnt >/dev/null 2>&1 \
       && read -r fs opts < <(findmnt -n -o FSTYPE,OPTIONS -T "$1" 2>/dev/null); then
        case "$fs" in
            drvfs) return 0 ;;
            9p) case "$opts" in *drvfs*) return 0 ;; esac ;;
        esac
        return 1
    fi
    case "$1" in /mnt/[A-Za-z]|/mnt/[A-Za-z]/*) return 0 ;; esac
    return 1
}

# A checkout on a Windows drive stops here, before anything is written, with
# the commands that move it to the Ubuntu home folder. An install that already
# works there (its ePHEM clone is in place) is told to move and goes on, so
# updating it through setup.sh keeps working.
windows_drive_gate() {
    on_windows_drive "$EPHEM_ROOT" || return 0
    local g installed=false win name url
    for g in "$EPHEM_ROOT"/addons/*/.git "$EPHEM_ROOT"/odca*/*/.git \
             "$EPHEM_ROOT"/odca*/.git "$EPHEM_ROOT"/custom-addons/.git; do
        [ -d "$g" ] && { installed=true; break; }
    done
    win=$(wslpath -w "$EPHEM_ROOT" 2>/dev/null) || win=""
    # The same folder name keeps the same compose project, so the database
    # volume an earlier run created here is the one the new folder uses.
    name=$(basename "$EPHEM_ROOT")
    [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || name="\"$name\""
    url=$(git -C "$EPHEM_ROOT" remote get-url origin 2>/dev/null) \
        || url="https://github.com/borse/ephem_deployment_docker.git"

    echo ""
    if [ "$installed" = true ]; then
        echo -e "${YELLOW}!${NC} This folder is on a Windows drive: ${BOLD}${win:-$EPHEM_ROOT}${NC}"
    else
        echo -e "${RED}✗${NC} This folder is on a Windows drive: ${BOLD}${win:-$EPHEM_ROOT}${NC}"
    fi
    [ -n "$win" ] && echo "  (in Ubuntu: $EPHEM_ROOT)"
    echo "  ePHEM belongs in your Ubuntu home folder. On a Windows drive git cannot always"
    echo "  set file permissions (the download of the ePHEM modules then stops with"
    echo "  \"Operation not permitted\"), and Docker reads the files much more slowly."
    echo ""
    echo "  To move it, run these in this Ubuntu terminal:"
    echo ""
    if [ -f "$EPHEM_ROOT/.env" ]; then
        echo -e "    ${BOLD}cd \"$EPHEM_ROOT\" && $(compose_cmd_text) down${NC}    (stops ePHEM, keeps the data)"
    fi
    echo -e "    ${BOLD}cd ~${NC}"
    echo -e "    ${BOLD}git clone $url $name${NC}"
    if [ -f "$EPHEM_ROOT/.env" ]; then
        echo -e "    ${BOLD}cp \"$EPHEM_ROOT/.env\" ~/$name/${NC}    (the passwords of that data)"
    fi
    echo -e "    ${BOLD}cd ~/$name${NC}"
    echo -e "    ${BOLD}bash setup.sh${NC}"
    echo ""
    if [ -f "$HOME/.ssh/ephem_addons_deploy" ]; then
        echo "  The deploy key is in your Ubuntu home (~/.ssh) and keeps working:"
        echo "  there is no need to send it again."
        echo ""
    fi
    if [ "$installed" = true ]; then
        read -p "  Continue here this time anyway? [y/N]: " WIN_DRIVE_GO
        [[ "${WIN_DRIVE_GO:-N}" =~ ^[Yy]$ ]] && return 0
    fi
    exit 1
}

# Developer mode clones with the operator's OWN GitHub key and mounts the
# clones read-write, so it must run as the operator. Under sudo both break:
# ssh reads root's ~/.ssh (usually no key at all, hence a bare "no SSH access"
# even when the user's own key is fine), and everything created lands root-owned
# so the next non-sudo run cannot write to it.
refuse_sudo_dev() {
    [ "$(id -u)" -eq 0 ] || return 0
    local me; me="${SUDO_USER:-}"
    if [ -n "$me" ] && [ "$me" != "root" ]; then
        echo -e "  ${RED}✗${NC} Don't run developer mode under ${BOLD}sudo${NC}."
        echo ""
        echo -e "     ssh would look for your key in ${BOLD}$HOME/.ssh${NC} (root's), not"
        echo -e "     ${BOLD}$(eval echo "~$me")/.ssh${NC} — so GitHub access fails even when your key works."
        echo "     Files it creates would also be root-owned and unwritable afterwards."
        echo ""
        echo "     Docker does not need sudo here (your user is in the 'docker' group"
        echo "     if setup ran once). Re-run as yourself:"
        echo ""
        echo -e "         ${BOLD}bash setup.sh${NC}"
        echo ""
        exit 1
    fi
    echo -e "  ${YELLOW}!${NC} Running as root: the ePHEM clone will use root's SSH key ($HOME/.ssh)"
    echo "     and every file created here will be root-owned."
    return 0
}

# Beginner-friendly, step-by-step guidance shown when `ssh -T git@github.com`
# does not authenticate. Used by both the single- and multi-instance dev flows.
github_ssh_help() {
    local plat; plat="$(detect_platform)"
    echo ""
    echo -e "  ${BOLD}What developer mode needs (one-time):${NC}"
    echo "    Developer mode clones the ePHEM addons with YOUR personal GitHub"
    echo "    identity over SSH. Two things must both be true:"
    echo "      1. An SSH key exists on this machine and is added to your GitHub account."
    echo "      2. Your GitHub account has collaborator access to borse/ePHEM."
    echo ""
    if [ "$plat" = "wsl" ]; then
        echo -e "  ${YELLOW}On Windows:${NC} run every command below in the ${BOLD}Ubuntu${NC} terminal, not"
        echo "    PowerShell — the key must live in WSL's ~/.ssh (that's what setup.sh uses)."
        echo ""
    fi
    echo -e "  ${BOLD}Step 1${NC}  See if you already have a key (if it prints one, skip Step 2):"
    echo "            cat ~/.ssh/id_ed25519.pub"
    echo ""
    echo -e "  ${BOLD}Step 2${NC}  Create one (just press Enter at every prompt):"
    echo "            ssh-keygen -t ed25519 -C \"your@email.com\""
    echo ""
    echo -e "  ${BOLD}Step 3${NC}  Copy the PUBLIC key and add it to GitHub:"
    echo "            cat ~/.ssh/id_ed25519.pub          # copy the whole line"
    echo "            → https://github.com/settings/keys → 'New SSH key' → paste → save"
    echo ""
    echo -e "  ${BOLD}Step 4${NC}  Ask the ePHEM team to add your GitHub username as a collaborator"
    echo "            on borse/ePHEM (if they haven't already)."
    echo ""
    echo -e "  ${BOLD}Step 5${NC}  Verify, then re-run setup:"
    echo "            ssh -T git@github.com     # expect: Hi <you>! You've successfully authenticated"
    echo "            bash setup.sh"
    echo ""
}

# addons/$CORE_NAME holds files and is not a git clone: modules that were
# handed over as files and put there by hand (a server with no way out to
# GitHub), or somebody's work. Not ours to replace: setup used to remove the
# folder before downloading, whatever was in it.
core_folder_by_hand() { [ ! -d "$CORE_TARGET/.git" ] && [ -n "$(ls -A "$CORE_TARGET" 2>/dev/null)" ]; }

core_folder_by_hand_note() {
    local n=0 m
    for m in "$CORE_TARGET"/*/__manifest__.py; do [ -f "$m" ] && n=$((n + 1)); done
    echo -e "${YELLOW}!${NC} addons/$CORE_NAME holds files ($n module(s)) and is not a git clone: left as it is."
    echo "   Setup downloads nothing over it and has no origin to compare it with. Module"
    echo "   updates run on what is in it (bash manage.sh, u), after you replace the files."
    echo "   To have the modules from GitHub instead: move that folder away, then"
    echo "   bash scripts/clone-addons.sh"
}

# Every git source inside PARENT (addons/): fetch, say how far behind each
# is, offer ONE pull for all of them. Sets ADDONS_UPDATED=true when anything
# was pulled (the module update warning at the end depends on it).
check_addons_updates() {  # check_addons_updates PARENT
    local parent="$1" s dir cur behind
    local -a behind_dirs=()
    ADDONS_UPDATED=false
    while IFS= read -r s; do
        [ -n "$s" ] || continue
        dir="$parent/$s"
        if [ ! -d "$dir/.git" ]; then
            echo -e "${GREEN}✓${NC} addons/$s (a folder, not a git clone: nothing to fetch)"
            continue
        fi
        cur=$(git -C "$dir" branch --show-current 2>/dev/null) || cur=""
        # A fetch that fails gets one more try when the host has another way
        # that answers (port 443 where port 22 was closed since the clone).
        if [ -z "$cur" ] || ! { git -C "$dir" fetch origin 2>/dev/null \
                                || { deploy_route_repair "$dir" && git -C "$dir" fetch origin 2>/dev/null; }; }; then
            echo -e "${YELLOW}!${NC} addons/$s: could not reach origin — skipping the update check (no internet or SSH issue)"
            continue
        fi
        behind=$(git -C "$dir" rev-list HEAD..origin/"$cur" --count 2>/dev/null) || behind=0
        if [ "${behind:-0}" -gt 0 ] 2>/dev/null; then
            echo -e "${YELLOW}!${NC} addons/$s is $behind commit(s) behind on '$cur'"
            behind_dirs+=("$dir")
        else
            echo -e "${GREEN}✓${NC} addons/$s is up to date ('$cur')"
        fi
    done < <(addons_sources "$parent")
    [ "${#behind_dirs[@]}" -eq 0 ] && return 0
    echo ""
    read -p "  Pull updates now? [y/N]: " PULL_ADDONS
    if [[ "${PULL_ADDONS:-N}" =~ ^[Yy]$ ]]; then
        for dir in "${behind_dirs[@]}"; do
            if git -C "$dir" pull --ff-only; then
                echo -e "${GREEN}✓${NC} addons/$(basename "$dir") updated"
                ADDONS_UPDATED=true
            else
                echo -e "${RED}✗${NC} addons/$(basename "$dir"): pull failed (diverged or local changes): resolve it in bash manage.sh (c shows the local changes, p pulls)"
            fi
        done
    else
        echo "  Skipped — addons not updated"
    fi
}

# Poll until the Docker daemon answers, or time out. $1 = number of 3s tries.
wait_for_docker() {
    local tries="${1:-40}" i
    for i in $(seq 1 "$tries"); do
        docker info >/dev/null 2>&1 && return 0
        printf '.'
        sleep 3
    done
    return 1
}

# Make sure a working Docker Engine + Compose v2 exist BEFORE the rest of setup.
# Installing is opt-in (always asks first). On macOS/Windows/WSL, Docker Desktop
# is a GUI app on the host, so there we can only guide + wait for it to come up.
# Called twice (after the mode question, and after the macOS native question):
# the second call returns at once when the first one did the work.
DOCKER_READY=false
ensure_docker_ready() {
    [ "$DOCKER_READY" = true ] && return 0
    local plat SUDO=""
    plat="$(detect_platform)"
    [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1 && SUDO="sudo"

    # Running under Git Bash / MSYS on bare Windows (not WSL). ePHEM expects a
    # Linux environment — point the user at WSL before going further.
    if [ "$plat" = "windows" ]; then
        echo -e "${YELLOW}!${NC} You're running in Git Bash / MSYS, not WSL."
        echo "  ePHEM is designed to run inside WSL (Ubuntu). Set it up once:"
        echo ""
        echo "    1. Open PowerShell as Administrator and run:"
        echo -e "         ${BOLD}wsl --install -d Ubuntu${NC}"
        echo "    2. Reboot if asked, then open the 'Ubuntu' app from the Start menu."
        echo "    3. Inside Ubuntu, install git, then in your home folder (cd ~) clone the repo"
        echo "       and run: bash setup.sh"
        echo ""
        echo "  (Bind-mounts and Docker volumes are much faster under WSL than Git Bash.)"
        exit 1
    fi

    # ── 1. Is the docker CLI present at all? ──────────────────
    if ! command -v docker >/dev/null 2>&1; then
        echo -e "${YELLOW}!${NC} Docker is not installed on this machine."
        case "$plat" in
            linux)
                echo "  I can install Docker Engine for you using Docker's official script."
                read -p "  Install Docker now? [Y/n]: " DO_INSTALL
                if [[ "${DO_INSTALL:-Y}" =~ ^[Nn]$ ]]; then
                    echo "  No problem — install it yourself, then re-run this script:"
                    echo "    curl -fsSL https://get.docker.com | sh"
                    exit 1
                fi
                echo "  Installing Docker Engine (you may be prompted for your sudo password)…"
                if curl -fsSL https://get.docker.com | sh; then
                    echo -e "  ${GREEN}✓${NC} Docker Engine installed"
                    $SUDO systemctl enable --now docker >/dev/null 2>&1 \
                        || $SUDO service docker start >/dev/null 2>&1 || true
                    # root reaches Docker without the group, so the run goes
                    # on. Anyone else is added to it, and the group only
                    # counts from the next login: the run has to stop here.
                    if [ "$(id -u)" -ne 0 ] && ! groups 2>/dev/null | grep -q '\bdocker\b'; then
                        $SUDO usermod -aG docker "$USER" 2>/dev/null || true
                        echo ""
                        echo -e "  ${YELLOW}!${NC} Added '$USER' to the docker group — this needs a full re-login."
                        echo "     Log out and back in, then run:  bash setup.sh"
                        exit 0
                    fi
                else
                    echo -e "  ${RED}✗${NC} Automatic install failed."
                    echo "     Install manually: https://docs.docker.com/engine/install/"
                    exit 1
                fi
                ;;
            mac)
                if command -v brew >/dev/null 2>&1; then
                    echo "  Docker Desktop can be installed with Homebrew."
                    read -p "  Install it now (brew install --cask docker)? [Y/n]: " DO_INSTALL
                    if [[ "${DO_INSTALL:-Y}" =~ ^[Nn]$ ]]; then
                        echo "  Download it instead: https://docs.docker.com/desktop/install/mac-install/"
                        exit 1
                    fi
                    if brew install --cask docker; then
                        echo -e "  ${GREEN}✓${NC} Docker Desktop installed — launching it…"
                        open -a Docker 2>/dev/null || true
                    else
                        echo -e "  ${RED}✗${NC} brew install failed."
                        echo "     Download it: https://docs.docker.com/desktop/install/mac-install/"
                        exit 1
                    fi
                else
                    echo "  Install Docker Desktop for Mac, then re-run this script:"
                    echo "    https://docs.docker.com/desktop/install/mac-install/"
                    open_url "https://docs.docker.com/desktop/install/mac-install/" || true
                    exit 1
                fi
                ;;
            wsl)
                echo "  Inside WSL, Docker is provided by Docker Desktop on Windows:"
                echo "    1. Install Docker Desktop: https://docs.docker.com/desktop/install/windows-install/"
                echo "    2. Docker Desktop → Settings → Resources → WSL Integration → enable this distro."
                echo "    3. Make sure Docker Desktop is running."
                echo "  Then re-run this script."
                exit 1
                ;;
            *)
                echo "  Install Docker, then re-run this script: https://docs.docker.com/get-docker/"
                exit 1
                ;;
        esac
    fi

    # ── 2. Is the daemon reachable? (start it / wait for Desktop) ──
    if ! docker info >/dev/null 2>&1; then
        case "$plat" in
            mac)
                echo -e "${YELLOW}!${NC} Docker Desktop isn't running yet — please start it (whale icon)."
                printf "  Waiting for Docker to become ready"
                if wait_for_docker 40; then
                    echo -e "\n  ${GREEN}✓${NC} Docker is running"
                else
                    echo -e "\n  ${RED}✗${NC} Docker is still unreachable. Start Docker Desktop, then re-run: bash setup.sh"
                    exit 1
                fi
                ;;
            wsl)
                echo -e "${YELLOW}!${NC} Can't reach Docker from WSL. Start Docker Desktop on Windows and enable"
                echo "     WSL integration (Settings → Resources → WSL Integration → this distro)."
                printf "  Waiting for Docker to become ready"
                if wait_for_docker 40; then
                    echo -e "\n  ${GREEN}✓${NC} Docker is reachable from WSL"
                else
                    echo -e "\n  ${RED}✗${NC} Still unreachable. Fix WSL integration, then re-run: bash setup.sh"
                    exit 1
                fi
                ;;
            *)
                echo -e "${YELLOW}!${NC} Docker daemon isn't running — trying to start it…"
                $SUDO systemctl start docker >/dev/null 2>&1 \
                    || $SUDO service docker start >/dev/null 2>&1 || true
                if ! docker info >/dev/null 2>&1; then
                    if [ "$(id -u)" -ne 0 ] && ! groups 2>/dev/null | grep -q '\bdocker\b'; then
                        echo -e "  ${YELLOW}!${NC} '$USER' isn't in the docker group:  sudo usermod -aG docker $USER"
                        echo "     Then log out/in and re-run: bash setup.sh"
                    else
                        echo -e "  ${RED}✗${NC} Could not start Docker. Check: sudo systemctl status docker"
                    fi
                    exit 1
                fi
                echo -e "  ${GREEN}✓${NC} Docker daemon started"
                ;;
        esac
    fi

    # ── 3. Compose v2 present? ────────────────────────────────
    if ! docker compose version >/dev/null 2>&1; then
        echo -e "${RED}✗${NC} Docker Compose v2 is not available."
        echo "  Linux:        $SUDO apt-get install -y docker-compose-plugin"
        echo "  Mac/Windows:  update Docker Desktop to a recent version."
        exit 1
    fi

    echo -e "${GREEN}✓${NC} Docker is installed, running, and Compose v2 is available"
    DOCKER_READY=true
}

# ── Multi-instance addons folders ─────────────
# (The architecture guard and the pull diagnosis live in scripts/stack-lib.sh,
# shared with manage.sh.)

# Sanitise an instance name into the folder/service-safe form dev-instances.sh uses.
san_name() { printf '%s' "$1" | tr -c 'a-zA-Z0-9_-' '_'; }

multi_switch_branch() {
    # $1 = dir, $2 = branch. Widen the fetch refspec (single-branch clones only
    # track one branch), fetch that branch, then switch/checkout to it.
    local dir="$1" branch="$2"
    (
        cd "$dir" || exit 1
        git config remote.origin.fetch "+refs/heads/*:refs/remotes/origin/*"
        git fetch origin "$branch" || exit 1
        git switch "$branch" 2>/dev/null || git checkout "$branch"
    )
}

# "1 2" → "odca1 odca2"
odca_names() { local n out=""; for n in $1; do out="$out odca$n"; done; printf '%s' "${out# }"; }

prepare_multi_addons() {
    # $1 = branch, remaining args = every instance name.
    #
    # odcaN/ is the mounted parent; the ePHEM clone goes to odcaN/$CORE_NAME.
    # An instance with no clone yet gets one: the first by a single git
    # clone, the rest by copying that clone (.git included) and switching
    # the copy, so the branch is downloaded once. A clone that is already
    # there is never touched here: it may be on its own branch on purpose,
    # and switching is manage.sh, per instance.
    local branch="$1"; shift
    local repo; repo=$(git_url_ssh github.com "$CORE_REPO")
    local source_core="" name dir core cur

    echo ""
    echo -e "${CYAN}${BOLD}Preparing $CORE_NAME per instance (branch: $branch)${NC}"
    echo ""

    for raw in "$@"; do
        name=$(san_name "$raw")
        dir="odca$name"; core="$dir/$CORE_NAME"

        if [ -d "$core/.git" ]; then
            [ -z "$source_core" ] && source_core="$core"
            cur=$(git -C "$core" branch --show-current 2>/dev/null) || cur=""
            echo -e "  ${GREEN}·${NC} $core kept as it is (branch: ${cur:-(detached)})"
            continue
        fi

        # No clone here. A folder with files but no .git is someone's work,
        # not ours to replace.
        if [ -n "$(ls -A "$core" 2>/dev/null)" ]; then
            echo -e "  ${YELLOW}!${NC} $core has files but is not a git clone — left as it is."
            continue
        fi
        mkdir -p "$dir"
        if [ -z "$source_core" ]; then
            echo -e "  ${CYAN}⬇${NC} Cloning ePHEM ($branch) into $core (one download for all instances)…"
            rm -rf "$core"
            if ! git clone "$repo" --branch "$branch" --single-branch "$core" --progress; then
                echo -e "  ${RED}✗${NC} Clone failed — does branch '$branch' exist, and is your SSH key authorized?"
                rm -rf "$core"
                return 1
            fi
            source_core="$core"
        else
            echo -e "  ${CYAN}⧉${NC} Copying $source_core → $core (no re-download)…"
            rm -rf "$core"
            cp -a "$source_core" "$core"
            cur=$(git -C "$core" branch --show-current 2>/dev/null) || cur=""
            if [ "$cur" != "$branch" ] && ! multi_switch_branch "$core" "$branch"; then
                echo -e "  ${YELLOW}!${NC} $core copied, but could not switch it to '$branch' — left on '${cur:-(detached)}'."
                continue
            fi
        fi
        echo -e "  ${GREEN}✓${NC} $core ready (branch: $branch)"
    done
}

select_instance_layout() {
    # Sets DEV_LAYOUT to "single" or "multi". Auto-detects an existing
    # multi-instance setup so re-running setup doesn't silently clobber it.
    echo ""
    echo -e "${BOLD}Are you running a single Odoo or multiple Odoos side by side?${NC}"
    echo ""
    local default_choice=1 default_label="single-instance"
    if [ "$EPHEM_MODE" = dev-multi ] || \
       { [ -f docker-compose.dev-multi.yml ] && [ -f .dev-instances ] && [ -s .dev-instances ]; }; then
        default_choice=2
        default_label="multi-instance (instances: $(tr '\n' ' ' < .dev-instances 2>/dev/null | sed 's/ *$//'))"
    fi
    echo "  1) Single-instance — one Odoo on :8069"
    echo "  2) Multi-instance  — several Odoos on :8010, :8020, …  (scripts/dev-instances.sh)"
    echo ""
    echo "  Detected default: ${default_label}"
    read -p "Choose [1-2] (default: $default_choice): " LAYOUT_CHOICE
    case "${LAYOUT_CHOICE:-$default_choice}" in
        2) DEV_LAYOUT="multi" ;;
        *) DEV_LAYOUT="single" ;;
    esac
}

# Returning developers: day-to-day work is manage.sh's job, so offer it
# before the install steps run again. Continuing is safe (every step keeps
# data), it is just the long way round for a status check or a branch switch.
dev_returning_gate() {
    read -p "Have you already set up the ePHEM dev environment on this machine before? [y/N]: " ALREADY_SETUP
    echo ""
    if [[ ! "${ALREADY_SETUP:-N}" =~ ^[Yy]$ ]]; then
        echo -e "${CYAN}First-time setup — continuing with installation…${NC}"
        return 0
    fi
    echo "Welcome back. Day-to-day work lives in the management menu: status, addons"
    echo "and branches, restart + logs, module updates, doctor, databases, stack, app image."
    echo ""
    echo "  1) Open the management menu now          (bash manage.sh)"
    echo "  2) Re-run setup: refresh containers, add instances, change the layout"
    echo "  3) Exit"
    echo ""
    read -p "Choose [1-3] (default: 1): " R
    case "${R:-1}" in
        2) echo -e "${CYAN}Continuing with setup…${NC}" ;;
        3) echo "Exiting. Re-run anytime: bash setup.sh"; exit 0 ;;
        *) exec bash manage.sh ;;
    esac
}

windows_drive_gate

# ── Which modes this machine is offered ───────
# Server deploy is for a Linux server. Under WSL and on macOS, Docker is
# Docker Desktop on a personal machine: the entry is hidden there, and the
# numbers of the other two stay as they are (2 and 3). Two ways back to it:
#   bash setup.sh --force-server-mode    the override, on any machine
#   a checkout already set up as a server keeps the entry, so running setup
#   again on it (the way such an install is updated) still works.
PLATFORM="$(detect_platform)"
FORCE_SERVER_MODE=false
for _arg in "$@"; do
    if [ "$_arg" = "--force-server-mode" ]; then FORCE_SERVER_MODE=true; fi
done
SERVER_MODE_OFFERED=true
if [ "$PLATFORM" = wsl ] || [ "$PLATFORM" = mac ]; then
    SERVER_MODE_OFFERED=false
    if [ "$FORCE_SERVER_MODE" = true ]; then SERVER_MODE_OFFERED=true; fi
    if [ -f .env ] && [ "$EPHEM_MODE" = server ]; then SERVER_MODE_OFFERED=true; fi
fi
if [ "$SERVER_MODE_OFFERED" = true ]; then MODE_RANGE="1-3"; else MODE_RANGE="2-3"; fi

echo ""
echo "========================================="
echo "  ePHEM Setup"
echo "========================================="
echo ""
echo "What are you setting up?"
echo ""
if [ "$SERVER_MODE_OFFERED" = true ]; then
    echo -e "  ${BOLD}1)${NC} ${GREEN}Server deploy${NC}     — Production or staging server"
else
    echo "  Server deploy is available on Linux servers only."
fi
echo -e "  ${BOLD}2)${NC} ${YELLOW}Demo / Evaluate${NC}   — Try ePHEM locally (no development)"
echo -e "  ${BOLD}3)${NC} ${CYAN}Developer${NC}         — I'm a collaborator; I want to edit addons and use PyCharm"
echo ""
# A checkout that has been set up before defaults to what it already is.
DEFAULT_MODE_CHOICE=""
if [ -f .env ]; then
    case "$EPHEM_MODE" in
        server)        DEFAULT_MODE_CHOICE=1 ;;
        demo)          DEFAULT_MODE_CHOICE=2 ;;
        dev|dev-multi) DEFAULT_MODE_CHOICE=3 ;;
    esac
fi
if [ -n "$DEFAULT_MODE_CHOICE" ]; then
    if [ "$EPHEM_MODE_SOURCE" = env ]; then
        echo -e "  This checkout is set up as: ${BOLD}$(ephem_mode_label)${NC}  (EPHEM_MODE in .env)"
    else
        echo -e "  From the files here this checkout looks like: ${BOLD}$(ephem_mode_label)${NC}"
    fi
    read -p "Choose [$MODE_RANGE] (Enter keeps $DEFAULT_MODE_CHOICE): " MODE_CHOICE
    MODE_CHOICE="${MODE_CHOICE:-$DEFAULT_MODE_CHOICE}"
else
    read -p "Choose [$MODE_RANGE]: " MODE_CHOICE
fi

if [ "${MODE_CHOICE:-}" = 1 ] && [ "$SERVER_MODE_OFFERED" != true ]; then
    echo -e "${RED}✗${NC} Server deploy is available on Linux servers only."
    echo "  To run it on this machine anyway:  bash setup.sh --force-server-mode"
    exit 1
fi

case "${MODE_CHOICE:-}" in
    1) MODE="server" ;;
    2) MODE="demo" ;;
    3) MODE="developer" ;;
    *)
        if [ "$SERVER_MODE_OFFERED" = true ]; then
            echo -e "${RED}✗${NC} Invalid choice. Run the script again and choose 1, 2, or 3."
        else
            echo -e "${RED}✗${NC} Invalid choice. Run the script again and choose 2 or 3."
        fi
        exit 1
        ;;
esac

# ── Prerequisite: Docker, before the questions ─
# Checked here, as soon as the mode is known and before anything else is
# asked. Installing Docker can end the run (a user who is not root has to log
# in again before the docker group counts), and that used to happen after the
# last question: every answer was typed for nothing and had to be typed again.
# One case waits: a developer on macOS may still choose the native setup,
# which needs no Docker. That question comes further down, and Docker is
# checked right after it.
if [ "$MODE" != developer ] || [ "$PLATFORM" != mac ]; then
    echo ""
    ensure_docker_ready
fi

# ── Server: how people reach Odoo ─────────────
# SERVER_ACCESS in .env (saved at the end, with EPHEM_MODE). Running setup
# again switches between the three, and nothing is lost on the way: while
# nginx is off, nginx/active.conf and the certificates stay on disk, and
# choosing nginx again brings the domains and HTTPS back as they were.
SERVER_ACCESS=""
DIRECT_PORT=""
DIRECT_BIND_HOST=""          # direct: the address Odoo is published on, empty = every one
PROXY_SEEN=""                # proxy: the one machine connected to Odoo now, proposed as PROXY_FROM
PROXY_LOCAL=""               # proxy: a = the proxy runs on this server (Odoo on 127.0.0.1), b = another machine
CERT_ASKED=false             # nginx, no certificate yet: the HTTPS question was asked
CERT_DOMAIN=""               # its answers, saved as DOMAIN and SSL_EMAIL in .env
CERT_EMAIL=""
CERT_SOURCE=letsencrypt      # or "own": the organisation's own certificate, from CERT_FILES
CERT_FILES=()
PROXY_BIND_HOST=""
PROXY_FROM=""
PROXY_DOMAIN=""
SERVER_DATABASE=local        # server: local (ePHEM's own container) or external (another server)
DB_WAS_EXTERNAL=false        # what .env said before this run
DB_HOST_CHOICE=""            # external: the name in the database server's certificate
DB_HOST_IP_CHOICE=""         # its address, when no DNS knows the name
DB_PORT_CHOICE=5432
DB_ROLE_CHOICE=""            # the role ePHEM logs in with there (DB_ROLE in .env)
DB_PASSWORD_CHOICE=""        # its password there, typed here; empty keeps DB_PASSWORD of .env
DB_SSLMODE_CHOICE=verify-full  # how the connection is protected (DB_SSLMODE in .env)
DB_SSLMODE_WAS=verify-full   # what it was before this run (already on another server)
DB_PENDING=false             # true from the moment the answers are saved until that server passed its check
DB_MOVE=false                # this server's own databases are copied to the other server in this run
DB_OVERRIDE_WRITTEN=false    # the override file was rewritten by this run
DB_OLD_HOST=""; DB_OLD_HOST_IP=""; DB_OLD_PORT=""; DB_OLD_ROLE=""; DB_OLD_PASSWORD=""; DB_OLD_SSLMODE=""
# A run that moves the database to another server, or changes how that server
# is reached (address, role, password, protection, authority file), is not
# final until the server has passed its check, far below. Until then
# DB_PENDING is true, and whatever stops the run (a refused check, an error
# on the way, Ctrl-C) puts back what this server ran on: a restart of Odoo or
# tonight's backup never meets half a change.
#   coming from its own container: SERVER_DATABASE is local again; the answers
#     stay in .env for the next run, where they change nothing
#   already on another server: the settings it works with are put back
# odoo.conf needs nothing: its db_sslmode line changes only after the check.
# Can FILE be read as certificates, the way the check and Odoo will read it?
# Asked at the question, so that a damaged file is refused there and not at
# the end of the run. 0 as well when this machine has neither python3 nor
# openssl to test with: the check further down then says it.
ca_file_usable() {  # ca_file_usable FILE
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import ssl, sys; ssl.create_default_context(cafile=sys.argv[1])' "$1" >/dev/null 2>&1
    elif command -v openssl >/dev/null 2>&1; then
        openssl x509 -in "$1" -noout >/dev/null 2>&1
    else
        return 0
    fi
}

DB_NOTE_LOCAL="; The database is in this server's own container: no db_sslmode line."
# odoo.conf is written for the other server before that server is checked.
# When the change is undone, its note must not go on saying that the database
# is there.
odoo_conf_db_note_local() {
    local content
    [ -f odoo.conf ] || return 0
    content=$(awk -v note="$DB_NOTE_LOCAL" '
        /^; The database is on another server \(SERVER_DATABASE=external in \.env\)\. The$/ { skip = 1; print note; next }
        skip && /^;/ { next }
        { skip = 0; print }' odoo.conf 2>/dev/null) || return 0
    if [ -n "$content" ]; then printf '%s\n' "$content" > odoo.conf; fi
}

db_switch_undo() {
    [ "$DB_PENDING" = true ] || return 0
    DB_PENDING=false
    rm -f "$DB_CA_FILE.new" 2>/dev/null || true
    if [ "$DB_WAS_EXTERNAL" = true ]; then
        set_env_key DB_HOST "$DB_OLD_HOST" || true
        set_env_key DB_HOST_IP "$DB_OLD_HOST_IP" || true
        set_env_key DB_PORT "$DB_OLD_PORT" || true
        set_env_key DB_ROLE "$DB_OLD_ROLE" || true
        set_env_key DB_PASSWORD "$DB_OLD_PASSWORD" || true
        set_env_key DB_SSLMODE "$DB_OLD_SSLMODE" || true
        if [ "$DB_OVERRIDE_WRITTEN" = true ]; then
            server_override_write "$SERVER_ACCESS" external >/dev/null 2>&1 || true
        fi
        echo -e "${CYAN}→${NC} The database settings this server ran on were put back: what this run changed was not kept."
    else
        set_env_key SERVER_DATABASE local || true
        if [ "$DB_OVERRIDE_WRITTEN" = true ]; then
            server_override_write "$SERVER_ACCESS" local >/dev/null 2>&1 || true
        fi
        odoo_conf_db_note_local || true
    fi
}
trap db_switch_undo EXIT
OFFICE_CONVERTER_CHOICE=""   # server mode: 1 or 0, saved in .env below
HOST_UPDATES_CHOICE=""       # server mode: 1 or 0, empty where it cannot apply
HOST_REBOOT_TIME_CHOICE=""   # HH:MM on the server's clock, with choice 1
# The address and domain checks live in nginx-lib.sh; a subshell keeps its
# names out of this script.
nginx_lib() { ( source "$EPHEM_ROOT/scripts/nginx-lib.sh"; "$@" ); }
if [ "$MODE" = "server" ]; then
    echo ""
    echo "How will people reach ePHEM?"
    echo ""
    # Production first, the unprotected one last. The numbers changed in
    # December 2026 (direct was 1, nginx 2, the other machine 3), so a server
    # that already has a way in sees it marked: an old habit or an old note
    # must not switch it without a word.
    NOW_NGINX=""; NOW_PROXY=""; NOW_DIRECT=""
    case "$(env_get SERVER_ACCESS)" in
        nginx)  NOW_NGINX="  ${CYAN}← this server now${NC}" ;;
        proxy)  NOW_PROXY="  ${CYAN}← this server now${NC}" ;;
        direct) NOW_DIRECT="  ${CYAN}← this server now${NC}" ;;
    esac
    echo -e "  ${BOLD}1)${NC} Reverse proxy (nginx) run by setup on this server: production, your domain and HTTPS"
    echo -e "     (Let's Encrypt, or your own certificate), on ports 80/443$NOW_NGINX"
    echo -e "  ${BOLD}2)${NC} Reverse proxy you run yourself (nginx, Apache, etc.): production, your proxy holds the"
    echo -e "     domain and HTTPS, setup runs Odoo only. On this server or on another machine$NOW_PROXY"
    echo "     Setup gives you a ready config file for nginx or Apache. Using another proxy? Use that file as an example."
    echo -e "  ${BOLD}3)${NC} No reverse proxy, Odoo on a port: training or temporary, http://SERVER_IP:PORT"
    echo -e "     (8069 by default), no domain, no HTTPS$NOW_DIRECT"
    echo "     Not recommended for real production. Not for a server behind a proxy either: that is 2."
    echo ""
    case "$(server_access)" in
        direct) DEFAULT_ACCESS=3 ;;
        proxy)  DEFAULT_ACCESS=2 ;;
        *)      DEFAULT_ACCESS=1 ;;
    esac
    read -p "Choose [1-3] (Enter keeps $DEFAULT_ACCESS): " ACCESS_CHOICE
    case "${ACCESS_CHOICE:-$DEFAULT_ACCESS}" in
        1) SERVER_ACCESS=nginx ;;
        2) SERVER_ACCESS=proxy ;;
        3) SERVER_ACCESS=direct ;;
        *)
            echo -e "${RED}✗${NC} Invalid choice. Run the script again and choose 1, 2 or 3."
            exit 1
            ;;
    esac
    if [ "$SERVER_ACCESS" = direct ]; then
        # The port of the SERVER Odoo is published on (DIRECT_PORT in .env).
        # Inside the container Odoo always listens on 8069: the image's health
        # check and the restart commands probe that port. So only the
        # published side moves: "DIRECT_PORT:8069" in the override file, and
        # odoo.conf keeps xmlrpc_port = 8069.
        DIRECT_PORT=$(direct_port)
        echo ""
        while :; do
            read -p "Port on this server for Odoo [Enter keeps $DIRECT_PORT]: " PORT_CHOICE
            PORT_CHOICE="${PORT_CHOICE:-$DIRECT_PORT}"
            if ! [[ "$PORT_CHOICE" =~ ^[0-9]{1,5}$ ]] || [ "$PORT_CHOICE" -lt 1 ] || [ "$PORT_CHOICE" -gt 65535 ]; then
                echo -e "${RED}✗${NC} A port is a number from 1 to 65535."
                continue
            fi
            # Taken by something else on this server? The current Odoo holds
            # its own port (docker-proxy), so the port it already uses passes.
            if [ "$PORT_CHOICE" != "$(direct_port)" ] && command -v ss >/dev/null 2>&1 \
               && ss -ltnH 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${PORT_CHOICE}\$"; then
                echo -e "${RED}✗${NC} Port $PORT_CHOICE is already in use on this server (see: ss -ltnp). Choose another."
                continue
            fi
            DIRECT_PORT="$PORT_CHOICE"
            break
        done
        # Which address of the server answers (DIRECT_BIND_HOST in .env). It
        # used to be every address without a word: on a server with a public
        # address that is the internet, and no firewall setting changes it
        # (Docker publishes ports past ufw). Asked on a Linux server only:
        # under Docker Desktop the ports belong to the Windows or macOS host.
        DIRECT_BIND_HOST=$(env_get DIRECT_BIND_HOST)
        echo ""
        echo "  Reached this way Odoo has no HTTPS and no login throttle, and its RPC"
        echo "  endpoints are open: every password crosses the network readable. That is"
        echo "  for a training or a temporary setup on a closed network or a VPN, not for"
        echo "  real production. On the internet, choose the reverse proxy on this server"
        echo "  (1) instead."
        if [ "$(detect_platform)" = linux ] && command -v ip >/dev/null 2>&1; then
            LOCAL_IPS=()
            mapfile -t LOCAL_IPS < <(ip -o -4 addr show 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4}')
            echo ""
            echo "  Which address of this server should answer? It has: ${LOCAL_IPS[*]:-(none found)}"
            if [ -n "$DIRECT_BIND_HOST" ]; then HINT="Enter keeps $DIRECT_BIND_HOST, 'all' for every address"; else HINT="Enter keeps every address"; fi
            while :; do
                read -p "Address [$HINT]: " ANSWER
                ANSWER="${ANSWER:-${DIRECT_BIND_HOST:-all}}"
                case "$ANSWER" in all|ALL|0.0.0.0) DIRECT_BIND_HOST=""; break ;; esac
                if ! nginx_lib valid_ipv4 "$ANSWER"; then
                    echo -e "${RED}✗${NC} One IPv4 address of this server, or 'all'."
                    continue
                fi
                if [ "${#LOCAL_IPS[@]}" -gt 0 ] && ! nginx_lib in_list "$ANSWER" "${LOCAL_IPS[@]}"; then
                    echo -e "${RED}✗${NC} $ANSWER is not an address of this server (it has: ${LOCAL_IPS[*]}). Docker can only publish on one of those."
                    continue
                fi
                DIRECT_BIND_HOST="$ANSWER"
                break
            done
        fi
        echo -e "${GREEN}✓${NC} Odoo will be published on ${DIRECT_BIND_HOST:-every address of this server}, port $DIRECT_PORT  (http://${DIRECT_BIND_HOST:-SERVER_IP}:$DIRECT_PORT)"
    fi
    if [ "$SERVER_ACCESS" = proxy ]; then
        # Three answers, saved in .env with the override below:
        #   PROXY_BIND_HOST  the address of this server the proxy connects to.
        #                    Odoo is published there only, never on every
        #                    interface: 8069 (web) and 8072 (live updates).
        #   PROXY_FROM       the proxy machine's address as this server sees
        #                    it; scripts/proxy-firewall.sh lets only it in.
        #                    Optional: often not known yet when a server is
        #                    prepared (another team's machine), so it can be
        #                    set in .env later, followed by proxy-firewall.sh
        #                    apply. No firewall until then.
        #   PROXY_DOMAIN     the domain the proxy serves, for the config it
        #                    needs (nginx/proxy/PROXY_DOMAIN.conf for nginx,
        #                    PROXY_DOMAIN.apache.conf for Apache).
        #
        # Or the proxy runs on this server itself, installed outside Docker
        # (an nginx or Apache that already serves other sites here): Odoo is
        # then published on 127.0.0.1, which no other machine reaches, so
        # there is no PROXY_FROM and no firewall to ask about.
        PROXY_BIND_HOST=$(env_get PROXY_BIND_HOST)
        PROXY_LOCAL=a
        case "$(env_get SERVER_ACCESS):$PROXY_BIND_HOST" in
            proxy:127.*|*:) PROXY_LOCAL=a ;;
            proxy:*)        PROXY_LOCAL=b ;;
        esac
        echo ""
        echo "  Where does your proxy run?"
        echo -e "  ${BOLD}a)${NC} On this server, installed outside ePHEM's Docker setup (your own nginx on 80/443)"
        echo -e "  ${BOLD}b)${NC} On another machine (a ministry's edge proxy, for example)"
        echo ""
        while :; do
            read -p "Choose [a/b] (Enter keeps $PROXY_LOCAL): " ANSWER
            case "${ANSWER:-$PROXY_LOCAL}" in
                a|A) PROXY_LOCAL=a; break ;;
                b|B) PROXY_LOCAL=b; break ;;
                *)   echo -e "${RED}✗${NC} a or b." ;;
            esac
        done
    fi
    if [ "$SERVER_ACCESS" = proxy ] && [ "$PROXY_LOCAL" = a ]; then
        echo ""
        echo "  Your proxy on this server keeps the domain and the certificate and passes"
        echo "  requests to Odoo on 127.0.0.1, ports 8069 (web) and 8072 (live updates)."
        echo "  No other machine can reach those, so no firewall is needed."
        PROXY_BIND_HOST=127.0.0.1
        PROXY_FROM=""
    elif [ "$SERVER_ACCESS" = proxy ]; then
        echo ""
        echo "  The other machine's reverse proxy keeps the domain and the certificate"
        echo "  and passes requests to Odoo here. Odoo then runs with workers and trusts"
        echo "  that proxy's forwarded headers, so only that machine may reach it."
        echo ""
        LOCAL_IPS=()
        if command -v ip >/dev/null 2>&1; then
            mapfile -t LOCAL_IPS < <(ip -o -4 addr show 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4}')
        fi
        case "$PROXY_BIND_HOST" in ''|127.*) PROXY_BIND_HOST=$(get_server_ip) ;; esac
        while :; do
            read -p "Address of THIS server the proxy connects to [Enter keeps $PROXY_BIND_HOST]: " ANSWER
            ANSWER="${ANSWER:-$PROXY_BIND_HOST}"
            if ! nginx_lib valid_ipv4 "$ANSWER" || [ "$ANSWER" = 0.0.0.0 ] || [[ "$ANSWER" == 127.* ]]; then
                echo -e "${RED}✗${NC} One IPv4 address of this server, the one the other machine reaches (not 0.0.0.0 or 127.x)."
                continue
            fi
            if [ "${#LOCAL_IPS[@]}" -gt 0 ] && ! nginx_lib in_list "$ANSWER" "${LOCAL_IPS[@]}"; then
                echo -e "${RED}✗${NC} $ANSWER is not an address of this server (it has: ${LOCAL_IPS[*]}). Docker can only publish on one of those."
                continue
            fi
            PROXY_BIND_HOST="$ANSWER"
            break
        done
        PROXY_FROM=$(env_get PROXY_FROM)
        echo ""
        echo "  The proxy machine's address: once set, only it may reach Odoo here."
        echo "  Not known yet? Leave it empty and set PROXY_FROM in .env later, then run"
        echo "  bash scripts/proxy-firewall.sh apply  (its 'detect' finds the address once"
        echo "  the proxy is in use). Until then Odoo answers any machine that reaches it."
        if [ -n "$PROXY_FROM" ]; then HINT="Enter keeps $PROXY_FROM, 'none' empties it"; else HINT="Enter leaves it empty"; fi
        # Still open, and the proxy is already in use: the machines connected
        # to Odoo's ports are on screen, and when there is exactly one, Enter
        # takes it. An open server then closes at the next run of setup
        # instead of waiting for someone to edit .env.
        if [ -z "$PROXY_FROM" ]; then
            SEEN=$(bash "$EPHEM_ROOT/scripts/proxy-firewall.sh" peers 2>/dev/null </dev/null || true)
            if [ -n "$SEEN" ]; then
                echo ""
                echo "  Connected to Odoo's ports right now (connections, address):"
                printf '%s\n' "$SEEN" | sed 's/^/    /'
                if [ "$(printf '%s\n' "$SEEN" | grep -c .)" -eq 1 ]; then
                    PROXY_SEEN=$(printf '%s\n' "$SEEN" | awk '{print $2}')
                    HINT="Enter takes $PROXY_SEEN, the only machine connected; 'none' leaves it open"
                else
                    echo "  More than one: type the proxy's (it holds most of the connections)."
                fi
            fi
        fi
        while :; do
            read -p "Address of the proxy machine, as this server sees it [$HINT]: " ANSWER
            case "$ANSWER" in none|NONE) PROXY_FROM=""; break ;; esac
            ANSWER="$(printf '%s' "${ANSWER:-${PROXY_FROM:-$PROXY_SEEN}}" | tr ',' ' ' | xargs)"
            if [ -z "$ANSWER" ]; then
                PROXY_FROM=""
                break
            fi
            BAD=""
            for a in $ANSWER; do
                { nginx_lib valid_rpc_addr "$a" && [[ "$a" != *:* ]]; } || BAD="$BAD $a"
            done
            if [ -n "$BAD" ]; then
                echo -e "${RED}✗${NC} Not an IPv4 address or range:$BAD"
                continue
            fi
            PROXY_FROM="$ANSWER"
            break
        done
    fi
    if [ "$SERVER_ACCESS" = proxy ]; then
        PROXY_DOMAIN=$(env_get PROXY_DOMAIN)
        while :; do
            read -p "Domain the proxy serves (e.g. ephem.health.gov.xx)${PROXY_DOMAIN:+ [Enter keeps $PROXY_DOMAIN]}: " ANSWER
            ANSWER="${ANSWER:-$PROXY_DOMAIN}"
            if ! nginx_lib valid_domain "$ANSWER"; then
                echo -e "${RED}✗${NC} A domain name, like ephem.health.gov.xx."
                continue
            fi
            PROXY_DOMAIN="$ANSWER"
            break
        done
        # 8069 and 8072 free on this server? The current Odoo may hold them
        # already (a direct install): those are its own.
        if command -v ss >/dev/null 2>&1; then
            LISTENING=" $(ss -ltnH 2>/dev/null | awk '{print $4}' | tr '\n' ' ' || true)"
            for PORT in 8069 8072; do
                if [[ "$LISTENING" =~ [:.]${PORT}\  ]] && [ -z "$(docker port ephem-app "$PORT/tcp" 2>/dev/null)" ]; then
                    echo -e "${RED}✗${NC} Port $PORT is already in use on this server by something else (see: ss -ltnp). Free it, then run setup again."
                    exit 1
                fi
            done
        fi
        # The proxy here holds 80 and 443. Before it is installed, or while
        # this stack's own nginx still holds them (switching from 1), the
        # site cannot open yet: said now, not discovered later.
        if [ "$PROXY_LOCAL" = a ] && command -v ss >/dev/null 2>&1; then
            LISTENING=" $(ss -ltnH 2>/dev/null | awk '{print $4}' | tr '\n' ' ' || true)"
            OURS="$(docker ps -q --filter name='^ephem-nginx$' 2>/dev/null)"
            if [ -n "$OURS" ]; then
                echo -e "${CYAN}→${NC} ePHEM's own nginx holds ports 80/443 now. It is stopped below, then your proxy can take them."
            elif [[ "$LISTENING" =~ [:.]443\  ]]; then
                echo -e "${GREEN}✓${NC} Something already listens on port 443 here (your proxy, see: sudo ss -ltnp)."
            else
                echo -e "${YELLOW}!${NC} Nothing listens on port 443 yet: install your proxy (sudo apt install nginx), then use the config file below."
            fi
        fi
        if [ "$PROXY_LOCAL" = a ]; then
            echo -e "${GREEN}✓${NC} Odoo will answer 127.0.0.1:8069 and :8072, for this server only; your proxy serves https://$PROXY_DOMAIN"
        elif [ -n "$PROXY_FROM" ]; then
            echo -e "${GREEN}✓${NC} Odoo will answer $PROXY_BIND_HOST:8069 and :8072, for $PROXY_FROM only; the proxy serves https://$PROXY_DOMAIN"
        else
            echo -e "${YELLOW}!${NC} Odoo will answer $PROXY_BIND_HOST:8069 and :8072 for any machine that reaches it, until PROXY_FROM is set; the proxy serves https://$PROXY_DOMAIN"
        fi
    fi
    # HTTPS in this same run (nginx on this server, no certificate yet). The
    # domain and the email are asked here, saved as DOMAIN and SSL_EMAIL once
    # .env exists, and scripts/ssl-setup.sh runs at the end, when nginx is up.
    # Before this a new server started on plain HTTP and the first database,
    # with its passwords, could be created before anyone ran ssl-setup.sh.
    # The certificate is a Let's Encrypt one, or the organisation's own where
    # Let's Encrypt cannot be used (the internet does not reach the server,
    # or certificates come from its own authority): then its files are asked
    # for, and scripts/own-cert.sh checks them and puts them in at the end.
    if [ "$SERVER_ACCESS" = nginx ] && ! grep -Eq '^[^#]*ssl_certificate' nginx/active.conf 2>/dev/null; then
        CERT_ASKED=true
        CERT_EMAIL=$(env_get SSL_EMAIL)
        # An older .env may hold the server's IP address as DOMAIN: not a name
        # a certificate can be issued for.
        for d in $(env_get DOMAIN | tr ',' ' '); do
            if nginx_lib valid_domain "$d" && ! nginx_lib valid_ipv4 "$d"; then CERT_DOMAIN="${CERT_DOMAIN:+$CERT_DOMAIN,}$d"; fi
        done
        echo ""
        echo "HTTPS needs a domain name for this server. Its certificate is then a free"
        echo "  Let's Encrypt one, renewed by itself (the internet must reach this server"
        echo "  on ports 80 and 443), or your organisation's own: asked after the name."
        echo "  Without a domain the site is plain HTTP on the server's address: every"
        echo "  password crosses the network readable."
        if [ -n "$CERT_DOMAIN" ]; then HINT="Enter keeps $CERT_DOMAIN, 'none' for plain HTTP"; else HINT="Enter = none yet, plain HTTP"; fi
        while :; do
            read -p "Domain name of this server [$HINT]: " ANSWER
            case "$ANSWER" in none|NONE) CERT_DOMAIN=""; break ;; esac
            ANSWER="$(printf '%s' "${ANSWER:-$CERT_DOMAIN}" | tr ',' ' ' | xargs)"
            if [ -z "$ANSWER" ]; then
                CERT_DOMAIN=""
                break
            fi
            BAD=""
            for d in $ANSWER; do
                { nginx_lib valid_domain "$d" && ! nginx_lib valid_ipv4 "$d"; } || BAD="$BAD $d"
            done
            if [ -n "$BAD" ]; then
                echo -e "${RED}✗${NC} Not a domain name:$BAD  (like ephem.health.gov.xx: no http://, no address)"
                continue
            fi
            CERT_DOMAIN="$(printf '%s' "$ANSWER" | tr ' ' ',')"
            break
        done
        # Which certificate. With the organisation's own, its files: looked at
        # here only as far as this can be done before Docker is there (they
        # exist, a key is among them, the key is not locked); the full check
        # is scripts/own-cert.sh, at the end. No answer for the files goes
        # back to the choice.
        while [ -n "$CERT_DOMAIN" ]; do
            echo ""
            echo "The certificate for $CERT_DOMAIN:"
            echo "  1) Let's Encrypt: free, issued and renewed by itself. The domain must point"
            echo "     at this server, and the internet must reach it on ports 80 and 443."
            echo "  2) Your organisation's own: you give its files. For a server the internet"
            echo "     does not reach, or where certificates come from your own authority."
            echo "     Renewing it is yours; ePHEM warns you 30 days before it ends."
            read -p "Choice [1]: " ANSWER
            case "${ANSWER:-1}" in
                1) CERT_SOURCE=letsencrypt; break ;;
                2) CERT_SOURCE=own ;;
                *) echo -e "${RED}✗${NC} 1 or 2."; continue ;;
            esac
            echo ""
            echo "  The files, as your authority gave them: the certificate, its key (without a"
            echo "  passphrase) and the authority's chain file when there is one. Any order;"
            echo "  one file that holds them all works too."
            read -r -p "Paths of the files on this server, separated by spaces [Enter = back to the choice]: " ANSWER
            CERT_FILES=()
            BAD=""; LOCKED=""; KEY_SEEN=""; BINARY=""
            for f in $ANSWER; do
                f="${f/#\~/$HOME}"
                if [ ! -f "$f" ] || [ ! -r "$f" ] || [ ! -s "$f" ]; then BAD="$BAD $f"; continue; fi
                CERT_FILES+=("$(cd "$(dirname "$f")" && pwd)/$(basename "$f")")
                if ! grep -q -e '-----BEGIN' "$f" 2>/dev/null; then BINARY=1; fi
                if grep -q 'PRIVATE KEY-----' "$f" 2>/dev/null; then KEY_SEEN=1; fi
                if grep -q 'ENCRYPTED' "$f" 2>/dev/null; then LOCKED="$f"; fi
            done
            if [ ${#CERT_FILES[@]} -eq 0 ] && [ -z "$BAD" ]; then continue; fi
            if [ -n "$BAD" ]; then
                echo -e "${RED}✗${NC} Not a file this user can read (or empty):$BAD"
                continue
            fi
            if [ -n "$LOCKED" ]; then
                echo -e "${RED}✗${NC} The key in $LOCKED is locked with a passphrase, and nginx cannot ask for it."
                echo "   Take the passphrase off, into a new file (it asks for the passphrase once):"
                echo "     openssl pkey -in $LOCKED -out key-open.pem"
                echo "   Then give key-open.pem in place of the locked one."
                continue
            fi
            if [ -z "$KEY_SEEN" ] && [ -z "$BINARY" ]; then
                echo -e "${RED}✗${NC} None of these files holds the key. The key was made together with the"
                echo "   request to the authority; it starts with -----BEGIN PRIVATE KEY-----."
                continue
            fi
            break
        done
        if [ -n "$CERT_DOMAIN" ] && [ "$CERT_SOURCE" = own ]; then
            echo -e "${GREEN}✓${NC} HTTPS for $CERT_DOMAIN with your own certificate is set up at the end of this run"
        elif [ -n "$CERT_DOMAIN" ]; then
            while :; do
                read -p "Email for the certificate's expiry notices (a team mailbox)${CERT_EMAIL:+ [Enter keeps $CERT_EMAIL]}: " ANSWER
                ANSWER="${ANSWER:-$CERT_EMAIL}"
                if ! [[ "$ANSWER" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]; then
                    echo -e "${RED}✗${NC} An email address, like admin@health.gov.xx."
                    continue
                fi
                CERT_EMAIL="$ANSWER"
                break
            done
            echo -e "${GREEN}✓${NC} HTTPS for $CERT_DOMAIN is set up at the end of this run"
        else
            echo -e "${YELLOW}!${NC} No domain: plain HTTP. Run setup again once the server has one."
        fi
    fi
    # ── Server: where the database is ─────────
    # SERVER_DATABASE in .env (saved further down, once .env exists). It does
    # not depend on the answer above: each way in works with either. On
    # another server the connection is TLS with the certificate checked
    # unless a weaker protection is chosen on purpose (asked below), and Odoo
    # is not started until scripts/external-db.sh has checked that server,
    # further down.
    echo ""
    echo "Where is the database?"
    echo ""
    echo -e "  ${BOLD}1)${NC} On this server, in ePHEM's own container"
    echo -e "  ${BOLD}2)${NC} On another server: a PostgreSQL that ePHEM connects to over the network"
    echo ""
    if [ "$(server_database)" = external ]; then DB_WAS_EXTERNAL=true; DB_SSLMODE_WAS=$(db_sslmode); DEFAULT_DATABASE=2; else DEFAULT_DATABASE=1; fi
    read -p "Choose [1-2] (Enter keeps $DEFAULT_DATABASE): " DATABASE_CHOICE
    case "${DATABASE_CHOICE:-$DEFAULT_DATABASE}" in
        1) SERVER_DATABASE=local ;;
        2) SERVER_DATABASE=external ;;
        *)
            echo -e "${RED}✗${NC} Invalid choice. Run the script again and choose 1 or 2."
            exit 1
            ;;
    esac
    if [ "$SERVER_DATABASE" = external ]; then
        echo ""
        echo "  The other server already runs PostgreSQL and lets this server in."
        echo "  What to ask of its administrator, as one page: bash scripts/external-db.sh request"
        echo "  Setup checks every point of it before Odoo starts."
        echo ""
        # The name is what the certificate is checked against, so it is the
        # name written IN the certificate, not any name that reaches the server.
        DB_HOST_CHOICE=$(env_get DB_HOST)
        while :; do
            read -p "Name of the database server, as written in its certificate (or its address)${DB_HOST_CHOICE:+ [Enter keeps $DB_HOST_CHOICE]}: " ANSWER
            ANSWER="${ANSWER:-$DB_HOST_CHOICE}"
            if ! valid_db_host "$ANSWER"; then
                echo -e "${RED}✗${NC} A host name like db.health.gov.xx, or an IPv4 address."
                continue
            fi
            DB_HOST_CHOICE="$ANSWER"
            break
        done
        # A name no DNS knows (made up for the certificate, or kept in
        # /etc/hosts of this server): a container reads neither, so the
        # address goes into the override file with the name.
        if ! nginx_lib valid_ipv4 "$DB_HOST_CHOICE"; then
            DB_HOST_IP_CHOICE=$(env_get DB_HOST_IP)
            if [ -n "$DB_HOST_IP_CHOICE" ]; then HINT="Enter keeps $DB_HOST_IP_CHOICE, 'dns' when DNS knows the name"; else HINT="Enter when DNS knows the name"; fi
            while :; do
                read -p "Address of $DB_HOST_CHOICE [$HINT]: " ANSWER
                ANSWER="${ANSWER:-$DB_HOST_IP_CHOICE}"
                case "$ANSWER" in ''|dns|DNS) DB_HOST_IP_CHOICE=""; break ;; esac
                if ! nginx_lib valid_ipv4 "$ANSWER"; then
                    echo -e "${RED}✗${NC} One IPv4 address, like 10.0.0.12."
                    continue
                fi
                DB_HOST_IP_CHOICE="$ANSWER"
                break
            done
        fi
        DB_PORT_CHOICE=$(db_port)
        while :; do
            read -p "Port of PostgreSQL there [Enter keeps $DB_PORT_CHOICE]: " ANSWER
            ANSWER="${ANSWER:-$DB_PORT_CHOICE}"
            if ! [[ "$ANSWER" =~ ^[0-9]{1,5}$ ]] || [ "$ANSWER" -lt 1 ] || [ "$ANSWER" -gt 65535 ]; then
                echo -e "${RED}✗${NC} A port is a number from 1 to 65535."
                continue
            fi
            DB_PORT_CHOICE="$ANSWER"
            break
        done
        # The role and its password on that server are settings of their own
        # (DB_ROLE, DB_PASSWORD): POSTGRES_USER and POSTGRES_PASSWORD keep
        # describing this server's own container, untouched by this choice.
        DB_ROLE_CHOICE=$(db_role_external)
        while :; do
            read -p "Role ePHEM logs in with there [Enter keeps $DB_ROLE_CHOICE]: " ANSWER
            ANSWER="${ANSWER:-$DB_ROLE_CHOICE}"
            if ! [[ "$ANSWER" =~ ^[a-z_][a-z0-9_]{0,62}$ ]]; then
                echo -e "${RED}✗${NC} A role name: small letters, digits and _ (like odoo or ephem_app)."
                continue
            fi
            if [ "$ANSWER" = postgres ]; then
                echo -e "${RED}✗${NC} Not the administrator of that server: a role of its own for ePHEM."
                continue
            fi
            DB_ROLE_CHOICE="$ANSWER"
            break
        done
        # Letters, digits and a few signs: what .env, the compose file and
        # odoo.conf all carry unchanged. The request page says the same to the
        # administrator who sets it (scripts/external-db.sh request, point 3).
        while :; do
            if [ -n "$(env_get DB_PASSWORD)" ]; then HINT="Enter keeps the one in .env"; else HINT="Enter = setup makes a strong one, to be set on that server"; fi
            read -r -s -p "Its password there (hidden) [$HINT]: " ANSWER
            echo ""
            if [ -n "$ANSWER" ] && ! [[ "$ANSWER" =~ ^[A-Za-z0-9_.~+=@%^,:/-]{12,}$ ]]; then
                echo -e "${RED}✗${NC} 12 characters or more, from letters, digits and _ . ~ + = @ % ^ , : / -"
                echo "   (other signs do not survive the files it is written to). Ask for a long random one."
                continue
            fi
            DB_PASSWORD_CHOICE="$ANSWER"
            break
        done
        # How the connection is protected (DB_SSLMODE in .env). The first is
        # the recommended one and the default. The other two are for a server
        # whose certificate cannot be had, and each says what it leaves open.
        echo ""
        echo "  How is the connection to that server protected?"
        echo ""
        echo -e "  ${BOLD}1)${NC} Encrypted, and the server's certificate checked ${GREEN}(recommended)${NC}"
        echo "     Needs one public file from its administrator. Nobody can read along,"
        echo "     and no machine can pose as the database server."
        echo -e "  ${BOLD}2)${NC} Encrypted, certificate not checked"
        echo "     No file needed. Nobody can read along, but a machine on the network"
        echo "     that poses as the database server would not be noticed."
        echo -e "  ${BOLD}3)${NC} Not encrypted"
        echo "     Everything crosses the network readable. Only for two servers on a"
        echo "     network nobody else is on."
        echo ""
        case "$(db_sslmode)" in require) DEFAULT_PROTECTION=2 ;; disable) DEFAULT_PROTECTION=3 ;; *) DEFAULT_PROTECTION=1 ;; esac
        while :; do
            read -r -p "Choose [1-3] (Enter keeps $DEFAULT_PROTECTION): " ANSWER
            case "${ANSWER:-$DEFAULT_PROTECTION}" in
                1) DB_SSLMODE_CHOICE=verify-full; break ;;
                2) DB_SSLMODE_CHOICE=require; break ;;
                3) DB_SSLMODE_CHOICE=disable; break ;;
                *) echo -e "${RED}✗${NC} 1, 2 or 3." ;;
            esac
        done
        # The certificate authority file: public, kept in db-client/ and
        # mounted read only into the Odoo container. A file typed here waits
        # as ca.crt.new: the check further down reads that one, and it takes
        # the place of ca.crt only once the check has passed, so a server
        # that already runs on the other database keeps the file it works with.
        rm -f "$DB_CA_FILE.new"
        if [ "$DB_SSLMODE_CHOICE" = verify-full ]; then
            echo ""
            echo "  The certificate authority file of the database server: the public file that"
            echo "  signed its certificate (.crt or .pem), from its administrator. For a self"
            echo "  signed certificate, that certificate itself."
            while :; do
                if [ -s "$DB_CA_FILE" ]; then HINT=" [Enter keeps $DB_CA_FILE]"; else HINT=""; fi
                read -r -p "Path of that file on this server$HINT: " ANSWER
                if [ -z "$ANSWER" ] && [ -s "$DB_CA_FILE" ]; then break; fi
                ANSWER="${ANSWER/#\~/$HOME}"
                if [ ! -f "$ANSWER" ] || ! grep -q 'BEGIN CERTIFICATE' "$ANSWER" 2>/dev/null; then
                    echo -e "${RED}✗${NC} No certificate in '$ANSWER' (a text file that starts with -----BEGIN CERTIFICATE-----)."
                    continue
                fi
                if grep -q 'PRIVATE KEY' "$ANSWER"; then
                    echo -e "${RED}✗${NC} That file holds a private key, which never leaves the database server."
                    echo "   The certificate authority file is public and has no key in it."
                    continue
                fi
                mkdir -p "$DB_CLIENT_DIR"
                # Copied without the spaces a paste puts around the lines (text
                # taken from a screen or a chat comes indented, and is then no
                # certificate any more), then read as the check will read it.
                CA_CANDIDATE="$DB_CA_FILE"
                if ! [ "$ANSWER" -ef "$DB_CA_FILE" ]; then
                    CA_CANDIDATE="$DB_CA_FILE.new"
                    sed 's/^[[:space:]]*//; s/[[:space:]]*$//' "$ANSWER" > "$CA_CANDIDATE"
                fi
                if ! ca_file_usable "$CA_CANDIDATE"; then
                    if [ "$CA_CANDIDATE" = "$DB_CA_FILE.new" ]; then rm -f "$CA_CANDIDATE"; fi
                    echo -e "${RED}✗${NC} '$ANSWER' is damaged: it says BEGIN CERTIFICATE, but there is no readable certificate in it."
                    echo "   This happens when the text was copied by hand: a line cut, joined or changed."
                    echo "   Get the file itself from the database administrator (scp, a download), then give its path."
                    continue
                fi
                break
            done
            # The container user reads it; nothing in it is secret.
            chmod 755 "$DB_CLIENT_DIR" 2>/dev/null || true
            chmod 644 "$DB_CA_FILE" "$DB_CA_FILE.new" 2>/dev/null || true
        fi
        echo -e "${GREEN}✓${NC} Database on $DB_HOST_CHOICE:$DB_PORT_CHOICE, role $DB_ROLE_CHOICE, $(db_protection_text "$DB_SSLMODE_CHOICE")"
    fi
    # The office converter (OFFICE_CONVERTER in .env, written once .env
    # exists, below). Enter keeps what the server has now: installed, unless
    # it was turned off before.
    echo ""
    echo "Document converter (LibreOffice in its own sealed container, about 600 MB):"
    echo "  it lets ePHEM AI read older Office, OpenDocument and RTF files (.doc, .ppt, .rtf, .odt)."
    echo "  Without it those files are not read; .docx, .pptx, .xlsx and PDF files are read either way."
    if office_converter_on; then
        read -p "Install the document converter? [Y/n]: " OFFICE_ANSWER
        [[ "${OFFICE_ANSWER:-Y}" =~ ^[Nn] ]] && OFFICE_CONVERTER_CHOICE=0 || OFFICE_CONVERTER_CHOICE=1
    else
        read -p "Install the document converter? [y/N]: " OFFICE_ANSWER
        [[ "${OFFICE_ANSWER:-N}" =~ ^[Yy] ]] && OFFICE_CONVERTER_CHOICE=1 || OFFICE_CONVERTER_CHOICE=0
    fi
    if [ "$OFFICE_CONVERTER_CHOICE" = 1 ]; then
        echo -e "${GREEN}✓${NC} The document converter will run (OFFICE_CONVERTER=1)"
    else
        echo -e "${GREEN}✓${NC} No document converter (OFFICE_CONVERTER=0); run setup again to add it"
    fi
    # Updates of the server itself (HOST_AUTO_UPDATES and HOST_REBOOT_TIME in
    # .env, put in force by scripts/host-updates.sh once the stack is up,
    # further down). Asked on Debian and Ubuntu servers only; Enter keeps the
    # last answer, so a server that said no is not switched on by a later run.
    if bash "$EPHEM_ROOT/scripts/host-updates.sh" supported; then
        HOST_REBOOT_TIME_CHOICE=$(env_get HOST_REBOOT_TIME)
        [[ "$HOST_REBOOT_TIME_CHOICE" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || HOST_REBOOT_TIME_CHOICE=04:00
        echo ""
        echo "Automatic updates of this server (the operating system's security updates):"
        echo "  the system installs them by itself every night. When one needs a restart"
        echo "  (a new kernel), the server restarts at the time you give, and ePHEM comes"
        echo "  back by itself about two minutes later. Other nights: no restart."
        if [ "$(env_get HOST_AUTO_UPDATES)" = 0 ]; then
            read -p "Turn on automatic updates? [y/N]: " HOST_ANSWER
            [[ "${HOST_ANSWER:-N}" =~ ^[Yy] ]] && HOST_UPDATES_CHOICE=1 || HOST_UPDATES_CHOICE=0
        else
            read -p "Turn on automatic updates? [Y/n]: " HOST_ANSWER
            [[ "${HOST_ANSWER:-Y}" =~ ^[Nn] ]] && HOST_UPDATES_CHOICE=0 || HOST_UPDATES_CHOICE=1
        fi
        if [ "$HOST_UPDATES_CHOICE" = 1 ]; then
            while :; do
                read -p "Restart time on this server's clock, which now shows $(date '+%H:%M %Z') [Enter keeps $HOST_REBOOT_TIME_CHOICE]: " HOST_ANSWER
                HOST_ANSWER="${HOST_ANSWER:-$HOST_REBOOT_TIME_CHOICE}"
                if ! [[ "$HOST_ANSWER" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
                    echo -e "${RED}✗${NC} A time on the 24 hour clock, like 04:00."
                    continue
                fi
                HOST_REBOOT_TIME_CHOICE="$HOST_ANSWER"
                break
            done
            echo -e "${GREEN}✓${NC} Updates every night, a restart at $HOST_REBOOT_TIME_CHOICE when one needs it"
        else
            echo -e "${GREEN}✓${NC} No automatic updates from here (HOST_AUTO_UPDATES=0); run setup again to turn them on"
        fi
    fi
fi

# ── macOS, Developer: native or Docker ────────
# On a Mac the developer setup can run Odoo straight on macOS instead of in
# Docker (scripts/macos/): files are read at full speed and a restart takes
# seconds. Asked on macOS only, and before Docker is checked, because the
# native setup does not need Docker. Choosing Docker continues below exactly
# as before; choosing Native hands off and never comes back here.
if [ "$MODE" = "developer" ] && [ "$PLATFORM" = mac ]; then
    echo ""
    echo -e "${BOLD}How should the developer setup run on this Mac?${NC}"
    echo ""
    echo -e "  ${BOLD}1)${NC} Native (recommended on Mac) — Odoo runs on macOS itself: Homebrew PostgreSQL 16, one"
    echo "                                  Python virtualenv, instances on :8010, :8020, :8030"
    echo -e "  ${BOLD}2)${NC} Docker (as before)          — the containers of scripts/dev-instances.sh"
    echo ""
    # A checkout that already runs the Docker developer stack, and has no
    # native setup, keeps Docker as the answer Enter gives.
    DEFAULT_MAC_DEV=1
    if [ -f .env ] && [ ! -f "$EPHEM_ROOT/.macos-native" ] \
       && { [ "$EPHEM_MODE" = dev ] || [ "$EPHEM_MODE" = dev-multi ]; }; then
        DEFAULT_MAC_DEV=2
    fi
    read -p "Choose [1-2] (default: $DEFAULT_MAC_DEV): " MAC_DEV_CHOICE
    if [ "${MAC_DEV_CHOICE:-$DEFAULT_MAC_DEV}" != 2 ]; then
        refuse_sudo_dev
        exec bash "$EPHEM_ROOT/scripts/macos/install.sh"
    fi
fi

echo ""
echo "─────────────────────────────────────────"

# ── Prerequisite: make sure Docker is installed, running, and has Compose v2 ──
# (Offers to install it on Linux/Mac; guides + waits on WSL/Windows.) Already
# done after the mode question, except for a developer on macOS who chose
# Docker just above. Runs before the developer block because multi-instance
# dev uses Docker inside that block.
ensure_docker_ready

# ── Server: the database changes place ────────
# Asked before anything is written. Going to another server, setup offers to
# move the databases of this server's container there (done further down, once
# that server has passed its check), or to leave them, which is gone through
# only on a typed word: ePHEM would start on the other side with none. Coming
# back from another server moves nothing. Nothing is deleted either way, and
# the same question brings the old place back.
if [ "$MODE" = "server" ] && [ "$SERVER_DATABASE" = external ] && [ "$DB_WAS_EXTERNAL" != true ] \
   && docker volume inspect "$(compose_project)_postgres-data" >/dev/null 2>&1; then
    LOCAL_ROLE=$(db_role)
    docker compose -f docker-compose.yml up -d db >/dev/null 2>&1 || true
    for i in $(seq 1 30); do
        docker compose -f docker-compose.yml exec -T db pg_isready -U "$LOCAL_ROLE" -q </dev/null 2>/dev/null && break
        sleep 2
    done
    LOCAL_DBS=$(docker compose -f docker-compose.yml exec -T db psql -U "$LOCAL_ROLE" -d postgres -t -A -c \
        "SELECT datname FROM pg_database WHERE datistemplate = false AND datname NOT IN ('postgres') ORDER BY 1;" \
        </dev/null 2>/dev/null | tr -d '\r') || LOCAL_DBS="?"
    if [ -n "$LOCAL_DBS" ]; then
        echo ""
        if [ "$LOCAL_DBS" = "?" ]; then
            echo -e "${YELLOW}!${NC} This server has a database volume of its own (postgres-data), and its"
            echo "   container did not answer: setup cannot see which databases it holds."
        else
            echo -e "${YELLOW}!${NC} This server keeps $(grep -c . <<< "$LOCAL_DBS") database(s) in its own container:"
            while IFS= read -r LOCAL_DB; do
                LAST_SNAP=$(ls -1d "backups/${LOCAL_DB}_"[0-9]*_[0-9]* 2>/dev/null | tail -1) || LAST_SNAP=""
                if [ -n "$LAST_SNAP" ]; then
                    echo "     $LOCAL_DB   (newest snapshot: ${LAST_SNAP#backups/})"
                else
                    echo -e "     $LOCAL_DB   ${RED}(no snapshot)${NC}"
                fi
            done <<< "$LOCAL_DBS"
        fi
        echo ""
        MOVE_CHOICE=2
        if [ "$LOCAL_DBS" != "?" ]; then
            echo "   What should happen to them?"
            echo ""
            echo -e "   ${BOLD}1)${NC} Move them to $DB_HOST_CHOICE ${GREEN}(recommended)${NC}"
            echo "      Once that server has passed its check, setup stops Odoo, copies each"
            echo "      database over, compares the copy with the original, and starts Odoo"
            echo "      on the copies. The originals stay here, switched off and untouched,"
            echo "      and the files (attachments) stay on this server, as always."
            echo "      If a copy fails, nothing changes: ePHEM runs on as it does now."
            echo -e "   ${BOLD}2)${NC} Leave them here"
            echo "      ePHEM starts on $DB_HOST_CHOICE with no database."
            echo ""
            echo "   Going back, either way: run setup again and choose \"On this server\"."
            echo ""
            read -p "  Choose [1-2] (anything else stops here, nothing changed): " MOVE_CHOICE
        fi
        case "$MOVE_CHOICE" in
            1)  DB_MOVE=true ;;
            2)  echo "   They stay here, switched off and untouched, and ePHEM starts on"
                echo "   $DB_HOST_CHOICE with no database. To move one later by hand: a snapshot of"
                echo "   it here first (bash manage.sh, Databases (d), open it, then s), restored"
                echo "   after the change (Databases (d), then r)."
                echo "   Going back: run setup again and choose \"On this server\"."
                echo ""
                read -p "  Type the word  switch  to go on (anything else stops here, nothing changed): " SWITCH_WORD
                if [ "$SWITCH_WORD" != switch ]; then
                    echo "  Stopped. Nothing was changed: the database stays on this server."
                    exit 1
                fi ;;
            *)  echo "  Stopped. Nothing was changed: the database stays on this server."
                exit 1 ;;
        esac
    fi
elif [ "$MODE" = "server" ] && [ "$SERVER_DATABASE" = local ] && [ "$DB_WAS_EXTERNAL" = true ]; then
    echo ""
    echo -e "${YELLOW}!${NC} The databases of this server are on $(db_host) now. Choosing this server's"
    echo "   own container does not bring them over: they stay there, untouched, and"
    echo "   ePHEM starts on the container with whatever that one holds (nothing, on a"
    echo "   server that never had its own)."
    echo "   To move them: a snapshot of each first (bash manage.sh, Databases (d), open"
    echo "   the database, then s), go on past this point, then restore each (Databases, r)."
    echo "   Going back: run setup again and choose \"On another server\"."
    echo ""
    read -p "  Type the word  switch  to go on (anything else stops here, nothing changed): " SWITCH_WORD
    if [ "$SWITCH_WORD" != switch ]; then
        echo "  Stopped. Nothing was changed: the database stays on $(db_host)."
        exit 1
    fi
fi

echo "─────────────────────────────────────────"
DEV_MODE=false

# ══════════════════════════════════════════════
# DEVELOPER MODE
# ══════════════════════════════════════════════
if [ "$MODE" = "developer" ]; then
    echo -e "${CYAN}${BOLD}Developer mode${NC}"
    echo ""
    refuse_sudo_dev
    echo "This mode:"
    echo "  • Clones ePHEM into addons/$CORE_NAME using YOUR personal GitHub SSH key"
    echo "  • Mounts addons/ read-write (live editing); other repositories can be"
    echo "    added next to $CORE_NAME later from bash manage.sh (+)"
    echo "  • Uses debug settings in odoo.conf (workers=0, log_level=debug)"
    echo ""
    echo "Prerequisite: your SSH key must be added to your GitHub account"
    echo "and you must be a collaborator on borse/ePHEM."
    echo ""

    # Returning developers get sent to manage.sh before any install step runs.
    dev_returning_gate
    echo ""

    # Ask single vs multi BEFORE any single-instance work — so re-running
    # setup against an existing multi-instance stack doesn't clobber it.
    select_instance_layout

    if [ "$DEV_LAYOUT" = "multi" ]; then
        echo ""
        echo -e "${CYAN}${BOLD}Multi-instance mode${NC}"
        echo ""
        echo "  Single-instance steps (override file, odoo.conf, addons/, "
        echo "  single 'docker compose up -d') will be SKIPPED — they would fight"
        echo "  the multi-instance stack. Delegating to scripts/dev-instances.sh."
        echo ""
        # The single-instance override must not linger: a plain `docker compose`
        # would still load it and start ephem-app next to the instances.
        retire_single_override || true

        # ── Ensure .env exists (self-contained — no single-instance run needed) ──
        # Multi-instance is local dev, so we auto-generate passwords the same way
        # demo/developer single-instance mode does, instead of bailing out.
        # The Postgres password stays random; the Odoo master password is pinned
        # to a memorable dev value because you type it every time Odoo asks.
        DEV_ADMIN_PASSWORD="9090"
        if [ ! -f .env ]; then
            echo "  .env not found — creating it from .env.example (local dev passwords)…"
            ( umask 077; cp .env.example .env )
            AUTO_PG_PASS=$(gen_secret 12)
            if sed --version 2>/dev/null | grep -q GNU; then
                sed -i "s/CHANGE_ME/$AUTO_PG_PASS/g" .env
                sed -i "s/^ODOO_ADMIN_PASSWORD=.*/ODOO_ADMIN_PASSWORD=$DEV_ADMIN_PASSWORD/" .env
            else
                sed -i '' "s/CHANGE_ME/$AUTO_PG_PASS/g" .env
                sed -i '' "s/^ODOO_ADMIN_PASSWORD=.*/ODOO_ADMIN_PASSWORD=$DEV_ADMIN_PASSWORD/" .env
            fi
            echo -e "  ${GREEN}✓${NC} .env created (Odoo master password: ${BOLD}$DEV_ADMIN_PASSWORD${NC})"
        elif grep -q "CHANGE_ME" .env; then
            echo "  .env has placeholder passwords — auto-filling them for local dev…"
            AUTO_PG_PASS=$(gen_secret 12)
            if sed --version 2>/dev/null | grep -q GNU; then
                sed -i "s/CHANGE_ME/$AUTO_PG_PASS/g" .env
                sed -i "s/^ODOO_ADMIN_PASSWORD=.*/ODOO_ADMIN_PASSWORD=$DEV_ADMIN_PASSWORD/" .env
            else
                sed -i '' "s/CHANGE_ME/$AUTO_PG_PASS/g" .env
                sed -i '' "s/^ODOO_ADMIN_PASSWORD=.*/ODOO_ADMIN_PASSWORD=$DEV_ADMIN_PASSWORD/" .env
            fi
            echo -e "  ${GREEN}✓${NC} Passwords auto-set (Odoo master password: ${BOLD}$DEV_ADMIN_PASSWORD${NC})"
        else
            # .env exists with real passwords — still pin the Odoo master
            # password to the dev default, otherwise a password generated by an
            # earlier demo/single-instance run would end up in every regenerated
            # odoo-<name>.conf. Local-only stacks: memorable beats random.
            CUR_ADMIN=$(grep "^ODOO_ADMIN_PASSWORD=" .env | cut -d'=' -f2- | xargs || true)
            if [ "$CUR_ADMIN" = "$DEV_ADMIN_PASSWORD" ]; then
                echo -e "  ${GREEN}✓${NC} .env already present (Odoo master password: ${BOLD}$DEV_ADMIN_PASSWORD${NC})"
            else
                if sed --version 2>/dev/null | grep -q GNU; then
                    sed -i "s/^ODOO_ADMIN_PASSWORD=.*/ODOO_ADMIN_PASSWORD=$DEV_ADMIN_PASSWORD/" .env
                else
                    sed -i '' "s/^ODOO_ADMIN_PASSWORD=.*/ODOO_ADMIN_PASSWORD=$DEV_ADMIN_PASSWORD/" .env
                fi
                echo -e "  ${GREEN}✓${NC} .env updated — Odoo master password pinned to dev default: ${BOLD}$DEV_ADMIN_PASSWORD${NC}"
            fi
        fi

        # ── Instance names (default 1 2 3 → odca1, odca2, odca3) ────────────
        echo ""
        if [ -f .dev-instances ] && [ -s .dev-instances ]; then
            INSTANCE_NAMES=$(tr '\n' ' ' < .dev-instances | sed 's/ *$//')
            echo -e "  Configured instances: ${BOLD}${INSTANCE_NAMES}${NC}"
            read -p "  Use these names? [Y/n]: " USE_EXISTING
            if [[ "${USE_EXISTING:-Y}" =~ ^[Nn]$ ]]; then
                read -p "  Enter instance names (space-separated, default: 1 2 3): " INSTANCE_NAMES
                INSTANCE_NAMES="${INSTANCE_NAMES:-1 2 3}"
            fi
        else
            read -p "  Enter instance names (space-separated, default: 1 2 3): " INSTANCE_NAMES
            INSTANCE_NAMES="${INSTANCE_NAMES:-1 2 3}"
        fi
        # The branch is chosen once below and applied to every instance, so drop
        # any legacy 'name:branch' suffix a user might type.
        CLEAN_NAMES=""
        for _spec in $INSTANCE_NAMES; do
            CLEAN_NAMES="$CLEAN_NAMES ${_spec%%:*}"
        done
        INSTANCE_NAMES="$(echo "$CLEAN_NAMES" | xargs)"

        # ── Verify GitHub SSH access before we try to clone addons ──────────
        echo ""
        echo "  Verifying your GitHub SSH access…"
        ensure_github_ssh || true    # loads a passphrase-protected key once, so clone/fetch below do not ask
        SSH_TEST="$(ssh -T git@github.com 2>&1 || true)"
        if echo "$SSH_TEST" | grep -qi "successfully authenticated"; then
            GH_USER=$(printf '%s' "$SSH_TEST" | sed -n 's/.*Hi \([^!]*\)!.*/\1/p' | head -1)
            [ -n "$GH_USER" ] || GH_USER="you"
            echo -e "  ${GREEN}✓${NC} Authenticated as: ${BOLD}$GH_USER${NC}"
        else
            echo -e "  ${RED}✗${NC} Could not authenticate with GitHub via SSH."
            github_ssh_help
            exit 1
        fi

        # ── Addons folders ──────────────────────────────────────────────────
        # odcaN/ is the mounted folder and the ePHEM clone is odcaN/$CORE_NAME.
        # A folder from before that layout (odcaN/ was the clone itself) is
        # moved down first; the stack refresh below recreates its container.
        # First run: every odcaN/ is empty and all of them get the clone.
        # Re-run: a clone that is already there is left exactly as it is
        # (pull and branch switching are manage.sh, per instance);
        # only an instance with no clone yet gets one.
        echo ""
        for _n in $INSTANCE_NAMES; do
            _n=$(san_name "$_n")
            addons_migrate_legacy "odca$_n" || true
        done
        MISSING=""
        for _n in $INSTANCE_NAMES; do
            _n=$(san_name "$_n")
            [ -d "odca$_n/$CORE_NAME/.git" ] || MISSING="$MISSING $_n"
        done
        MISSING="${MISSING# }"
        if [ -z "$MISSING" ]; then
            echo -e "  ${GREEN}✓${NC} Every instance already has ePHEM checked out (odcaN/$CORE_NAME); the folders are left as they are."
            echo "     Pull, switch a branch or add a repository per instance:  bash manage.sh  (p, s, +)"
        else
            echo ""
            echo "  Which branch do you want to work on?"
            if [ "$(printf '%s\n' $MISSING | wc -l)" -eq "$(printf '%s\n' $INSTANCE_NAMES | wc -l)" ]; then
                echo "  It is downloaded once into odca${MISSING%% *}/$CORE_NAME and copied to the other instances."
            else
                echo "  It goes to $(odca_names "$MISSING"), copied from an existing clone (no re-download)."
            fi
            echo ""
            echo "    1) $CORE_BRANCH          Odoo 18, current (recommended)"
            echo "    2) 18_national_main    Odoo 18 stable"
            echo "    3) Other (type a branch name)"
            echo ""
            read -p "  Choose [1-3] (default: 1): " BRANCH_CHOICE
            case "${BRANCH_CHOICE:-1}" in
                2) BRANCH="18_national_main" ;;
                3) read -p "  Branch name on origin: " BRANCH; BRANCH="${BRANCH:-$CORE_BRANCH}" ;;
                *) BRANCH="$CORE_BRANCH" ;;
            esac

            # ── Clone once, copy to the rest ────────────────────────────────
            # shellcheck disable=SC2086  # word-splitting on INSTANCE_NAMES is intentional
            if ! prepare_multi_addons "$BRANCH" $INSTANCE_NAMES; then
                echo -e "${RED}✗${NC} Could not prepare $CORE_NAME — see the error above. Aborting."
                exit 1
            fi
        fi

        echo ""
        ensure_native_image_arch
        read -p "  Pull latest Odoo image first? [y/N]: " PULL_IMG
        office_converter_normalize
        if [[ "${PULL_IMG:-N}" =~ ^[Yy]$ ]]; then
            # The office image only while the converter runs (OFFICE_CONVERTER).
            if office_converter_on; then
                OFFICE_SVC=office
                echo "  Pulling the ePHEM images, borrs/ephem and borrs/ephem-office (this may take a few minutes)..."
            else
                OFFICE_SVC=""
                echo "  Pulling the ePHEM image, borrs/ephem (this may take a few minutes)..."
            fi
            # shellcheck disable=SC2046  # one service name per word
            if [ -f docker-compose.dev-multi.yml ]; then
                docker compose -f docker-compose.yml -f docker-compose.dev-multi.yml pull \
                    $(pull_services -f docker-compose.yml -f docker-compose.dev-multi.yml) \
                    || docker compose pull odoo $OFFICE_SVC || true
            else
                docker compose pull odoo $OFFICE_SVC || true
            fi
        fi

        # ── Sync Postgres 'odoo' password to current .env BEFORE refreshing ──
        # Why this matters: the Postgres data volume persists the password set
        # when 'odoo' was first created. If .env's POSTGRES_PASSWORD has changed
        # since (e.g. via the auto-fix in single-instance mode, or a manual
        # edit), the recreated odoo_<name> containers will hit:
        #   FATAL: password authentication failed for user "odoo"
        # `docker compose exec` uses the unix socket inside the db container,
        # which is `trust` auth — no password needed — so this works even when
        # the cached one is wrong.
        echo ""
        echo "Ensuring Postgres is up so we can sync the 'odoo' password to current .env…"
        docker compose up -d db >/dev/null 2>&1 || true

        echo "Waiting for database…"
        DB_READY=0
        for i in $(seq 1 30); do
            if docker compose exec -T db pg_isready -U odoo -q </dev/null 2>/dev/null; then
                DB_READY=1
                break
            fi
            sleep 2
        done

        if [ "$DB_READY" -eq 1 ]; then
            ENV_PASSWORD=$(grep "^POSTGRES_PASSWORD=" .env | cut -d'=' -f2- | xargs)
            if [ -n "$ENV_PASSWORD" ]; then
                if pg_set_password odoo odoo "$ENV_PASSWORD"; then
                    echo -e "${GREEN}✓${NC} Postgres 'odoo' password synced to current .env"
                else
                    echo -e "${YELLOW}!${NC} Could not sync password automatically. If you still get"
                    echo "    'password authentication failed for user \"odoo\"' after this,"
                    echo "    your db volume was likely initialized with a different POSTGRES_USER."
                    echo "    Last-resort reset (DESTROYS dev databases):  docker compose down -v"
                fi
            else
                echo -e "${YELLOW}!${NC} POSTGRES_PASSWORD is empty in .env — skipping password sync."
            fi
        else
            echo -e "${YELLOW}!${NC} db did not become ready — skipping password sync."
            echo "    Inspect: docker compose logs db"
        fi

        echo ""
        echo "Refreshing multi-instance stack against current .env (recreates containers"
        echo "so they pick up POSTGRES_PASSWORD changes)…"
        echo ""
        # shellcheck disable=SC2086  # word-splitting on INSTANCE_NAMES is intentional
        ensure_dev_bind_host
        bash scripts/dev-instances.sh up $INSTANCE_NAMES

        # ── Post-check: catch the auth error if any instance is still broken ──
        echo ""
        echo "Verifying multi-instance database connection…"
        sleep 5
        FIRST_NAME=$(printf '%s' "$INSTANCE_NAMES" | awk '{print $1}' | cut -d':' -f1 | tr -c 'a-zA-Z0-9_-' '_')
        if [ -n "$FIRST_NAME" ]; then
            INST_LOG=$(docker compose -f docker-compose.yml -f docker-compose.dev-multi.yml \
                       logs --tail=20 "odoo_$FIRST_NAME" 2>&1 || true)
            if echo "$INST_LOG" | grep -q "password authentication failed"; then
                echo -e "${YELLOW}! odoo_$FIRST_NAME still reports auth failure. Forcing a recreate of all instances…${NC}"
                # shellcheck disable=SC2086
                for SPEC in $INSTANCE_NAMES; do
                    SAN=$(printf '%s' "$SPEC" | cut -d':' -f1 | tr -c 'a-zA-Z0-9_-' '_')
                    docker compose -f docker-compose.yml -f docker-compose.dev-multi.yml \
                        up -d --force-recreate --no-deps "odoo_$SAN" 2>/dev/null || true
                done
                sleep 3
                INST_LOG=$(docker compose -f docker-compose.yml -f docker-compose.dev-multi.yml \
                           logs --tail=10 "odoo_$FIRST_NAME" 2>&1 || true)
                if echo "$INST_LOG" | grep -q "password authentication failed"; then
                    echo -e "${RED}✗${NC} Auth still failing. Run:"
                    echo "    bash scripts/dev-logs.sh $FIRST_NAME"
                    echo "  Or as a last resort (DESTROYS dev DBs):"
                    echo "    docker compose down -v"
                else
                    echo -e "${GREEN}✓${NC} odoo_$FIRST_NAME is connecting now."
                fi
            else
                echo -e "${GREEN}✓${NC} odoo_$FIRST_NAME is connecting to the database."
            fi
        fi

        # Recorded by dev-instances.sh as well; stated here so it cannot be missed.
        ephem_mode_save dev-multi
        echo ""
        echo -e "${GREEN}✓ Multi-instance dev is up.${NC}   (EPHEM_MODE=dev-multi in .env)"
        echo ""
        echo "  Instances created:"
        _pi=0
        for _n in $INSTANCE_NAMES; do
            _port=$(( 8010 + 10 * _pi ))
            echo "    • odca$_n  →  http://localhost:$_port   (db: ephem_$_n, ePHEM code: odca$_n/$CORE_NAME/)"
            _pi=$(( _pi + 1 ))
        done
        echo ""
        echo "  Manage the stack:"
        echo "    Everything, per instance:  bash manage.sh <name>     (status, addons, restart + logs, modules, doctor)"
        echo "    Status:               bash scripts/dev-instances.sh status"
        echo "    Restart + tail one:   bash scripts/dev-logs.sh <name>"
        echo "    Stop (keep data):     bash scripts/dev-instances.sh down"
        echo ""
        echo -e "  ${CYAN}Everything from here on is bash manage.sh:${NC} it asks which instance,"
        echo "  then pulls or switches that instance's sources alone, adds another"
        echo "  repository next to $CORE_NAME, restarts, updates modules, and changes the"
        echo "  roster. Re-running this script never touches an existing clone."

        # ── PyCharm handoff — copy/paste-ready run-config guidance ──────────
        # Paths go through host_path: PyCharm runs on the host GUI, which under
        # WSL is Windows and needs the \\wsl.localhost spelling.
        SCRIPT_DISPLAY=$(host_path "$PWD/scripts/dev-logs.sh")
        ADDONS_DISPLAY=$(host_path "$PWD/odca${INSTANCE_NAMES%% *}")
        DEPLOY_DISPLAY=$(host_path "$PWD")
        if is_wsl; then PYCHARM_HOST="Windows"; else PYCHARM_HOST="this machine"; fi
        echo ""
        echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
        echo -e "${CYAN}${BOLD}  NEXT: drive each instance from PyCharm${NC}"
        echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
        echo ""
        echo -e "  ${BOLD}1) Install PyCharm${NC} (Professional recommended) on ${PYCHARM_HOST}:"
        echo "       https://www.jetbrains.com/pycharm/download/"
        echo ""
        echo -e "  ${BOLD}2) Open the deploy folder${NC} (File → Open):"
        echo "       $DEPLOY_DISPLAY"
        echo "       Every instance is visible at once that way. To work on one alone,"
        echo "       open its addons folder instead, e.g. $ADDONS_DISPLAY"
        echo "       (the ePHEM clone is $CORE_NAME/ inside it; repositories added later sit next to it)"
        echo ""
        echo -e "  ${BOLD}3) Register each instance's clone as its own Git root${NC}"
        echo "       Every odcaN/$CORE_NAME is a separate clone with its own branch and"
        echo "       history. PyCharm registers only the folder you opened, so the rest"
        echo "       stay invisible to Git until you add them:"
        echo ""
        echo "       Settings (Ctrl+Alt+S) → Version Control → Directory Mappings → +"
        echo "       one per line below, VCS = Git:"
        echo ""
        for _n in $INSTANCE_NAMES; do
            printf '         %b%s%b\n' "$BOLD$GREEN" "$(host_path "$PWD/odca$_n/$CORE_NAME")" "$NC"
        done
        echo ""
        echo "       An 'Unregistered VCS roots detected' banner does the same in one"
        echo "       click. Note the path ends in $CORE_NAME — the clone sits one level"
        echo "       below the folder the container mounts."
        echo ""
        echo "       The Git widget in the status bar then lists every clone. Switching"
        echo "       a branch or committing in one instance leaves the others alone, and"
        echo "       leaves this deploy repo alone too: odca*/ is in its .gitignore."
        echo ""
        echo -e "  ${BOLD}4) Add one Shell Script run configuration per instance${NC}"
        echo "       Run → Edit Configurations → + → Shell Script → 'Script path'"
        echo ""
        echo "       Use this SAME script path for every configuration:"
        echo ""
        printf '         %b%s%b\n' "$BOLD$GREEN" "$SCRIPT_DISPLAY" "$NC"
        echo ""
        echo "       Set 'Script options' differently per instance. Each one restarts"
        echo "       the instance, updates a module, then tails its colored logs:"
        echo ""
        for _n in $INSTANCE_NAMES; do
            printf "         odca%-4s →  Script options:  ${BOLD}%s -u eoc_signals${NC}\n" "$_n" "$_n"
        done
        echo ""
        echo "       The first word is the instance name; the rest is forwarded to Odoo:"
        echo -e "         • Plain restart + logs:     ${BOLD}${INSTANCE_NAMES%% *}${NC}"
        echo -e "         • Update one module:        ${BOLD}${INSTANCE_NAMES%% *} -u eoc_signals${NC}"
        echo -e "         • Update several modules:   ${BOLD}${INSTANCE_NAMES%% *} -u eoc_base,eoc_incident_management${NC}"
        echo -e "         • Install a new module:     ${BOLD}${INSTANCE_NAMES%% *} -i my_new_module${NC}"
        echo ""
        echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
        echo ""
        exit 0
    fi

    echo "Verifying your GitHub SSH access..."
    ensure_github_ssh || true    # loads a passphrase-protected key once, so clone/fetch below do not ask
    SSH_TEST="$(ssh -T git@github.com 2>&1 || true)"

    if echo "$SSH_TEST" | grep -qi "successfully authenticated"; then
        GH_USER=$(printf '%s' "$SSH_TEST" | sed -n 's/.*Hi \([^!]*\)!.*/\1/p' | head -1)
        [ -n "$GH_USER" ] || GH_USER="you"
        echo -e "${GREEN}✓${NC} Authenticated as: ${BOLD}$GH_USER${NC}"
    else
        echo -e "${RED}✗${NC} Could not authenticate with GitHub via SSH."
        github_ssh_help
        exit 1
    fi

    # Installs from before the addons/$CORE_NAME layout: custom-addons/ becomes
    # addons/ and the clone moves into it. The container is recreated below.
    if addons_adopt_single_legacy; then MIGRATED_SINGLE=true; fi

    if [ -d "$CORE_TARGET/.git" ]; then
        echo -e "${GREEN}✓${NC} addons/$CORE_NAME already cloned"
        echo "  Checking for updates..."
        check_addons_updates "$ADDONS_PARENT"
    elif core_folder_by_hand; then
        core_folder_by_hand_note
    else
        echo ""
        echo "Which branch do you want to work on?"
        echo ""
        echo "  1) $CORE_BRANCH          Odoo 18, current (recommended)"
        echo "  2) 18_national_main    Odoo 18 stable"
        echo ""
        read -p "Choose [1-2] (default: 1): " BRANCH_CHOICE
        case "${BRANCH_CHOICE:-1}" in
            2) BRANCH="18_national_main" ;;
            *) BRANCH="$CORE_BRANCH" ;;
        esac

        echo ""
        echo "Cloning ePHEM addons (branch: $BRANCH) into addons/$CORE_NAME..."
        mkdir -p "$ADDONS_PARENT"
        rm -rf "$CORE_TARGET"
        if git clone "$(git_url_ssh github.com "$CORE_REPO")" \
               --branch "$BRANCH" \
               --single-branch \
               "$CORE_TARGET" \
               --progress; then
            echo -e "${GREEN}✓${NC} addons/$CORE_NAME cloned (branch: $BRANCH)"
        else
            echo -e "${RED}✗${NC} Clone failed. Cleaning up..."
            rm -rf "$CORE_TARGET"
            echo ""
            echo "  Things to check:"
            echo "    • Is your SSH key added to GitHub? ssh -T git@github.com"
            echo "    • Do you have collaborator access on borse/ePHEM?"
            echo "    • Is there a network/firewall issue?"
            exit 1
        fi
    fi

    # Write developer docker-compose override
    cat > docker-compose.override.yml << 'OVERRIDE'
# Developer override — generated by setup.sh
# Do NOT commit this file. Add it to .gitignore.
services:
  odoo:
    environment:
      # Force Odoo's colored log formatter even without a TTY, so `docker logs`
      # (and PyCharm's console / a Shell Script run config) shows INFO/WARNING/
      # ERROR in color — no extra IDE plugin needed.
      ODOO_PY_COLORS: "1"
    volumes:
      - odoo-data:/var/lib/odoo
      # addons/ holds ePHEM-core plus any repository added from manage.sh;
      # odoo.conf lists each subfolder in its addons_path.
      - ./addons:/mnt/extra-addons:rw
      - ./odoo.conf:/etc/odoo/odoo.conf
    # Every interface by default (DEV_BIND_HOST in .env), so a phone or a
    # colleague on the same LAN can open the instance. Docker-published ports
    # bypass ufw, so this is raw Odoo (dev config, open db manager) on the
    # network: set DEV_BIND_HOST=127.0.0.1 to keep it on this machine only.
    ports:
      - "${DEV_BIND_HOST:-0.0.0.0}:8069:8069"
      - "${DEV_BIND_HOST:-0.0.0.0}:8072:8072"

  # Nginx is not needed for local development — Odoo is exposed directly above.
  # Disabling it avoids conflicts with port 80 already in use on the machine.
  nginx:
    profiles:
      - disabled

  # Certbot has nothing to do without nginx
  certbot:
    profiles:
      - disabled
OVERRIDE
    echo -e "${GREEN}✓${NC} docker-compose.override.yml created (nginx disabled, Odoo on :8069)"

    DEV_MODE=true
fi

ERRORS=0
ADDONS_UPDATED=false
IMAGE_UPDATED=false
ADMIN_CONF_PLAIN=false     # server: odoo.conf still holds the master password in clear

# ── Docker ────────────────────────────────────
# Already fully verified above by ensure_docker_ready (installed + daemon
# reachable + Compose v2), which exits with platform-specific guidance if not.

# ── Check .env ────────────────────────────────
if [ -f ".env" ]; then
    echo -e "${GREEN}✓${NC} .env file exists"

    if grep -q "CHANGE_ME" .env; then
        if [ "$MODE" = "demo" ] || [ "$MODE" = "developer" ]; then
            echo -e "${YELLOW}!${NC} .env has CHANGE_ME — auto-generating passwords for local use..."
            AUTO_PG_PASS=$(gen_secret 12)
            if sed --version 2>/dev/null | grep -q GNU; then
                sed -i "s/CHANGE_ME/$AUTO_PG_PASS/g" .env
            else
                sed -i '' "s/CHANGE_ME/$AUTO_PG_PASS/g" .env
            fi
            echo -e "${GREEN}✓${NC} Passwords auto-set (fine for local use)"
        elif offer_server_secrets; then
            echo -e "${GREEN}✓${NC} Passwords have been set"
        else
            echo -e "${RED}✗${NC} .env still has CHANGE_ME passwords."
            echo ""
            echo "  Edit your .env file and set real values:"
            echo ""
            echo "    nano .env"
            echo ""
            echo "  Required:"
            echo "    POSTGRES_PASSWORD   — strong password for the database"
            echo "    ODOO_ADMIN_PASSWORD — master password for Odoo"
            echo ""
            echo "  Recommended for production:"
            echo "    DOMAIN    — your domain name  (e.g. ephem.health.gov.xx)"
            echo "    SSL_EMAIL — your email address (e.g. admin@health.gov.xx)"
            echo ""
            echo "  Then run:  bash setup.sh"
            echo ""
            ERRORS=$((ERRORS + 1))
        fi
    else
        echo -e "${GREEN}✓${NC} Passwords have been set"
    fi

    ENV_DOMAIN=$(grep "^DOMAIN=" .env | cut -d'=' -f2- | xargs)
    # The HTTPS question at the top replaces what .env said (saved below).
    if [ "$CERT_ASKED" = true ]; then ENV_DOMAIN="$CERT_DOMAIN"; fi
    if [ -n "$ENV_DOMAIN" ]; then
        echo -e "${GREEN}✓${NC} Domain: $ENV_DOMAIN"
    else
        SERVER_IP=$(get_lan_ip)   # the Windows host address under WSL
        if [ "$SERVER_ACCESS" = direct ]; then
            echo -e "${GREEN}✓${NC} No domain needed — Odoo on http://$SERVER_IP:$DIRECT_PORT"
        elif [ "$SERVER_ACCESS" = proxy ]; then
            echo -e "${GREEN}✓${NC} Domain on your proxy: $PROXY_DOMAIN (DOMAIN in .env is for ePHEM's own nginx)"
        elif [ "$MODE" = "server" ]; then
            echo -e "${YELLOW}!${NC} No domain: plain HTTP on http://$SERVER_IP  (run setup again once the server has a domain name)"
        else
            echo -e "${GREEN}✓${NC} Local mode — will run on http://localhost"
        fi
    fi
else
    echo -e "${YELLOW}!${NC} .env not found — creating from template..."
    # Owner only from the first byte: the passwords are written into it next.
    ( umask 077; cp .env.example .env )
    # A server these scripts set up starts at their setup version: it has
    # nothing from before to bring up to date (scripts/server-update.sh). A
    # server that already had its .env keeps the number it has.
    if [ "$MODE" = "server" ]; then set_env_key EPHEM_SETUP_VERSION "$(setup_version_scripts)"; fi

    if [ "$MODE" = "demo" ] || [ "$MODE" = "developer" ]; then
        AUTO_PG_PASS=$(gen_secret 12)
        if sed --version 2>/dev/null | grep -q GNU; then
            sed -i "s/CHANGE_ME/$AUTO_PG_PASS/g" .env
        else
            sed -i '' "s/CHANGE_ME/$AUTO_PG_PASS/g" .env
        fi
        echo -e "${GREEN}✓${NC} .env created with auto-generated passwords"
    elif offer_server_secrets; then
        echo -e "${GREEN}✓${NC} .env created with generated passwords"
    else
        echo ""
        echo -e "${YELLOW}  .env has been created from the template.${NC}"
        echo "  You must edit it before setup can continue."
        echo ""
        echo "    nano .env"
        echo ""
        echo "  Required:"
        echo "    POSTGRES_PASSWORD   — strong password for the database"
        echo "    ODOO_ADMIN_PASSWORD — master password for Odoo"
        echo ""
        echo "  Recommended for production:"
        echo "    DOMAIN    — your domain name  (e.g. ephem.health.gov.xx)"
        echo "    SSL_EMAIL — your email address (e.g. admin@health.gov.xx)"
        echo ""
        echo "  To generate strong passwords:"
        echo "    openssl rand -base64 24"
        echo ""
        echo "  Once done, run:  bash setup.sh"
        echo ""
        ERRORS=$((ERRORS + 1))
    fi
fi

# ── Server: separate, strong secrets; .env readable by its owner only ──
if [ "$MODE" = "server" ] && [ -f .env ] && ! grep -q "CHANGE_ME" .env; then
    server_secrets
fi
# The file holds the database passwords and the Odoo master password. Created
# 0644 by the copy above and by every earlier version of this script.
[ -f .env ] && chmod 600 .env 2>/dev/null || true

# ── Office converter: the server's answer, and a value compose can read ──
if [ -f .env ]; then
    office_converter_normalize
    if [ -n "$OFFICE_CONVERTER_CHOICE" ]; then
        office_converter_set "$OFFICE_CONVERTER_CHOICE"
    fi
    # The answers of the HTTPS question (server, nginx on this server).
    if [ "$CERT_ASKED" = true ]; then
        set_env_key DOMAIN "$CERT_DOMAIN"
        if [ -n "$CERT_EMAIL" ]; then set_env_key SSL_EMAIL "$CERT_EMAIL"; fi
    fi
    # Where the database is (server). Saved here and not at the end: the
    # override file, odoo.conf and every database command below read it.
    if [ "$MODE" = "server" ]; then
        if [ "$SERVER_DATABASE" = external ]; then
            # Not final until that server has passed its check: see
            # db_switch_undo, which the end of this script runs whenever the
            # run stops before that.
            if [ "$DB_WAS_EXTERNAL" = true ]; then
                DB_OLD_HOST=$(env_get DB_HOST); DB_OLD_HOST_IP=$(env_get DB_HOST_IP); DB_OLD_PORT=$(env_get DB_PORT)
                DB_OLD_ROLE=$(env_get DB_ROLE); DB_OLD_PASSWORD=$(env_get DB_PASSWORD); DB_OLD_SSLMODE=$(env_get DB_SSLMODE)
            fi
            DB_PENDING=true
            set_env_key EPHEM_MODE server
            set_env_key SERVER_DATABASE external
            set_env_key DB_HOST "$DB_HOST_CHOICE"
            set_env_key DB_HOST_IP "$DB_HOST_IP_CHOICE"
            set_env_key DB_PORT "$DB_PORT_CHOICE"
            set_env_key DB_ROLE "$DB_ROLE_CHOICE"
            set_env_key DB_SSLMODE "$DB_SSLMODE_CHOICE"
            if [ -n "$DB_PASSWORD_CHOICE" ]; then
                set_env_key DB_PASSWORD "$DB_PASSWORD_CHOICE"
            elif [ -z "$(env_get DB_PASSWORD)" ]; then
                # None given and none yet: a strong one, which that server's
                # administrator sets on the role. Not shown here; it is one
                # line of .env, readable by the owner of this folder only.
                set_env_key DB_PASSWORD "$(gen_secret)"
                echo -e "${GREEN}✓${NC} A password for role $DB_ROLE_CHOICE was made (DB_PASSWORD in .env). On the database server:"
                echo "     ALTER ROLE \"$DB_ROLE_CHOICE\" PASSWORD '<the DB_PASSWORD value of .env>';"
            fi
            DB_USER="$DB_ROLE_CHOICE"
        elif [ "$DB_WAS_EXTERNAL" = true ]; then
            set_env_key SERVER_DATABASE local
        fi
    fi
fi

# ── Nginx config ─────────────────────────────
if [ ! -f "nginx/active.conf" ] && [ -f "nginx/default.conf" ]; then
    cp nginx/default.conf nginx/active.conf
    echo -e "${GREEN}✓${NC} nginx/active.conf created from template"
elif [ -f "nginx/active.conf" ]; then
    echo -e "${GREEN}✓${NC} nginx/active.conf exists"
elif [ ! -f "nginx/default.conf" ] && [ "$MODE" = "server" ]; then
    echo -e "${RED}✗${NC} nginx/default.conf is missing. Re-clone the repo."
    ERRORS=$((ERRORS + 1))
fi

# ── Custom addons (server/demo — deploy key flow) ──
# addons/ is the mounted folder; the ePHEM clone is addons/$CORE_NAME. Other
# repositories are added next to it later (manage.sh, + Add a repository,
# each with its own deploy key). Installs from before that layout
# (custom-addons/ was the clone) are moved; the container is recreated below.
if [ "$MODE" != "developer" ]; then
    if addons_adopt_single_legacy; then MIGRATED_SINGLE=true; fi
    if [ -d "$CORE_TARGET/.git" ]; then
        echo -e "${GREEN}✓${NC} addons/$CORE_NAME has the ePHEM modules (Git repo)"
        echo "  Checking for updates..."
        check_addons_updates "$ADDONS_PARENT"
    elif core_folder_by_hand; then
        core_folder_by_hand_note
    else
        # Empty, or not there yet: nothing of anyone's is in it.
        echo -e "${YELLOW}!${NC} Downloading ePHEM modules into addons/$CORE_NAME..."
        mkdir -p "$ADDONS_PARENT"
        rm -rf "$CORE_TARGET"

        DEPLOY_KEY="$HOME/.ssh/ephem_addons_deploy"
        ADDONS_CLONED=false
        CLONE_FAILED=false     # GitHub accepted the key and the clone itself broke

        # GitHub's SSH host keys, accepted only when they match GitHub's published
        # fingerprints (scripts/ssh-hostkeys-lib.sh, loaded through stack-lib.sh).
        # Before the key is tested or used, and on every pass: a run that stopped
        # here once must not go on without it.
        # GitHub is reached on port 22, or on its port 443 where a firewall lets
        # nothing out on 22; the deploy key's alias is pointed at the one that
        # answers (deploy_route_apply, scripts/stack-lib.sh).
        if ! deploy_route_apply "$CORE_NAME" github.com; then
            if [ -z "$DEPLOY_ROUTE" ]; then
                echo -e "${RED}✗${NC} GitHub does not answer from this server: not on port 22 (github.com),"
                echo "     not on port 443 (ssh.github.com). The ePHEM modules are downloaded over one"
                echo "     of the two: have one opened, outgoing, then re-run: bash setup.sh"
                echo "     (Where neither can be opened, the modules can be put into addons/$CORE_NAME"
                echo "     as files, by hand: setup then leaves that folder as it is.)"
            else
                echo -e "${RED}✗${NC} GitHub's SSH host key could not be verified; not trusting it."
                echo "     Check the network (and that nothing sits between this server and GitHub), then re-run: bash setup.sh"
            fi
            exit 1
        fi

        if [ -f "$DEPLOY_KEY" ]; then
            echo "  Testing deploy key access..."
            SSH_OUTPUT="$(ssh -T git@github-ephem-addons 2>&1 || true)"

            if echo "$SSH_OUTPUT" | grep -qi "successfully authenticated"; then
                echo -e "  ${GREEN}✓${NC} Access granted"
                echo "  Cloning ePHEM modules..."
                echo ""
                if GIT_SSH_COMMAND="ssh -o ConnectTimeout=30" \
                   git clone "$(git_url_ssh github-ephem-addons "$CORE_REPO")" \
                       --depth 1 \
                       --branch "$CORE_BRANCH" \
                       --single-branch \
                       "$CORE_TARGET" \
                       --progress; then
                    echo ""
                    echo -e "${GREEN}✓${NC} ePHEM modules downloaded"
                    ADDONS_CLONED=true
                else
                    # The key was accepted a moment ago, so the cause is on this
                    # machine and git's own message above says what it is. Not the
                    # "waiting for access" path below: that sends the operator back
                    # to the ePHEM team with a key that works. Counted as an error,
                    # so ePHEM is not started without its modules.
                    echo ""
                    echo -e "${RED}✗${NC} The download of the ePHEM modules stopped, although GitHub accepted the deploy key."
                    echo "     The key is fine (no need to send it again): the problem is on this machine,"
                    echo "     and git says what it is just above. The usual causes: a full disk, the network"
                    echo "     dropping out, or a folder that refuses file permissions (a Windows drive, a"
                    echo "     synced or network folder)."
                    rm -rf "$CORE_TARGET"
                    mkdir -p "$CORE_TARGET"
                    CLONE_FAILED=true
                    ERRORS=$((ERRORS + 1))
                fi
            else
                echo -e "${YELLOW}!${NC} Deploy key exists but access not yet granted"
                mkdir -p "$CORE_TARGET"
            fi
        fi

        if [ "$ADDONS_CLONED" = false ] && [ "$CLONE_FAILED" = false ]; then
            mkdir -p "$CORE_TARGET"
            NEEDS_ADDONS_ACCESS=true

            if [ ! -f "$DEPLOY_KEY" ]; then
                echo -e "${YELLOW}!${NC} Generating deploy key for ePHEM addons..."
                mkdir -p ~/.ssh
                chmod 700 ~/.ssh
                SERVER_NAME=$(hostname 2>/dev/null || echo "unknown")
                # RSA 4096, not Ed25519: the 256-bit curves are the ones the
                # advisories of December 2026 ask to leave (HARDENING.md, 5f).
                ssh-keygen -t rsa -b 4096 -f "$DEPLOY_KEY" -C "ephem-addons-${SERVER_NAME}" -N "" -q
                chmod 600 "$DEPLOY_KEY"
                chmod 644 "${DEPLOY_KEY}.pub"

                if ! grep -q "github-ephem-addons" "$HOME/.ssh/config" 2>/dev/null; then
                    cat >> "$HOME/.ssh/config" << SSHEOF

Host github-ephem-addons
    HostName github.com
    User git
    IdentityFile $DEPLOY_KEY
    IdentitiesOnly yes
SSHEOF
                    chmod 600 "$HOME/.ssh/config"
                    # The block is new: give it the way found above, when that
                    # is not port 22.
                    if [ -n "$DEPLOY_ROUTE" ] && [ "$DEPLOY_ROUTE" != "github.com 22" ]; then
                        # shellcheck disable=SC2086  # two words: name and port
                        if ssh_alias_set_route github-ephem-addons $DEPLOY_ROUTE; then
                            # shellcheck disable=SC2086
                            ssh_route_note github-ephem-addons github.com $DEPLOY_ROUTE
                        fi
                    fi
                fi

                echo -e "${GREEN}✓${NC} Deploy key generated"
            else
                echo -e "${YELLOW}!${NC} Deploy key exists — waiting for ePHEM team to grant access"
            fi
        fi
    fi
fi

# ── Scripts ───────────────────────────────────
for script in scripts/backup.sh scripts/ssl-setup.sh scripts/add-domain.sh scripts/own-cert.sh \
              scripts/remove-domain.sh scripts/split-certs.sh scripts/nginx-lib.sh \
              scripts/duplicate-db.sh scripts/update-modules.sh \
              scripts/request-addons-access.sh scripts/clone-addons.sh \
              scripts/dev-instances.sh scripts/dev-logs.sh; do
    [ -f "$script" ] && chmod +x "$script"
done
echo -e "${GREEN}✓${NC} Scripts are executable"

# ── Generate odoo.conf ────────────────────────
# addons/ must exist before odoo.conf lists what is inside it (and before
# compose mounts it: docker would otherwise create it as root).
mkdir -p "$ADDONS_PARENT"
# basemaps/ (opt in local basemap files, bash manage.sh) is mounted too.
mkdir -p basemaps
ADDONS_PATH_LINE=$(addons_path_value "$ADDONS_PARENT")
if [ -f ".env" ]; then
    if sed --version 2>/dev/null | grep -q GNU; then
        sed -i 's/\r$//' .env
    else
        sed -i '' 's/\r$//' .env
    fi

    ADMIN_PASS=$(grep "^ODOO_ADMIN_PASSWORD=" .env | cut -d'=' -f2- | xargs)
    DB_FILTER=$(grep "^ODOO_DBFILTER=" .env | cut -d'=' -f2- | xargs)
    LIST_DB=$(grep "^ODOO_LIST_DB=" .env | cut -d'=' -f2- | xargs)
    WORKERS_ENV=$(env_get ODOO_WORKERS)
    CRON_THREADS=$(env_get ODOO_MAX_CRON_THREADS)

    ADMIN_PASS="${ADMIN_PASS:-}"
    # Odoo knows the words True, true, False and false and nothing else: any
    # other text ("FALSE", "0", "no", "off") is to it a filled in value, which
    # counts as true, so the database manager would stay open while .env seems
    # to say closed. Written here, and back into .env, as the word Odoo reads.
    LIST_DB_RAW="$LIST_DB"
    case "$(printf '%s' "$LIST_DB" | tr '[:upper:]' '[:lower:]')" in
        false|0|no|n|off) LIST_DB=False ;;
        *)                LIST_DB=True ;;
    esac
    if [ -n "$LIST_DB_RAW" ] && [ "$LIST_DB_RAW" != "$LIST_DB" ]; then
        set_env_key ODOO_LIST_DB "$LIST_DB"
        echo -e "${GREEN}✓${NC} ODOO_LIST_DB=$LIST_DB_RAW in .env rewritten as $LIST_DB (the spelling Odoo reads)"
    fi
    # Whole numbers only: anything else in .env falls back to the default.
    [[ "$WORKERS_ENV" =~ ^[0-9]+$ ]] || WORKERS_ENV=4
    [[ "$CRON_THREADS" =~ ^[0-9]+$ ]] || CRON_THREADS=2

    if [ "$DEV_MODE" = "true" ]; then
        # Local dev: pin the master password to the memorable dev default —
        # the same value dev-instances.sh uses — and keep .env in sync so
        # every tool that reads ODOO_ADMIN_PASSWORD agrees.
        ADMIN_PASS="9090"
        if [ "$(grep "^ODOO_ADMIN_PASSWORD=" .env | cut -d'=' -f2- | xargs)" != "$ADMIN_PASS" ]; then
            if sed --version 2>/dev/null | grep -q GNU; then
                sed -i "s/^ODOO_ADMIN_PASSWORD=.*/ODOO_ADMIN_PASSWORD=$ADMIN_PASS/" .env
            else
                sed -i '' "s/^ODOO_ADMIN_PASSWORD=.*/ODOO_ADMIN_PASSWORD=$ADMIN_PASS/" .env
            fi
        fi
        echo -e "${GREEN}✓${NC} Odoo master password pinned to local dev default: ${BOLD}$ADMIN_PASS${NC}"
        ensure_dev_bind_host
    elif [ -z "$ADMIN_PASS" ] || [ "$ADMIN_PASS" = "CHANGE_ME" ]; then
        ADMIN_PASS=$(gen_secret 16)
        echo -e "${YELLOW}!${NC} Generated admin password: $ADMIN_PASS  (save this!)"
    fi

    if [ "$DEV_MODE" = "true" ]; then
        cat > odoo.conf << ODOOEOF
[options]
; Generated by setup.sh (DEVELOPER MODE)
; Re-run: bash setup.sh to regenerate

admin_passwd = $ADMIN_PASS

; One entry per source folder inside addons/ ($CORE_NAME first). Regenerated by
; setup.sh and by manage.sh whenever a source is added, removed or renamed.
addons_path = $ADDONS_PATH_LINE

proxy_mode = False

; workers=0 uses threading mode — required for dev_mode, simpler for local use
workers = 0
max_cron_threads = 1

xmlrpc_port = 8069
gevent_port = 8072

log_level = debug
; GeoIP: the Odoo image ships no GeoLite2 databases, so every request that asks
; for the visitor's country logs a full traceback at DEBUG before falling back.
; Harmless; keep odoo.http at INFO so it does not flood the debug log.
log_handler = odoo.http:INFO

; dev_mode enables asset reload, tour snippets, etc.
dev_mode = reload,qweb,werkzeug,xml

list_db = True
ODOOEOF
        echo -e "${GREEN}✓${NC} odoo.conf generated (developer: workers=0, log=debug, dev_mode=reload)"
    else
        if [ "$SERVER_ACCESS" = direct ]; then
            # No nginx in front: nobody sets X-Forwarded-*, so proxy_mode must
            # be off. Threaded mode (workers = 0) serves the live-update
            # websocket on the web port too; with workers the websocket only
            # answers on gevent_port 8072, which only nginx can route the
            # browser to.
            PROXY_MODE=False
            WORKERS_LINES="; Reached directly (SERVER_ACCESS=direct, published on port $DIRECT_PORT of the
; server): threaded mode, which also serves the live-update websocket on the
; web port. Behind nginx this is ODOO_WORKERS from .env (4 when empty).
workers = 0"
        elif [ "$MODE" = "demo" ]; then
            # Demo has no nginx either (its override publishes 8069 itself),
            # so the same reasoning: with workers the browser's websocket on
            # 8069 is refused and live updates never arrive, and proxy_mode
            # would trust X-Forwarded-* headers any client can write.
            PROXY_MODE=False
            WORKERS_LINES="; Demo: Odoo is reached directly on port 8069, no nginx: threaded mode, which
; also serves the live-update websocket on the web port.
workers = 0"
        else
            # Behind nginx: this server's own, or with SERVER_ACCESS=proxy the
            # one on the proxy machine, which reaches the websocket on 8072.
            PROXY_MODE=True
            WORKERS_LINES="; Web workers: ODOO_WORKERS in .env (4 when empty). Each serves one request
; at a time. bash manage.sh, Maintenance (m), then w (Workers and scheduled
; jobs) suggests a value for this machine and applies it without a setup run.
workers = $WORKERS_ENV"
        fi
        # The master password is written as a hash on a server: odoo.conf has to
        # be readable by the container user, so it must not hold the password.
        # The plain value stays in .env (mode 600), which the tools read.
        ADMIN_CONF="$ADMIN_PASS"
        if [ "$MODE" = "server" ]; then
            if ADMIN_HASH=$(hash_admin_password "$ADMIN_PASS"); then
                ADMIN_CONF="$ADMIN_HASH"
            else
                # No python3 on this server and the app image not downloaded
                # yet: hashed further down, once the image is here.
                ADMIN_CONF_PLAIN=true
            fi
        fi
        # The database password stays off Odoo's command line, where every
        # account on the server could read it (ps): an empty db_password line
        # makes the image's entrypoint leave --db_password out, and Odoo takes
        # the password from its environment (PGPASSWORD, docker-compose.yml).
        DB_PASSWORD_LINES="; No db_password line: this app image cannot read the database password from
; its environment, so its entrypoint passes it as an argument (visible with ps)."
        if image_reads_pgpassword; then
            DB_PASSWORD_LINES="; Empty on purpose, keep the line: the database password comes from the
; container's environment (PGPASSWORD). Without this line the image passes it
; as an argument, which every account on the server can read with ps.
db_password ="
        else
            echo -e "${YELLOW}!${NC} The app image here ($(stack_image)) cannot take the database password from its"
            echo "   environment: it stays on Odoo's command line, readable by every account on this server."
            echo "   Update the app image (bash manage.sh), then run setup again."
        fi
        # The database on another server: Odoo's own connections are encrypted
        # and check the server's certificate (the authority file is
        # PGSSLROOTCERT in the override). The override sets the same for psql
        # and pg_dump; Odoo reads only this line.
        # On the run that moves a server to another database, the line is
        # added only once that database has passed the check, just before Odoo
        # is recreated: Odoo keeps running on its own container until then, and
        # with the line it could not log in to it after a restart.
        DB_TLS_LINES="$DB_NOTE_LOCAL"
        if [ "$MODE" = "server" ] && [ "$SERVER_DATABASE" = external ] && [ "$DB_WAS_EXTERNAL" != true ]; then
            DB_TLS_LINES="; The database is on another server (SERVER_DATABASE=external in .env). The
; db_sslmode line is the last one of this file: setup adds it once that
; server has passed its check. Keep it: it is how Odoo's own connections
; there are protected (DB_SSLMODE in .env). Change it with bash setup.sh,
; which checks that server first, never here."
        elif [ "$MODE" = "server" ] && [ "$SERVER_DATABASE" = external ]; then
            # What the server ran on until now. A change of this run replaces
            # the line only once the other server has passed the check.
            DB_TLS_LINES="; The database is on another server (SERVER_DATABASE=external in .env). Keep
; this line: it is how Odoo's own connections there are protected (DB_SSLMODE
; in .env). verify-full = encrypted, and the server's certificate checked
; against db-client/ca.crt; require = encrypted, certificate not checked;
; disable = not encrypted. Change it with bash setup.sh, which checks that
; server first, never here.
db_sslmode = $DB_SSLMODE_WAS"
        fi
        cat > odoo.conf << ODOOEOF
[options]
; Generated by setup.sh — do not edit manually.
; Change values in .env and re-run: bash setup.sh

; The Odoo master password, as a pbkdf2-sha512 hash on a server.
admin_passwd = $ADMIN_CONF

$DB_PASSWORD_LINES

$DB_TLS_LINES

; One entry per source folder inside addons/ ($CORE_NAME first). Regenerated by
; setup.sh and by manage.sh whenever a source is added, removed or renamed.
addons_path = $ADDONS_PATH_LINE

proxy_mode = $PROXY_MODE

$WORKERS_LINES
; Scheduled jobs running at the same time (mail queue, EIOS, ePHEM AI answers,
; reports): ODOO_MAX_CRON_THREADS in .env (2 when empty). With one, a long job
; holds back every other one until it ends.
max_cron_threads = $CRON_THREADS
limit_memory_hard = 2684354560
limit_memory_soft = 2147483648
limit_request = 8192
limit_time_cpu = 600
limit_time_real = 1200

; The ports INSIDE the container. Keep them: the image's health check and the
; restart commands probe 8069 in the container. The port people use is
; DIRECT_PORT in .env (direct access), 80/443 on nginx, or 443 on the proxy
; machine (SERVER_ACCESS=proxy).
xmlrpc_port = 8069
gevent_port = 8072

log_level = info

list_db = $LIST_DB
ODOOEOF
        echo -e "${GREEN}✓${NC} odoo.conf generated"
    fi

    if [ -n "${DB_FILTER:-}" ]; then
        echo "dbfilter = $DB_FILTER" >> odoo.conf
    fi
fi

mkdir -p backups
# Dumps hold health data: nobody but the owner lists or reads them.
chmod 700 backups 2>/dev/null || true
echo -e "${GREEN}✓${NC} backups/ directory exists (owner only)"

# ── Summary ───────────────────────────────────
echo ""
if [ $ERRORS -gt 0 ]; then
    echo -e "${RED}✗ $ERRORS issue(s) found. Fix them and run this script again.${NC}"
    echo ""
    exit 1
fi

echo -e "${GREEN}✓ Everything looks good!${NC}"
echo ""
echo "Starting ePHEM..."
echo ""

# ── Ensure the native-architecture image is used ──
ensure_native_image_arch

# ── Check for Docker image updates ──────────
# Note: on some Docker CLI versions, `docker inspect --format=...` on a
# missing image writes a blank line to stdout before erroring — so
# `$(cmd 2>/dev/null || echo none)` can capture "\nnone" instead of a clean
# "none", failing the equality check below and routing a genuinely fresh
# install into the interactive "check for updates?" prompt. Use `|| true`
# (not `|| echo none`) so the substitution still exits 0 under `set -e`
# without polluting stdout, then fall back with a parameter default — a
# missing image reliably resolves to a clean "none".
echo ""
echo "Checking for Docker image updates..."
CURRENT_IMAGE=$(docker inspect --format='{{.Id}}' "$(stack_image)" 2>/dev/null || true)
CURRENT_IMAGE="${CURRENT_IMAGE:-none}"

if [ "$CURRENT_IMAGE" = "none" ]; then
    # Image not present at all — will be pulled automatically by docker compose
    echo -e "${GREEN}✓${NC} Image will be downloaded on first run"
    IMAGE_UPDATED=false
else
    read -p "  Check for Odoo image updates? [y/N]: " CHECK_IMAGE
    if [[ "${CHECK_IMAGE:-N}" =~ ^[Yy]$ ]]; then
        echo "  Pulling latest image (this may take a few minutes)..."
        # Compared by image id: the pull output is not a stable API, and a
        # failed pull is explained by the helper instead of read as "no update".
        IMAGE_UPDATED=false
        if docker_pull_with_diagnosis odoo; then
            NEW_IMAGE=$(docker inspect --format='{{.Id}}' "$(stack_image)" 2>/dev/null || true)
            if [ "${NEW_IMAGE:-none}" != "$CURRENT_IMAGE" ]; then
                echo -e "${GREEN}✓${NC} Image updated"
                IMAGE_UPDATED=true
            else
                echo -e "${GREEN}✓${NC} Image is already up to date"
            fi
        else
            echo -e "${YELLOW}!${NC} Pull failed (see above); continuing with the image already here."
        fi
    else
        echo "  Skipped — image not updated"
        IMAGE_UPDATED=false
    fi
fi

# ── Write demo override (no nginx) ───────────
# Demo and developer both run locally — nginx is not needed and conflicts
# with port 80 if another web server is already running on this machine.
if [ "$MODE" = "demo" ]; then
    cat > docker-compose.override.yml << 'OVERRIDE'
# Demo override — generated by setup.sh
# Disables nginx so Odoo is accessible directly on :8069.
services:
  odoo:
    ports:
      - "8069:8069"
      - "8072:8072"

  nginx:
    profiles:
      - disabled

  certbot:
    profiles:
      - disabled
OVERRIDE
    echo -e "${GREEN}✓${NC} docker-compose.override.yml created (nginx disabled, Odoo on :8069)"
fi

# ── Server: the override file, from the two answers ──
# The way in (nginx, direct, proxy) and where the database is (local,
# external): one writer in stack-lib.sh for the six combinations. nginx with
# the database in its own container needs no file; one left by another
# choice, or by an earlier demo install, is removed.
if [ "$MODE" = "server" ]; then
    server_override_write "$SERVER_ACCESS" "$SERVER_DATABASE" || true
    DB_OVERRIDE_WRITTEN=true
    if [ -f docker-compose.override.yml ]; then
        echo -e "${GREEN}✓${NC} docker-compose.override.yml written (people reach Odoo: $SERVER_ACCESS, database: $SERVER_DATABASE)"
    fi
fi
if [ "$MODE" = "server" ] && [ "$SERVER_ACCESS" = direct ]; then
    # The override reads the port from .env, so it must be there before the
    # first `docker compose up` below.
    set_env_key DIRECT_PORT "$DIRECT_PORT"
    set_env_key DIRECT_BIND_HOST "$DIRECT_BIND_HOST"
    # A disabled service keeps running if it was up: stop it, or it holds
    # ports 80/443 and keeps serving a site that no longer reaches Odoo.
    # Its config and certificates are volumes and files, kept for a switch back.
    if [ -n "$(docker ps -aq --filter name='^ephem-(nginx|certbot)$')" ]; then
        docker compose -f docker-compose.yml rm -sf nginx certbot >/dev/null 2>&1 || true
        echo -e "${GREEN}✓${NC} nginx stopped (its config and certificates are kept)"
    fi
elif [ "$MODE" = "server" ] && [ "$SERVER_ACCESS" = proxy ]; then
    # The override reads the address from .env, so it must be there before
    # the first `docker compose up` below; the firewall reads all three.
    set_env_key PROXY_BIND_HOST "$PROXY_BIND_HOST"
    set_env_key PROXY_FROM "$PROXY_FROM"
    set_env_key PROXY_DOMAIN "$PROXY_DOMAIN"
    if [ -n "$(docker ps -aq --filter name='^ephem-(nginx|certbot)$')" ]; then
        docker compose -f docker-compose.yml rm -sf nginx certbot >/dev/null 2>&1 || true
        echo -e "${GREEN}✓${NC} nginx stopped (its config and certificates are kept)"
    fi
    # Before Odoo is published with proxy_mode on: from the first second only
    # the proxy machine may reach it. The rules match the address, so they
    # can go in before the container exists. Only once the address is known.
    if [ -n "$PROXY_FROM" ]; then
        echo "Letting only the proxy machine reach Odoo's ports (asks for sudo)…"
        if ! bash scripts/proxy-firewall.sh apply; then
            echo ""
            echo -e "${YELLOW}!${NC} Without it, any machine that reaches $PROXY_BIND_HOST:8069 can pass"
            echo "   itself off as any address to Odoo and skip the proxy's protections."
            read -p "  Continue without it (apply later: bash scripts/proxy-firewall.sh apply)? [y/N]: " GO_ON
            [[ "${GO_ON:-N}" =~ ^[Yy]$ ]] || { echo "  Stopped. Fix the cause above and run setup again."; exit 1; }
        fi
    elif [ -f /etc/systemd/system/ephem-proxy-ports.service ]; then
        # Emptied, or the proxy moved onto this server: rules for the old
        # address would keep a new proxy out, and loopback needs none.
        if [ "$PROXY_LOCAL" = a ]; then
            echo "Odoo is on 127.0.0.1 now: removing the proxy firewall, no longer needed (asks for sudo)…"
        else
            echo "PROXY_FROM is empty: removing the proxy firewall (asks for sudo)…"
        fi
        bash scripts/proxy-firewall.sh remove || echo -e "${YELLOW}!${NC} Remove it later: bash scripts/proxy-firewall.sh remove"
    fi
fi
# Leaving proxy mode: the firewall rules name the old address and would keep
# shutting it to everyone but the old proxy. Only where they were installed.
if [ "$MODE" = "server" ] && [ "$SERVER_ACCESS" != proxy ] && [ -f /etc/systemd/system/ephem-proxy-ports.service ]; then
    echo "Removing the proxy mode firewall (asks for sudo)…"
    bash scripts/proxy-firewall.sh remove || echo -e "${YELLOW}!${NC} Remove it later: bash scripts/proxy-firewall.sh remove"
fi

# The compose call of stack-lib.sh (db_exec, below) reads the override
# written above.
compose_files_init
# The application's role is POSTGRES_USER in .env (odoo unless changed), or
# DB_ROLE with the database on another server: the steps below act on that
# role, not on a fixed name.
APP_ROLE=$(db_role)
if [ "$MODE" = "server" ] && [ "$SERVER_DATABASE" = external ]; then APP_ROLE="$DB_ROLE_CHOICE"; fi
if [ "$MODE" = "server" ] && [ "$SERVER_DATABASE" = external ]; then
    # ── Database on another server: checked before Odoo may start ──
    # Nothing below is run on that server: no password is set there, no role
    # changed, no superuser asked for. scripts/external-db.sh looks at it from
    # inside a throwaway Odoo container and refuses what is not safe (less
    # protection than was chosen, an administrator role, a pooler that breaks
    # the live updates). Refused means Odoo stays as it was: db_switch_undo, at
    # the top of this script, puts back what this server ran on.
    if ! OV_SERVICES=$(docker compose config --services 2>&1) || grep -qx db <<< "$OV_SERVICES"; then
        db_switch_undo
        echo -e "${RED}✗${NC} Docker Compose $(docker compose version --short 2>/dev/null) cannot read the override file this needs."
        echo "   Update Docker Compose (version 2.24 or later), then run setup again."
        tail -3 <<< "$OV_SERVICES" | sed 's/^/     /'
        exit 1
    fi
    # The check runs inside the app image: on a new server it is not here yet.
    if ! docker image inspect "$(stack_image)" >/dev/null 2>&1; then
        echo "Downloading the app image (the check of the database server runs in it)…"
        if ! docker_pull_with_diagnosis odoo; then
            db_switch_undo
            echo -e "${RED}✗${NC} Without the app image the database server cannot be checked. Run setup again."
            exit 1
        fi
    fi
    echo "Checking the database server…"
    echo ""
    # --switching on the run that moves the server there, or changes how the
    # connection is protected: odoo.conf gets its new db_sslmode line below,
    # once the check has passed. An authority file typed in this run is read
    # from where it waits (ca.crt.new).
    DB_CHECK_ARGS=(--full)
    if [ "$DB_WAS_EXTERNAL" != true ] || [ "$DB_SSLMODE_CHOICE" != "$DB_SSLMODE_WAS" ]; then DB_CHECK_ARGS+=(--switching); fi
    if ! EPHEM_DB_CA_CANDIDATE=1 bash scripts/external-db.sh check "${DB_CHECK_ARGS[@]}"; then
        echo ""
        db_switch_undo
        if [ "$DB_WAS_EXTERNAL" = true ]; then
            echo -e "${RED}✗${NC} The check refuses the database server with the answers of this run."
            echo "   What it needs, as a page for its administrator:  bash scripts/external-db.sh request"
            echo "   Then run setup again. The check alone, on the settings in use:"
            echo "   bash scripts/external-db.sh check"
        else
            echo -e "${RED}✗${NC} Odoo was not started: the database server is not ready for it (see the ✗ lines above)."
            echo "   What that server needs, as a page for its administrator:  bash scripts/external-db.sh request"
            echo "   Then run setup again and choose \"On another server\" again (Enter keeps the rest)."
            if [ -n "$(docker ps -aq --filter name='^ephem-db$')" ]; then
                echo "   Until then nothing has changed here: ePHEM keeps running on its own database."
            fi
        fi
        exit 1
    fi
    echo ""
    # The databases of this server's own container, when the answer further
    # up was to move them: copied now, with the other server known to be fit
    # and before anything is final. Odoo is stopped meanwhile, so that nothing
    # is written to an original after it was copied. A copy that fails leaves
    # both servers as they were, and Odoo back on its own database.
    if [ "$DB_MOVE" = true ]; then
        echo "Moving the databases to $DB_HOST_CHOICE (Odoo is stopped meanwhile)…"
        ODOO_WAS_UP=false
        if [ -n "$(docker ps -q --filter name='^ephem-app$')" ]; then
            ODOO_WAS_UP=true
            docker stop ephem-app >/dev/null 2>&1 || true
        fi
        docker compose -f docker-compose.yml up -d db >/dev/null 2>&1 || true
        for i in $(seq 1 30); do
            docker compose -f docker-compose.yml exec -T db pg_isready -U "$LOCAL_ROLE" -q </dev/null 2>/dev/null && break
            sleep 2
        done
        mapfile -t DB_MOVE_NAMES <<< "$LOCAL_DBS"
        if ! db_move_to_other "$LOCAL_ROLE" "$DB_ROLE_CHOICE" "${DB_MOVE_NAMES[@]}"; then
            echo ""
            db_switch_undo
            if [ "$ODOO_WAS_UP" = true ]; then docker start ephem-app >/dev/null 2>&1 || true; fi
            echo -e "${RED}✗${NC} The databases were not moved, and nothing was changed: ePHEM runs on its"
            echo "   own database, as before. Fix what the lines above say, then run setup again."
            exit 1
        fi
        echo -e "${GREEN}✓${NC} ${#DB_MOVED[@]} database(s) moved to $DB_HOST_CHOICE. The originals stay in this server's"
        echo "   volume (postgres-data), switched off, as they are at this moment."
        echo ""
    fi
    # Passed. From here the change is real: an authority file typed in this
    # run takes its place, Odoo's own connections are protected as chosen,
    # and this server's database container goes (its volume, with whatever
    # databases it holds, stays).
    DB_PENDING=false
    if [ -s "$DB_CA_FILE.new" ]; then mv -f "$DB_CA_FILE.new" "$DB_CA_FILE"; fi
    odoo_conf_set_key odoo.conf db_sslmode "$DB_SSLMODE_CHOICE"
    case "$DB_SSLMODE_CHOICE" in
        require)
            echo -e "${YELLOW}!${NC} The connection is encrypted, the database server's certificate is not checked."
            echo "   To close that later: its certificate file, then bash setup.sh and the first protection." ;;
        disable)
            echo -e "${YELLOW}!${NC} The connection to the database server is NOT encrypted. Keep both servers on a"
            echo "   network nobody else is on. To encrypt later: bash setup.sh." ;;
    esac
    if [ -n "$(docker ps -aq --filter name='^ephem-db$')" ]; then
        docker compose -f docker-compose.yml rm -sf db >/dev/null 2>&1 || true
        echo -e "${GREEN}✓${NC} This server's own database container is off (its volume postgres-data is kept)"
    fi
else
echo "Starting database…"
docker compose up -d db
echo ""

echo "Waiting for database..."
for i in $(seq 1 30); do
    if docker compose exec -T db pg_isready -U "$APP_ROLE" -q </dev/null 2>/dev/null; then
        echo -e "${GREEN}✓${NC} Database is ready"
        break
    fi
    if [ $i -eq 30 ]; then
        echo -e "${RED}✗${NC} Database did not start in time. Run: docker compose logs db"
        exit 1
    fi
    sleep 2
done

# ── Sync Postgres 'odoo' password to current .env BEFORE starting odoo ──
# Why this matters: the Postgres data volume persists the password set when
# 'odoo' was first created. If .env's POSTGRES_PASSWORD has changed since
# (regenerated .env, re-cloned repo, switched from/to multi-instance mode),
# odoo will hit "password authentication failed" even though .env looks
# correct. Sync unconditionally, before odoo ever attempts to connect,
# instead of waiting for the failure and grepping logs for it — that races
# against odoo's own retry/backoff and can miss a fast crash loop.
# `docker compose exec` uses the unix socket inside the db container, which
# is `trust` auth — no password needed — so this works even when the
# currently-set password is wrong.
ENV_PASSWORD=$(grep "^POSTGRES_PASSWORD=" .env | cut -d'=' -f2- | xargs)
if [ -n "$ENV_PASSWORD" ]; then
    if pg_set_password "$APP_ROLE" "$APP_ROLE" "$ENV_PASSWORD"; then
        echo -e "${GREEN}✓${NC} Postgres '$APP_ROLE' password synced to current .env"
    else
        echo -e "${YELLOW}!${NC} Could not sync password automatically."
    fi
else
    echo -e "${YELLOW}!${NC} POSTGRES_PASSWORD is empty in .env — skipping password sync."
fi

# The cluster superuser keeps a password of its own (server mode). The database
# refuses its network logins anyway (db-config/pg_hba.conf); this keeps the
# password in the volume equal to .env after the secrets above changed. Only
# where the role exists: a server from before August 2026 has none.
if [ "$MODE" = "server" ]; then
    ADMIN_PW=$(grep "^POSTGRES_ADMIN_PASSWORD=" .env | cut -d'=' -f2- | xargs || true)
    if [ -n "$ADMIN_PW" ] && pg_role_exists postgres postgres; then
        if pg_set_password postgres postgres "$ADMIN_PW"; then
            echo -e "${GREEN}✓${NC} Postgres superuser password synced to POSTGRES_ADMIN_PASSWORD"
        else
            echo -e "${YELLOW}!${NC} Could not set the Postgres superuser password."
        fi
    fi
fi

# ── Least-privilege database role ────────────
# Installs made before August 2026 bootstrapped Postgres with the app's
# 'odoo' role as the cluster SUPERUSER, so a compromised addon could read
# or drop every database. Fresh volumes get an unprivileged role from
# db-init/; existing volumes are migrated here (idempotent, data untouched).
if ! bash scripts/harden-db-role.sh; then
    echo -e "${YELLOW}!${NC} Could not harden the database role automatically."
    echo "   Run it manually later:  bash scripts/harden-db-role.sh"
fi
fi

# nginx resolves Odoo's address once at start: if `up` recreates the Odoo
# container (changed mount, new image, hardening), nginx must restart too or
# every page is a 502. Compared by container id below.
ODOO_CID_BEFORE=$(odoo_cid odoo)
# Server: stay on one release of the app image (asked once, see pin_app_image).
if [ "$MODE" = "server" ] && [ -z "$(env_val EPHEM_IMAGE_TAG)" ]; then
    pin_app_image || true
fi
docker compose up -d
# A server without python3: the app image is here now and can do the hashing.
# Written in place (odoo.conf is a single file mount), before the restart
# below reads it.
if [ "$ADMIN_CONF_PLAIN" = true ]; then
    if ADMIN_HASH=$(hash_admin_password "$ADMIN_PASS") && [ -n "$ADMIN_HASH" ] \
       && odoo_conf_set_key odoo.conf admin_passwd "$ADMIN_HASH"; then
        echo -e "${GREEN}✓${NC} Odoo master password hashed in odoo.conf (with the app image, this server has no python3)"
    else
        echo -e "${YELLOW}!${NC} The Odoo master password could not be hashed: odoo.conf keeps it in clear text,"
        echo "   readable by every account on this server. Install python3, then run setup again."
    fi
fi
# After the move from custom-addons/ the old container's bind mount still
# shows the folder that was moved (a mount follows the inode, not the path);
# recreate it so /mnt/extra-addons is addons/ and the new addons_path resolves.
if [ "$MIGRATED_SINGLE" = true ] && odoo_mount_stale odoo "$ADDONS_PARENT"; then
    echo "Recreating the Odoo container so it sees addons/$CORE_NAME…"
    docker compose up -d --force-recreate --no-deps odoo
fi
docker compose restart odoo
nginx_follow_odoo "$ODOO_CID_BEFORE" odoo

# nginx mode: bring the live config up to the current template and .env
# (security headers, TLS settings, the catch-all server). An older
# nginx/active.conf keeps serving until this runs. nginx_apply tests the new
# file first and puts the old one back if nginx refuses it.
if [ "$MODE" = "server" ] && [ "$SERVER_ACCESS" = nginx ] && [ -f nginx/active.conf ]; then
    echo "Applying the current nginx settings…"
    if ! ( source "$EPHEM_ROOT/scripts/nginx-lib.sh"; rerender_active_conf ); then
        echo -e "${YELLOW}!${NC} nginx kept its previous config. Retry from: bash manage.sh, Web access (w), then p (any change re-renders it)."
    fi
fi
# proxy mode: the same settings, written for the proxy machine, once for
# nginx and once for Apache.
PROXY_CONF_FILE=""
PROXY_CONF_FILE_APACHE=""
if [ "$MODE" = "server" ] && [ "$SERVER_ACCESS" = proxy ]; then
    if nginx_lib render_proxy_conf; then
        PROXY_CONF_FILE="$(nginx_lib proxy_conf_path "$PROXY_DOMAIN")"
        PROXY_CONF_FILE_APACHE="$(nginx_lib proxy_conf_path_apache "$PROXY_DOMAIN")"
        echo -e "${GREEN}✓${NC} Config file for your proxy, if it is nginx:  $PROXY_CONF_FILE"
        echo -e "${GREEN}✓${NC} Config file for your proxy, if it is Apache: $PROXY_CONF_FILE_APACHE"
    else
        echo -e "${YELLOW}!${NC} The config for your proxy was not written (see above)."
    fi
fi

echo "Checking database connection..."
sleep 5

ODOO_LOG=$(docker compose logs --tail=20 odoo 2>&1)
if [ "$SERVER_DATABASE" = external ] && grep -qiE "password authentication failed|certificate|no pg_hba.conf entry" <<< "$ODOO_LOG"; then
    echo ""
    echo -e "${RED}✗${NC} Odoo cannot log in to the database server. The check names the cause:"
    echo "   bash scripts/external-db.sh check"
    exit 1
elif echo "$ODOO_LOG" | grep -q "password authentication failed"; then
    echo ""
    echo -e "${RED}✗${NC} Database password mismatch persists after sync."
    echo "  Your db volume was likely initialized with a different POSTGRES_USER."
    echo "  Last-resort reset (DESTROYS dev databases):  docker compose down -v && bash setup.sh"
    exit 1
fi

# ── Server mode: lock down the database manager once databases exist ──
# /web/database/manager can create, drop and download databases and is
# protected only by the master password. Once the site's databases have been
# created there is no reason to leave it enabled.
if [ "$MODE" = "server" ]; then
    LIST_DB_NOW=$(grep "^ODOO_LIST_DB=" .env | cut -d'=' -f2- | xargs)
    DB_COUNT=$(db_exec psql -U "$APP_ROLE" -d postgres -t -A -c \
        "SELECT count(*) FROM pg_database WHERE $(db_list_where);" \
        </dev/null 2>/dev/null | tr -d '\r') || DB_COUNT=0
    if [ "${LIST_DB_NOW:-True}" != "False" ] && [ "${DB_COUNT:-0}" -gt 0 ] 2>/dev/null; then
        echo ""
        echo -e "${YELLOW}!${NC} The Odoo database manager (/web/database/manager) is publicly reachable"
        echo "   and can create, drop and download databases — the master password is its"
        echo "   only protection. Your database(s) already exist, so it can be disabled."
        read -p "  Disable the database manager now (sets ODOO_LIST_DB=False)? [Y/n]: " LOCK_DB
        if [[ ! "${LOCK_DB:-Y}" =~ ^[Nn]$ ]]; then
            # odoo.conf is written IN PLACE: it is a single file mount, and
            # sed -i puts a new file in its place. Docker Desktop then cannot
            # start the container again ("error mounting ... odoo.conf"), and
            # with the restart's output thrown away setup went on to say
            # "ePHEM is running" over an Odoo that was down.
            set_env_key ODOO_LIST_DB False
            odoo_conf_set_key odoo.conf list_db False
            if docker compose restart odoo >/dev/null 2>&1; then
                echo -e "  ${GREEN}✓${NC} Database manager disabled. Create databases from bash manage.sh"
                echo "     (d, then n); to open it again set ODOO_LIST_DB=True in .env and re-run setup."
                # nginx refuses /web/database/ itself while the manager is
                # closed: Odoo alone still serves the page and its forms. The
                # config was written above, before this answer was known.
                if [ "$SERVER_ACCESS" = nginx ] && [ -f nginx/active.conf ]; then
                    ( source "$EPHEM_ROOT/scripts/nginx-lib.sh"; rerender_active_conf ) >/dev/null 2>&1 \
                        || echo -e "  ${YELLOW}!${NC} nginx kept its previous config: run this setup once more to write it again."
                fi
            else
                echo -e "  ${RED}✗${NC} Database manager disabled in odoo.conf, but Odoo did not restart."
                echo "     Start it: docker compose up -d --force-recreate odoo   (then: docker compose restart nginx)"
            fi
        else
            echo "  Left enabled — disable it later by setting ODOO_LIST_DB=False in .env"
            echo "  and re-running: bash setup.sh"
        fi
    fi
fi

# ── Server mode: the server updates itself and comes back by itself ──
# The answer given at the top. Nothing is asked of sudo when the server is
# already set the way .env says, so a later run of setup passes silently.
if [ -n "$HOST_UPDATES_CHOICE" ]; then
    echo ""
    set_env_key HOST_AUTO_UPDATES "$HOST_UPDATES_CHOICE"
    if [ "$HOST_UPDATES_CHOICE" = 1 ]; then
        set_env_key HOST_REBOOT_TIME "$HOST_REBOOT_TIME_CHOICE"
        if bash "$EPHEM_ROOT/scripts/host-updates.sh" in-force; then
            echo -e "${GREEN}✓${NC} Automatic updates of this server are on, restart at $HOST_REBOOT_TIME_CHOICE when one needs it"
        else
            echo "Turning on automatic updates of this server (asks for sudo)…"
            bash "$EPHEM_ROOT/scripts/host-updates.sh" apply \
                || echo -e "${YELLOW}!${NC} Not turned on. Once the cause above is fixed: bash scripts/host-updates.sh apply"
        fi
    elif [ -f /etc/apt/apt.conf.d/90ephem-host-updates ]; then
        echo "Automatic updates were turned on from here before: removing our settings (asks for sudo)…"
        bash "$EPHEM_ROOT/scripts/host-updates.sh" remove \
            || echo -e "${YELLOW}!${NC} Remove them later: bash scripts/host-updates.sh remove"
    fi
fi

# ── WSL: ePHEM comes back after Windows starts ──
# Docker Desktop starts the containers before Ubuntu shares the project
# files, and the ones that mount a single file (odoo.conf, active.conf) stay
# down until someone starts them. scripts/dev-autostart.sh starts them again
# each time Docker comes up. Every mode: a training laptop is a server too.
if is_wsl; then
    echo ""
    case "$(bash "$EPHEM_ROOT/scripts/dev-autostart.sh" --state)" in
        installed)
            echo -e "${GREEN}✓${NC} Start-up helper installed: ePHEM comes back by itself after Windows starts" ;;
        missing|stale)
            echo "After Windows starts, Docker Desktop can leave ePHEM down until it is started by hand."
            AUTOSTART_GO=""
            read -r -p "  Install the start-up helper that brings it back by itself (asks for sudo)? [Y/n]: " AUTOSTART_GO || AUTOSTART_GO=n
            if [[ "${AUTOSTART_GO:-Y}" =~ ^[Yy]$ ]]; then
                bash "$EPHEM_ROOT/scripts/dev-autostart.sh" --install \
                    || echo -e "${YELLOW}!${NC} Not installed. Later: bash scripts/dev-autostart.sh --install"
            else
                echo "  Later: bash scripts/dev-autostart.sh --install  (or bash manage.sh, Maintenance)"
            fi ;;
        no-systemd)
            echo -e "${YELLOW}!${NC} After Windows starts, Docker Desktop can leave ePHEM down. The helper that brings it"
            echo "  back needs systemd in WSL: bash scripts/dev-autostart.sh --install says how to turn it on." ;;
    esac
fi

echo ""
echo "========================================="
echo ""
docker compose ps
# Record the mode for manage.sh and the scripts/ tools.
case "$MODE" in
    server)    ephem_mode_save server; set_env_key SERVER_ACCESS "$SERVER_ACCESS" ;;
    demo)      ephem_mode_save demo ;;
    developer) ephem_mode_save dev ;;
esac
compose_files_init
if [ "$MODE" != server ]; then
    LEFT=$(stack_leftovers) || true
    if [ -n "$LEFT" ]; then
        echo ""
        echo -e "${YELLOW}!${NC} Left over from multi-instance mode (still running or on disk):"
        echo "$LEFT" | sed 's/^/    /'
        echo "    Stop and remove the instances with:  bash scripts/dev-instances.sh down"
    fi
fi

# ── Server, nginx: HTTPS in this same run ──
# The domain given at the top. With the organisation's own certificate its
# files are checked and put in (scripts/own-cert.sh): Let's Encrypt is not
# asked, and no DNS record is looked at. Otherwise: a name with no DNS record
# at all is not sent to Let's Encrypt: that attempt is certain to fail, and
# it counts the failures (five an hour for one name).
if [ "$MODE" = "server" ] && [ "$SERVER_ACCESS" = nginx ] && [ -n "$CERT_DOMAIN" ] && [ "$CERT_SOURCE" = own ] \
   && ! grep -Eq '^[^#]*ssl_certificate' nginx/active.conf 2>/dev/null; then
    echo ""
    echo "Turning HTTPS on for $CERT_DOMAIN with your own certificate…"
    if ! bash scripts/own-cert.sh install "$CERT_DOMAIN" "${CERT_FILES[@]}"; then
        echo -e "${YELLOW}!${NC} No HTTPS yet: the site stays on plain HTTP. When the cause above is fixed:"
        echo "   bash scripts/own-cert.sh install $CERT_DOMAIN ${CERT_FILES[*]}"
    fi
elif [ "$MODE" = "server" ] && [ "$SERVER_ACCESS" = nginx ] && [ -n "$CERT_DOMAIN" ] \
   && ! grep -Eq '^[^#]*ssl_certificate' nginx/active.conf 2>/dev/null; then
    echo ""
    CERT_READY=""; CERT_WAIT=""
    for d in $(printf '%s' "$CERT_DOMAIN" | tr ',' ' '); do
        if command -v dig >/dev/null 2>&1 \
           && [ -z "$(dig +short "$d" 2>/dev/null </dev/null | grep -E '^[0-9a-fA-F.:]+$' | head -n1)" ]; then
            CERT_WAIT="$CERT_WAIT $d"
        else
            CERT_READY="${CERT_READY:+$CERT_READY,}$d"
        fi
    done
    if [ -n "$CERT_WAIT" ]; then
        echo -e "${YELLOW}!${NC} No DNS record yet for:$CERT_WAIT"
        echo "   Not asked of Let's Encrypt now. Create the record (type A, this server's"
        echo "   public address), wait until  dig +short$CERT_WAIT  gives that address, then:"
        if [ -n "$CERT_READY" ]; then
            echo "   bash manage.sh, Web access (w), then a (add a domain)."
        else
            echo "   bash setup.sh"
        fi
    fi
    if [ -n "$CERT_READY" ]; then
        echo "Getting the HTTPS certificate for $CERT_READY (Let's Encrypt)…"
        if ! bash scripts/ssl-setup.sh "$CERT_READY" "$CERT_EMAIL"; then
            echo -e "${YELLOW}!${NC} No certificate yet: the site stays on plain HTTP. When the cause above is"
            echo "   fixed, run setup again; it asks Let's Encrypt again."
        fi
    fi
fi

echo ""
echo "========================================="
echo -e "${GREEN}ePHEM is running!${NC}   (EPHEM_MODE=$EPHEM_MODE in .env)"
echo ""

ENV_DOMAIN=$(grep "^DOMAIN=" .env 2>/dev/null | cut -d'=' -f2- | xargs)
ENV_EMAIL=$(grep "^SSL_EMAIL=" .env 2>/dev/null | cut -d'=' -f2- | xargs)
SERVER_IP=$(get_lan_ip)   # the Windows host address under WSL, where Docker Desktop publishes the ports

if [ "$MODE" = "developer" ]; then
    # Paths go through host_path: PyCharm runs on the host GUI, which under WSL
    # is Windows and needs the \\wsl.localhost spelling.
    SCRIPT_DISPLAY=$(host_path "$PWD/scripts/dev-logs.sh")
    ADDONS_DISPLAY=$(host_path "$PWD/addons")
    if is_wsl; then PYCHARM_HOST="Windows"; else PYCHARM_HOST="this machine"; fi

    echo "ePHEM is ready for development:  http://localhost:8069"
    echo ""
    echo -e "${CYAN}${BOLD}One-click Odoo restart + logs in PyCharm${NC}"
    echo ""
    echo "  scripts/dev-logs.sh restarts Odoo and streams its colored logs. Bind it to a"
    echo "  green ▶ so your edit → restart → test loop becomes one click."
    echo ""
    echo "  One-time PyCharm setup:"
    echo "    1. Install PyCharm on ${PYCHARM_HOST} (Community Edition is free)."
    echo "    2. File → Open → this folder (the ePHEM clone is $CORE_NAME/ inside it):"
    printf '         %b%s%b\n' "$BOLD" "$ADDONS_DISPLAY" "$NC"
    echo "    3. Point Git at the clone, or PyCharm shows no branch for it:"
    echo "         Settings (Ctrl+Alt+S) → Version Control → Directory Mappings → +"
    printf '         %b%s%b   (VCS = Git)\n' "$BOLD$GREEN" "$(host_path "$PWD/addons/$CORE_NAME")" "$NC"
    echo "         Commits there go to the ePHEM repository, never to this deploy one."
    echo "    4. Run → Edit Configurations → + → Shell Script:"
    echo "         • Name:            Odoo: restart + logs"
    printf '         • Script path:     %b%s%b\n' "$BOLD$GREEN" "$SCRIPT_DISPLAY" "$NC"
    echo "         • Script options:  (leave empty = just restart + tail logs)"
    echo "    5. Apply → OK, then click the green ▶."
    echo ""
    echo "  Put commands in 'Script options' to update/install modules before the restart."
    echo "  Single-instance needs your database name via -d (the DB you created in the browser):"
    echo -e "         ${BOLD}(empty)${NC}                                     restart + tail logs"
    echo -e "         ${BOLD}-u eoc_signals -d yourdb${NC}                    update one module in \"yourdb\""
    echo -e "         ${BOLD}-u eoc_base,eoc_incident_management -d yourdb${NC}   update several at once"
    echo -e "         ${BOLD}-i my_new_module -d yourdb${NC}                  install a new module"
    echo "    Make one run config per scenario so each is its own labelled ▶."
    echo ""
    echo "  Same thing from the terminal:"
    echo "         bash scripts/dev-logs.sh"
    echo "         bash scripts/dev-logs.sh -u eoc_signals -d yourdb"
    echo ""
    echo -e "${CYAN}${BOLD}Day-to-day menu${NC}"
    echo "  bash manage.sh    (status, addons: pull/switch/add a repository, restart + logs, module updates, doctor, databases)"
    echo ""
    echo -e "${CYAN}${BOLD}Need several Odoo servers at once?${NC}"
    echo "  Re-run:  bash setup.sh → 3 (Developer) → y (already set up) → 2 (Re-run setup) → 2 (Multi-instance)"
    echo "  Each instance then gets its own ▶ — same script path, its name as the first option:"
    echo -e "         ${BOLD}1${NC}                                      restart + tail instance 1"
    echo -e "         ${BOLD}1 -u eoc_signals${NC}                       update a module on instance 1"

elif [ "$MODE" = "demo" ]; then
    DEMO_ADMIN_PASS=$(grep "^ODOO_ADMIN_PASSWORD=" .env | cut -d'=' -f2- | xargs)
    echo "Your demo is available at:"
    echo "  http://localhost:8069       (on this machine)"
    if [ -n "$SERVER_IP" ] && [ "$SERVER_IP" != "127.0.0.1" ]; then
        echo "  http://$SERVER_IP:8069   (from other devices on the network)"
    fi
    echo ""
    echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo -e "${CYAN}  First time? Create a database:${NC}"
    echo ""
    echo "  1. Open the URL above in your browser"
    echo "  2. Fill in the database creation form"
    echo "  3. When asked for Master Password, use:"
    echo ""
    echo -e "     ${BOLD}${GREEN}$DEMO_ADMIN_PASS${NC}"
    echo ""
    echo "  (This is your ODOO_ADMIN_PASSWORD from .env)"
    echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo ""
    echo "When you're done:"
    echo "  docker compose down      — stop (keep data)"
    echo "  docker compose down -v   — stop and wipe all data"

else
    if [ "$SERVER_ACCESS" = direct ]; then
        echo "Your site is available at:"
        echo "  http://${DIRECT_BIND_HOST:-$SERVER_IP}:$DIRECT_PORT  (directly, no nginx, no SSL)"
        echo ""
        echo "  Open port $DIRECT_PORT in the server's firewall if other machines cannot reach it."
        echo "  Another port later: run this setup again (DIRECT_PORT in .env; the port inside"
        echo "  the container stays 8069, so leave xmlrpc_port in odoo.conf alone)."
        echo "  Plain HTTP: keep it on a closed network or VPN."
        echo ""
        echo "  Domains and HTTPS later:  bash setup.sh → 1) Server deploy → 1) Reverse proxy (nginx) on this server"
    elif [ "$SERVER_ACCESS" = proxy ] && [ "$PROXY_LOCAL" = a ]; then
        echo "Your site will be at:"
        echo "  https://$PROXY_DOMAIN"
        echo "It is served by your own reverse proxy on this server, in front of Odoo on 127.0.0.1."
        echo ""
        echo "  What to do now, on this server:"
        echo "  1. The certificate first: your proxy cannot load the site without it."
        echo "       nginx with certbot:  sudo certbot certonly --nginx -d $PROXY_DOMAIN"
        echo "       Apache with certbot: sudo certbot certonly --apache -d $PROXY_DOMAIN"
        echo "     Your own certificate files work too: change the two certificate lines of the file."
        echo "  2. Take the file for your proxy and follow the steps at the top of it:"
        echo "       nginx:   ${PROXY_CONF_FILE:-nginx/proxy/$PROXY_DOMAIN.conf (not written, see above)}"
        echo "       Apache:  ${PROXY_CONF_FILE_APACHE:-nginx/proxy/$PROXY_DOMAIN.apache.conf (not written, see above)}"
        echo "     It points at 127.0.0.1 port 8069 (the site) and 8072 (chat and live updates)."
        echo ""
        echo "  If you change the upload limit or the RPC settings later in bash manage.sh,"
        echo "  the two files are written again. Copy the file into place again and reload."
        echo "  To change the domain, or to move the proxy to another machine, run this setup again."
    elif [ "$SERVER_ACCESS" = proxy ]; then
        echo "Your site will be at:"
        echo "  https://$PROXY_DOMAIN"
        echo "It is served by the reverse proxy on the other machine${PROXY_FROM:+ ($PROXY_FROM)}."
        echo ""
        echo "  What to do now, on that machine:"
        echo "  1. Copy one of these two files to it. Take the one for the proxy it runs:"
        echo "       nginx:   ${PROXY_CONF_FILE:-nginx/proxy/$PROXY_DOMAIN.conf (not written, see above)}"
        echo "       Apache:  ${PROXY_CONF_FILE_APACHE:-nginx/proxy/$PROXY_DOMAIN.apache.conf (not written, see above)}"
        echo "  2. Follow the steps at the top of the file. They say where to put it and"
        echo "     how to load it."
        echo "  3. Make sure that machine can reach this server on two ports:"
        echo "       $PROXY_BIND_HOST port 8069   the site"
        echo "       $PROXY_BIND_HOST port 8072   chat and live updates"
        echo ""
        echo "  Using another proxy (HAProxy, a load balancer…)? There is no ready file"
        echo "  for it. Use these two as an example: README → Mode 1 lists what it must do."
        echo ""
        echo "  If you change the upload limit or the RPC settings later in bash manage.sh,"
        echo "  the two files are written again. Copy the file to that machine again."
        echo ""
        if [ -n "$PROXY_FROM" ]; then
            echo "  Only $PROXY_FROM is allowed to reach those two ports."
            echo "  To check:  bash scripts/proxy-firewall.sh status"
        else
            echo -e "  ${YELLOW}!${NC} Any machine that reaches this server can use those two ports, because"
            echo "    the address of the proxy machine is not set. When you know it, put it"
            echo "    in .env as PROXY_FROM=<address> and run: bash scripts/proxy-firewall.sh apply"
            echo "    (Once the proxy is in use, bash scripts/proxy-firewall.sh detect finds the address.)"
        fi
        echo "  To change the address, the proxy or the domain later, run this setup again."
    elif grep -Eq '^[^#]*ssl_certificate' nginx/active.conf 2>/dev/null; then
        DOMAIN=$(grep "server_name" nginx/active.conf | grep -v "#" \
                 | sed 's/.*server_name//;s/;//' | tr ' ' '\n' \
                 | grep -Ev '^(_)?$' | head -1)
        echo "Your site is available at:"
        echo "  https://$DOMAIN"
        echo ""
        echo "Next steps:"
        echo "  • Add your domains:         bash manage.sh   then w (Web access), a"
        echo "  • Create/restore databases: bash manage.sh   then d (Databases and backups), n or r"
        echo "  • Set up automatic backups: crontab -e   (README → Backups)"
    elif [ -n "$ENV_DOMAIN" ] && [ "$CERT_SOURCE" = own ]; then
        echo "Your site is available at:"
        echo "  http://$ENV_DOMAIN  (plain HTTP: your certificate was not put in, see above)"
        echo ""
        echo -e "${YELLOW}Until it is, every password crosses the network readable:${NC} do not create"
        echo "the database or log in yet. With the right files:"
        echo "  bash scripts/own-cert.sh install $ENV_DOMAIN FILE [FILE...]"
    elif [ -n "$ENV_DOMAIN" ]; then
        echo "Your site is available at:"
        echo "  http://$ENV_DOMAIN  (plain HTTP: the certificate was not issued, see above)"
        echo ""
        echo -e "${YELLOW}Until it is, every password crosses the network readable:${NC} do not create"
        echo "the database or log in yet. Once the DNS record points at this server and"
        echo "ports 80 and 443 are open, run this setup again: it asks Let's Encrypt again."
        echo "(Where the internet cannot reach this server: setup again, and choose your"
        echo "organisation's own certificate.)"
    else
        echo "Your site is available at:"
        echo "  http://$SERVER_IP  (no domain, plain HTTP)"
        echo ""
        echo -e "${YELLOW}Plain HTTP: every password crosses the network readable.${NC} Keep this"
        echo "server on a closed network, and create its databases from bash manage.sh"
        echo "(d, then n) rather than in the browser. Once it has a domain name, run this"
        echo "setup again: it asks for the name and sets up HTTPS in the same run."
    fi

    if [ "$SERVER_DATABASE" = external ]; then
        echo ""
        echo "The database is on $DB_HOST_CHOICE (port $DB_PORT_CHOICE): $(db_protection_text "$DB_SSLMODE_CHOICE")."
        echo "  • Its state, and that live updates (chat) still work:  bash scripts/external-db.sh check"
        echo "  • Backups still run from this server: ePHEM's own databases there, plus the files here"
    fi

    echo ""
    echo -e "${BOLD}Day-to-day management — the production menu:${NC}"
    echo "  bash manage.sh"
    echo "  (updates, restart, databases and backups, domains and HTTPS,"
    echo "   workers, automatic updates of the server, status and security check)"
fi

echo ""

# ── Deploy key notice (server/demo only) ─────
if [ "${NEEDS_ADDONS_ACCESS:-false}" = true ] && [ -f "$HOME/.ssh/ephem_addons_deploy.pub" ]; then
    echo ""
    echo -e "${YELLOW}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo -e "${YELLOW}  ePHEM CUSTOM MODULES — ACTION REQUIRED${NC}"
    echo -e "${YELLOW}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo ""
    echo "  ePHEM is running, but without custom modules."
    echo "  To get the ePHEM modules, send the key below to:"
    echo ""
    echo -e "  ${BOLD}${CYAN}ephem@pheoc.com${NC}"
    echo ""
    echo -e "  ${BOLD}Include your country/server name in the email subject.${NC}"
    echo ""
    echo -e "  ${GREEN}╔══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "  ${GREEN}║  COPY EVERYTHING BETWEEN THE LINES AND PASTE IN YOUR EMAIL  ║${NC}"
    echo -e "  ${GREEN}╚══════════════════════════════════════════════════════════════╝${NC}"
    echo ""
    echo -e "  ${CYAN}$(cat $HOME/.ssh/ephem_addons_deploy.pub)${NC}"
    echo ""
    echo -e "  ${GREEN}╔══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "  ${GREEN}║  END OF KEY                                                 ║${NC}"
    echo -e "  ${GREEN}╚══════════════════════════════════════════════════════════════╝${NC}"
    echo ""
    echo "  Once the ePHEM team confirms your key has been added, run:"
    echo ""
    echo -e "  ${BOLD}bash scripts/clone-addons.sh${NC}"
    echo ""
    echo "  It downloads the modules and restarts Odoo. It asks no questions:"
    echo "  you do not have to go through this setup again."
    echo ""
    echo -e "${YELLOW}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo ""
fi
# ── Module update warning ─────────────────────
# Show this if addons were updated — make it impossible to miss
if [ "${ADDONS_UPDATED:-false}" = true ]; then
    echo ""
    echo -e "${RED}╔══════════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${RED}║                                                                  ║${NC}"
    echo -e "${RED}║   ⚠  ACTION REQUIRED — ODOO MODULE UPDATE NEEDED                ║${NC}"
    echo -e "${RED}║                                                                  ║${NC}"
    echo -e "${RED}╠══════════════════════════════════════════════════════════════════╣${NC}"
    echo -e "${RED}║                                                                  ║${NC}"
    echo -e "${RED}║  The custom addon code was updated, but Odoo's database has      ║${NC}"
    echo -e "${RED}║  not been told about the changes yet.                            ║${NC}"
    echo -e "${RED}║                                                                  ║${NC}"
    echo -e "${RED}║  Without running the module update, you may see:                 ║${NC}"
    echo -e "${RED}║    • Missing fields or buttons                                   ║${NC}"
    echo -e "${RED}║    • Old views not reflecting new changes                        ║${NC}"
    echo -e "${RED}║    • Errors on pages that used to work                           ║${NC}"
    echo -e "${RED}║                                                                  ║${NC}"
    echo -e "${RED}╠══════════════════════════════════════════════════════════════════╣${NC}"
    echo -e "${RED}║                                                                  ║${NC}"
    echo -e "${RED}║  Run this now:                                                   ║${NC}"
    echo -e "${RED}║                                                                  ║${NC}"
    echo -e "${RED}║    bash scripts/update-modules.sh                                ║${NC}"
    echo -e "${RED}║                                                                  ║${NC}"
    echo -e "${RED}╚══════════════════════════════════════════════════════════════════╝${NC}"
    echo ""
fi

# ── Setup updates: what this server has not applied yet ──
# Running setup again does not apply them (scripts/server-update.sh does).
if [ "$MODE" = "server" ] && [ -n "$(setup_updates_pending)" ]; then
    echo ""
    echo -e "${YELLOW}!${NC} These scripts are at setup version $(setup_version_scripts), this server is at $(setup_version_server)."
    echo "  To apply what lies between:  bash scripts/server-update.sh   (or bash manage.sh, u, then s)"
    echo ""
fi
