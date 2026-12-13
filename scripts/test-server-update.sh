#!/bin/bash
# ──────────────────────────────────────────────
# ePHEM: the setup version of a server and its updates, checks (developer
# machine, not the server)
#
# scripts/server-update.sh, the functions it rests on (scripts/stack-lib.sh)
# and the lines of the menu (manage.sh), tried in a throwaway directory that
# stands in for the repo root, with updates of this run's own. No Docker, no
# network, a few seconds:
#   - the two numbers: of the scripts (the newest file of scripts/updates/),
#     of the server (EPHEM_SETUP_VERSION in .env; none or anything that is
#     no number counts as 0)
#   - --check and an answer of no change nothing
#   - updates run lowest number first, each from the repo root and with no
#     keyboard, and the number is written after each one
#   - an update that does not finish stops the run: the version stays, the
#     updates after it are not started, and the next run goes on from there
#   - --mark, a server newer than the scripts, two files with one number, a
#     checkout that is no server
#   - what the first screen and the Update screen of the menu say
#   - the updates this repository ships: numbered without a gap, each with
#     its three lines for people
#
# What update 1 itself does to a server is checked with real containers in
# scripts/test-encryption-update.sh.
#
# Usage: bash scripts/test-server-update.sh
# ──────────────────────────────────────────────
set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

mkdir -p "$T/scripts/updates"
cp "$REPO/scripts/stack-lib.sh" "$REPO/scripts/ssh-hostkeys-lib.sh" "$REPO/scripts/server-update.sh" "$T/scripts/"
( umask 077; printf 'POSTGRES_PASSWORD=not-a-real-one\nEPHEM_MODE=server\n' > "$T/.env" )

export EPHEM_ROOT="$T"
# shellcheck source=stack-lib.sh
source "$REPO/scripts/stack-lib.sh"

PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); printf '  \033[0;32m✓\033[0m %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  \033[0;31m✗\033[0m %s\n' "$1"; }
is()   { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2', wanted '$3'"; fi; }
has()  { if printf '%s\n' "$2" | grep -q -- "$3"; then ok "$1"; else bad "$1: no '$3' in: $(printf '%s' "$2" | tail -n 6 | tr '\n' '|')"; fi; }
hasnt(){ if printf '%s\n' "$2" | grep -q -- "$3"; then bad "$1: '$3' is there"; else ok "$1"; fi; }

TAB="$(printf '\t')"
run()     { bash "$T/scripts/server-update.sh" "$@" 2>&1 | sed 's/\x1b\[[0-9;]*m//g'; return "${PIPESTATUS[0]}"; }
version() { grep '^EPHEM_SETUP_VERSION=' "$T/.env" | cut -d= -f2 | grep . || echo none; }
ran()     { cat "$T/ran" 2>/dev/null | xargs; }
# An update of this run: it writes its number into $T/ran, where it ran
# from and whether a keyboard answered, and ends as the file $T/fail-N says.
update_file() {  # update_file NUMBER NAME TITLE
    cat > "$T/scripts/updates/$1-$2.sh" <<EOF
#!/bin/bash
# title: $3
# does: changes the part called $2
# stops: nothing
echo "$1" >> "$T/ran"
pwd > "$T/where-$1"
if read -r answer; then echo "answered: \$answer" > "$T/keyboard-$1"; else echo none > "$T/keyboard-$1"; fi
echo "the lines of update $1"
[ ! -e "$T/fail-$1" ]
EOF
}

echo "The two numbers"
is "no update at all: the scripts are at 0"        "$(setup_version_scripts)" 0
is "and nothing is pending"                        "$(setup_updates_pending | wc -l | tr -d ' ')" 0
out="$(run)"; rc=$?
is "the command then has nothing to apply"         "$rc $(printf '%s\n' "$out" | grep -c 'Nothing to apply')" "0 1"
update_file 001 first  "The first change"
update_file 002 second "The second change"
update_file 003 third  "The third change"
printf 'not an update\n' > "$T/scripts/updates/README.txt"
printf '#!/bin/bash\n' > "$T/scripts/updates/helper.sh"
is "three updates: the scripts are at 3"           "$(setup_version_scripts)" 3
is "only numbered files count, lowest first"       "$(setup_updates | cut -f1 | xargs)" "1 2 3"
is "a server with no number is at 0"               "$(setup_version_server)" 0
is "so all three are pending"                      "$(setup_updates_pending | cut -f1 | xargs)" "1 2 3"
set_env_key EPHEM_SETUP_VERSION "soon"
is "a value that is no number counts as 0"         "$(setup_version_server)" 0
set_env_key EPHEM_SETUP_VERSION "008"
is "a number written with zeros is read as it is meant" "$(setup_version_server)" 8
set_env_key EPHEM_SETUP_VERSION "2"
is "at 2, only the third is pending"               "$(setup_updates_pending | cut -f1 | xargs)" "3"
is "the title of an update is read from its head"  "$(setup_update_field "$T/scripts/updates/002-second.sh" title)" "The second change"
is "what it changes"                               "$(setup_update_field "$T/scripts/updates/002-second.sh" does)" "changes the part called second"
grep -v '^EPHEM_SETUP_VERSION=' "$T/.env" > "$T/env.tmp" && cat "$T/env.tmp" > "$T/.env"

echo; echo "--check, and an answer of no"
out="$(run --check)"; rc=$?
is "--check: exit 3, something is pending"         "$rc" 3
has "this server's version"                        "$out" "This server:    setup version 0"
has "the version of the scripts"                   "$out" "These scripts:  setup version 3"
has "how many"                                     "$out" "3 updates to apply, in this order"
has "each by its number and title"                 "$out" "^  2  The second change$"
has "what it changes"                              "$out" "Does:   changes the part called third"
has "what it interrupts"                           "$out" "Stops:  nothing"
has "and how to apply"                             "$out" "bash scripts/server-update.sh"
is "--check ran nothing and wrote nothing"         "$(ran) $(version)" " none"
out="$(printf 'n\n' | run)"; rc=$?
is "an answer of no: exit 0"                       "$rc" 0
has "and it says so"                               "$out" "Nothing was changed"
is "nothing ran"                                   "$(ran) $(version)" " none"
out="$(run </dev/null)"; rc=$?
is "no keyboard and no --yes: nothing ran either"  "$rc $(ran) $(version)" "0  none"

echo; echo "An update that does not finish"
: > "$T/fail-002"
out="$(run --yes)"; rc=$?
is "exit 1"                                        "$rc" 1
is "the first ran, the second ran, the third was not started" "$(ran)" "001 002"
is "the server is at the last one that finished"   "$(version)" 1
has "the first is said to be applied"              "$out" "Update 1 is applied: this server is at setup version 1"
has "the second is said not to have finished"      "$out" "Update 2 did not finish"
has "its own lines are shown"                      "$out" "the lines of update 002"
has "and the way on"                               "$out" "bash scripts/server-update.sh --mark 2"
is "an update runs from the repo root"             "$(cat "$T/where-001")" "$T"
is "and no keyboard answers it"                    "$(cat "$T/keyboard-001")" none
is ".env is still for its owner alone"             "$(stat -c '%a' "$T/.env" 2>/dev/null || stat -f '%Lp' "$T/.env")" 600
is "and holds what it held"                        "$(grep -c '^POSTGRES_PASSWORD=not-a-real-one$' "$T/.env")" 1
out="$(run --check)"; rc=$?
has "the next look names what is left"             "$rc $out" "^3 \|2 updates to apply"

echo; echo "The next run goes on from there"
rm -f "$T/fail-002" "$T/ran"
out="$(printf '\n' | run)"; rc=$?
is "an answer of Enter applies: exit 0"            "$rc" 0
is "the second and the third ran, the first not again" "$(ran)" "002 003"
is "the server is at 3"                            "$(version)" 3
has "it says so"                                   "$out" "set up as these scripts set one up today (setup version 3)"
is "the number is in .env once"                    "$(grep -c '^EPHEM_SETUP_VERSION=' "$T/.env")" 1
rm -f "$T/ran"
out="$(run --yes)"; rc=$?
is "run again: exit 0, nothing ran"                "$rc $(ran)" "0 "
has "nothing to apply"                             "$out" "Nothing to apply: this server is set up as these scripts set one up today"
out="$(run --check)"; rc=$?
is "--check: exit 0"                               "$rc" 0

echo; echo "A new update arrives (the next git pull)"
update_file 004 fourth "The fourth change"
is "the scripts are at 4, one is pending"          "$(setup_version_scripts) $(setup_updates_pending | cut -f1 | xargs)" "4 4"
out="$(run --check)"; rc=$?
has "one update, said in the singular"             "$out" "One update to apply"
out="$(run --yes)"; rc=$?
is "it alone runs, and the server is at 4"         "$rc $(ran) $(version)" "0 004 4"

echo; echo "--mark"
rm -f "$T/ran"
out="$(run --mark 2)"; rc=$?
is "--mark 2: exit 0, the server is at 2, nothing ran" "$rc $(version) $(ran)" "0 2 "
has "it says what it was"                          "$out" "recorded at setup version 2 (it was 4)"
is "the third and fourth are pending again"        "$(setup_updates_pending | cut -f1 | xargs)" "3 4"
out="$(run --mark 9)"; rc=$?
is "a number these scripts do not know: refused"   "$rc $(version)" "1 2"
out="$(run --mark soon)"; rc=$?
is "no number: refused"                            "$rc $(version)" "1 2"
out="$(run --mark)"; rc=$?
is "nothing after --mark: refused"                 "$rc $(version)" "1 2"
out="$(run --nonsense)"; rc=$?
is "an option nobody knows: refused, nothing ran"  "$rc $(ran)" "1 "

echo; echo "Where it does not apply, or must not run"
set_env_key EPHEM_SETUP_VERSION 9
out="$(run --yes)"; rc=$?
is "a server newer than these scripts: exit 0, nothing ran" "$rc $(ran) $(version)" "0  9"
has "said as such"                                 "$out" "set up by newer scripts"
set_env_key EPHEM_SETUP_VERSION 0
cp "$T/scripts/updates/002-second.sh" "$T/scripts/updates/002-twice.sh"
out="$(run --yes)"; rc=$?
is "two files with one number: exit 1, nothing ran" "$rc $(ran) $(version)" "1  0"
has "the number is named"                          "$out" "more than one update with the number 2"
rm -f "$T/scripts/updates/002-twice.sh"
set_env_key EPHEM_MODE dev
out="$(run --yes)"; rc=$?
is "a developer checkout: exit 0, nothing ran"     "$rc $(ran) $(version)" "0  0"
has "said as such"                                 "$out" "the setup updates are for servers"
set_env_key EPHEM_MODE server
mv "$T/.env" "$T/env.aside"
out="$(run --yes)"; rc=$?
is "a checkout never set up: exit 1"               "$rc $(ran)" "1 "
[ -e "$T/.env" ] && bad "a .env was made where there was none" || ok "and no .env is made"
mv "$T/env.aside" "$T/.env"

echo; echo "What the menu says (manage.sh)"
eval "$(sed -n '/^v2_setup_pending() {/p; /^v2_setup_label() {/,/^}/p; /^v2_setup_notice() {/,/^}/p' "$REPO/manage.sh")"
declare -f v2_setup_pending v2_setup_label v2_setup_notice >/dev/null && ok "the functions are found in manage.sh" || bad "manage.sh: v2_setup_pending, v2_setup_label or v2_setup_notice is missing"
YELLOW=""; NC=""; EPHEM_MODE=server
set_env_key EPHEM_SETUP_VERSION 3
out="$(v2_setup_notice)"
is "one pending: an empty line, then three lines"  "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" 4
has "the two numbers"                              "$out" "^  ! These scripts are at setup version 4, this server is at 3: one update to apply\.$"
has "the update by its title"                      "$out" "^     4  The fourth change$"
has "and where to apply it"                        "$out" "^     To apply: u (Update), then s\."
is "the option on the Update screen"               "$(v2_setup_label)" "this server is at version 3, these scripts at 4: 1 to apply"
set_env_key EPHEM_SETUP_VERSION 0
update_file 005 fifth "The fifth change"
out="$(v2_setup_notice)"
has "five pending: the count"                      "$out" "this server is at 0: 5 updates to apply\.$"
has "the first three are named"                    "$out" "^     3  The third change$"
hasnt "the fourth is not"                          "$out" "The fourth change"
has "the rest is counted"                          "$out" "^     and 2 more$"
set_env_key EPHEM_SETUP_VERSION 5
is "nothing pending: no line on the first screen"  "$(v2_setup_notice | wc -l | tr -d ' ')" 0
is "and the option says so"                        "$(v2_setup_label)" "version 5, nothing to apply"
set_env_key EPHEM_SETUP_VERSION 0
is "a developer machine: no line"                  "$(EPHEM_MODE=dev; v2_setup_notice | wc -l | tr -d ' ')" 0

echo; echo "The updates of this repository"
EPHEM_ROOT="$REPO"; SETUP_UPDATES_DIR="$REPO/scripts/updates"
LIST="$(setup_updates)"
N="$(printf '%s\n' "$LIST" | grep -c .)"
[ "$N" -ge 1 ] && ok "there is at least one ($N)" || bad "scripts/updates/ holds no update"
is "numbered from 1 with no gap and no number twice" "$(printf '%s\n' "$LIST" | cut -f1 | xargs)" "$(seq 1 "$N" | xargs)"
is "the newest is the version of the scripts"      "$(setup_version_scripts)" "$N"
while IFS="$TAB" read -r _ file; do
    [ -n "$file" ] || continue
    name="${file##*/}"
    bash -n "$file" 2>/dev/null && ok "$name: bash reads it" || bad "$name: bash -n fails"
    for field in title does stops; do
        [ -n "$(setup_update_field "$file" "$field")" ] && ok "$name: says its $field" || bad "$name: no '# $field:' line"
    done
done <<EOF_LIST
$LIST
EOF_LIST
grep -qF 'set_env_key EPHEM_SETUP_VERSION "$(setup_version_scripts)"' "$REPO/setup.sh" \
    && ok "setup.sh starts a new server at the version of the scripts" || bad "setup.sh does not write the version on a new server"

echo
echo "passed: $PASS   failed: $FAIL"
[ "$FAIL" -eq 0 ]
