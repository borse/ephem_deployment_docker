#!/bin/bash
# ──────────────────────────────────────────────
# ePHEM: bring this server's setup up to the version of these scripts
#
# A git pull changes the scripts, not the server. Whatever a server set up
# before has to do once to be as these scripts set one up today is a
# numbered update, one file in scripts/updates/. The number of the newest
# one is the setup version of these scripts; the number of the last one this
# server applied is in .env (EPHEM_SETUP_VERSION; none counts as 0).
#
# This applies what lies between the two, lowest number first, and writes
# the new number into .env after each update. An update that does not
# finish stops the run: the server stays at the version before, the updates
# after it wait, and the same command goes on from there once the reason is
# gone. Each update says before it runs what it changes and what it
# interrupts.
#
# Usage:  bash scripts/server-update.sh            both versions and what there is to apply, one question, then all of it
#         bash scripts/server-update.sh --check    both versions and what there is to apply; changes nothing (exit 3 when something is)
#         bash scripts/server-update.sh --yes      no question
#         bash scripts/server-update.sh --mark N   write version N into .env and run nothing: for an update
#                                                  dealt with by hand, or to have one run again (N below it)
#
# In the menu: bash manage.sh, u (Update), then s. Its first screen says
# when there is something to apply.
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
# shellcheck source=scripts/stack-lib.sh
source "$SCRIPT_DIR/scripts/stack-lib.sh"

MODE=ask; MARK=""
while [ $# -gt 0 ]; do
    case "$1" in
        --check)   MODE=check ;;
        --yes|-y)  MODE=yes ;;
        --mark)    MODE=mark; MARK="${2:-}"; [ $# -gt 1 ] && shift ;;
        -h|--help) sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)         echo -e "${RED}✗${NC} Unknown option: $1 (see: bash scripts/server-update.sh --help)"; exit 1 ;;
    esac
    shift
done

if [ ! -f "$EPHEM_ROOT/.env" ]; then
    echo -e "${RED}✗${NC} No .env in this folder: this checkout has not been set up (bash setup.sh)."
    exit 1
fi
ephem_mode
if [ "$EPHEM_MODE" != server ]; then
    echo -e "${GREEN}✓${NC} Nothing to apply: the setup updates are for servers, and this checkout is"
    echo "  $(ephem_mode_label)."
    exit 0
fi

# Two files with one number would make "the version" mean two things.
DOUBLE="$(setup_updates | cut -f1 | uniq -d | xargs)"
if [ -n "$DOUBLE" ]; then
    echo -e "${RED}✗${NC} scripts/updates/ holds more than one update with the number $DOUBLE. Nothing was run."
    echo "  A checkout that is not complete, or two changes merged? git status, then git pull."
    exit 1
fi

HERE="$(setup_version_server)"
THEIRS="$(setup_version_scripts)"

if [ "$MODE" = mark ]; then
    case "$MARK" in
        ''|*[!0-9]*) echo -e "${RED}✗${NC} --mark needs a number from 0 to $THEIRS."; exit 1 ;;
    esac
    MARK=$((10#$MARK))
    if [ "$MARK" -gt "$THEIRS" ]; then
        echo -e "${RED}✗${NC} These scripts know no update $MARK: their setup version is $THEIRS."
        exit 1
    fi
    set_env_key EPHEM_SETUP_VERSION "$MARK"
    echo -e "${GREEN}✓${NC} This server is now recorded at setup version $MARK (it was $HERE). Nothing was run."
    exit 0
fi

echo ""
echo "========================================="
echo "  ePHEM: the setup of this server"
echo "========================================="
echo ""
echo "  This server:    setup version $HERE"
echo "  These scripts:  setup version $THEIRS"
echo ""

mapfile -t PENDING < <(setup_updates_pending)
if [ ${#PENDING[@]} -eq 0 ]; then
    if [ "$HERE" -gt "$THEIRS" ]; then
        echo -e "${GREEN}✓${NC} Nothing to apply. This server was set up by newer scripts than the ones in"
        echo "  this folder (an older commit checked out?)."
    else
        echo -e "${GREEN}✓${NC} Nothing to apply: this server is set up as these scripts set one up today."
    fi
    exit 0
fi

show_update() {  # show_update NUMBER FILE
    local does stops
    echo -e "  ${BOLD}$1  $(setup_update_field "$2" title | grep . || echo "${2##*/}")${NC}"
    does="$(setup_update_field "$2" does)";   [ -n "$does" ]  && echo "     Does:   $does"
    stops="$(setup_update_field "$2" stops)"; [ -n "$stops" ] && echo "     Stops:  $stops"
    return 0
}

if [ ${#PENDING[@]} -eq 1 ]; then echo "  One update to apply:"; else echo "  ${#PENDING[@]} updates to apply, in this order:"; fi
echo ""
for line in "${PENDING[@]}"; do
    show_update "${line%%$'\t'*}" "${line#*$'\t'}"
done

if [ "$MODE" = check ]; then
    echo ""
    echo "  To apply: bash scripts/server-update.sh   (or bash manage.sh, u, then s)"
    exit 3
fi
if [ "$MODE" = ask ]; then
    echo ""
    read -r -p "  Apply now? [Y/n]: " C || C=n
    if [[ "${C:-Y}" =~ ^[Nn] ]]; then echo "  Nothing was changed."; exit 0; fi
fi

for line in "${PENDING[@]}"; do
    N="${line%%$'\t'*}"; FILE="${line#*$'\t'}"
    echo ""
    echo -e "${CYAN}──${NC} ${BOLD}Update $N${NC}: $(setup_update_field "$FILE" title | grep . || echo "${FILE##*/}")"
    # Its own process, from the repo root, with no answer waiting for it on
    # the keyboard: an update asks nothing.
    if ( cd "$EPHEM_ROOT" && bash "$FILE" </dev/null ); then
        set_env_key EPHEM_SETUP_VERSION "$N"
        echo ""
        echo -e "${GREEN}✓${NC} Update $N is applied: this server is at setup version $N."
    else
        echo ""
        echo -e "${RED}✗${NC} Update $N did not finish (its lines above say why). This server stays at"
        echo "  setup version $(setup_version_server), and the updates after it were not started."
        echo "  Once the reason is gone:           bash scripts/server-update.sh"
        echo "  Dealt with by hand instead:        bash scripts/server-update.sh --mark $N"
        exit 1
    fi
done

echo ""
echo -e "${GREEN}✓${NC} This server is set up as these scripts set one up today (setup version $(setup_version_server))."
exit 0
