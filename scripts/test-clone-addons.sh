#!/bin/bash
# ──────────────────────────────────────────────
# ePHEM: clone-addons.sh check (developer machine, not the server)
#
# Runs scripts/clone-addons.sh in a throwaway copy of this checkout, with a
# home folder of its own, against stand-ins: an `ssh` that answers what GitHub
# answers (key accepted, key unknown, no network), a local git repository in
# place of the ePHEM one, and a `docker` that only records what it is asked.
# Nothing here reaches GitHub or Docker, and nothing on this machine changes.
#
# Checks what the command promises: it changes nothing until GitHub accepts
# the key, a download that stops leaves the folder as it was, the modules end
# up in addons/<clone> with odoo.conf pointing at them, and Odoo is restarted
# once, only when it is running.
#
# Needs: git, ssh-keygen. Usage: bash scripts/test-clone-addons.sh
# ──────────────────────────────────────────────
set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  \033[0;32m✓\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[0;31m✗\033[0m %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/      /'; }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${OUT:-}"; fi; }   # check TEXT 'condition'

for tool in git ssh-keygen; do
    command -v "$tool" >/dev/null 2>&1 || { echo "Needs $tool."; exit 1; }
done

# What the script will ask for, read from the library it uses.
read -r CORE_NAME CORE_BRANCH CORE_REPO < <(
    EPHEM_ROOT="$T/none" bash -c "source '$REPO/scripts/stack-lib.sh' 2>/dev/null; echo \"\$CORE_NAME \$CORE_BRANCH \$CORE_REPO\"")

# ── Stand-ins ─────────────────────────────────
FAKE="$T/fake"; BIN="$T/bin"; mkdir -p "$FAKE" "$BIN"
cat > "$BIN/ssh" <<EOF
#!/bin/bash
echo "\$*" >> "$FAKE/ssh.log"
cat "$FAKE/ssh.answer" >&2
exit 1          # GitHub closes the session either way: no shell
EOF
cat > "$BIN/ssh-keyscan" <<EOF
#!/bin/bash
exit 0          # no network: nothing to verify
EOF
# docker: `compose ps -aq SVC` gives a container id while FAKE/state exists,
# `inspect` gives the state written there, the rest succeeds and is recorded.
cat > "$BIN/docker" <<EOF
#!/bin/bash
echo "\$*" >> "$FAKE/docker.log"
case " \$* " in
    *" ps -aq nginx "*) ;;
    *" ps -aq "*)       [ -f "$FAKE/state" ] && echo c0ffee ;;
    *" inspect "*)      cat "$FAKE/state" 2>/dev/null ;;
esac
exit 0
EOF
chmod +x "$BIN"/*

# The "ePHEM repository": one module on the branch setup asks for.
mkdir -p "$T/src/eoc_base"
echo "{'name': 'base'}" > "$T/src/eoc_base/__manifest__.py"
git -C "$T/src" init -q -b "$CORE_BRANCH" 2>/dev/null || { git -C "$T/src" init -q; git -C "$T/src" checkout -q -b "$CORE_BRANCH"; }
git -C "$T/src" -c user.name=test -c user.email=test@example.invalid add -A
git -C "$T/src" -c user.name=test -c user.email=test@example.invalid commit -q -m modules
git clone -q --bare "$T/src" "$T/origin.git"

# A fresh checkout and home: .env, odoo.conf and the empty clone folder the
# way setup leaves them while the key has no access. `fresh MODE [nokey]`.
fresh() {
    rm -rf "$T/co" "$T/home" "$FAKE"/*.log "$FAKE/state"
    mkdir -p "$T/co/scripts" "$T/co/addons/$CORE_NAME" "$T/home/.ssh"
    cp "$REPO/scripts/clone-addons.sh" "$REPO/scripts/stack-lib.sh" "$REPO/scripts/ssh-hostkeys-lib.sh" "$T/co/scripts/"
    echo "EPHEM_MODE=$1" > "$T/co/.env"
    printf '[options]\naddons_path = /wrong\nworkers = 2\n' > "$T/co/odoo.conf"
    touch "$T/co/docker-compose.yml"
    # github.com already trusted (any key will do: the stand-in ssh never checks it)
    ssh-keygen -q -t ed25519 -N "" -f "$T/home/hostkey" >/dev/null
    echo "github.com $(cut -d' ' -f1,2 "$T/home/hostkey.pub")" > "$T/home/.ssh/known_hosts"
    if [ "${2:-}" != nokey ]; then
        ssh-keygen -q -t ed25519 -N "" -C made-by-setup -f "$T/home/.ssh/ephem_addons_deploy" >/dev/null
        printf '\nHost github-ephem-addons\n    HostName github.com\n    User git\n    IdentityFile %s\n    IdentitiesOnly yes\n' \
            "$T/home/.ssh/ephem_addons_deploy" > "$T/home/.ssh/config"
    fi
    git_origin "file://$T/origin.git"
    echo running > "$FAKE/state"
}
git_origin() {  # where git finds the repository the script asks for
    rm -f "$T/home/.gitconfig"
    HOME="$T/home" git config --global "url.$1.insteadOf" "git@github-ephem-addons:$CORE_REPO.git"
}
github_says() { printf '%s\n' "$1" > "$FAKE/ssh.answer"; }
ACCEPTED="Hi $CORE_REPO! You've successfully authenticated, but GitHub does not provide shell access."
UNKNOWN="git@github.com: Permission denied (publickey)."
NO_NETWORK="ssh: connect to host github.com port 22: Connection timed out"

run() {  # run [DIR-TO-RUN-FROM] → OUT, RC
    OUT="$(cd "${1:-$T/co}" && HOME="$T/home" PATH="$BIN:$PATH" NO_COLOR=1 bash "$T/co/scripts/clone-addons.sh" 2>&1 </dev/null)"
    RC=$?
}
CORE="$T/co/addons/$CORE_NAME"
restarts()  { local n; n=$(grep -c ' restart odoo$' "$FAKE/docker.log" 2>/dev/null); echo "${n:-0}"; }
leftovers() { find "$T/co/addons" -maxdepth 1 -name '.*download*' | grep -c . || true; }
empty()     { [ -d "$1" ] && [ -z "$(ls -A "$1")" ]; }

echo "Before the key has access"
fresh server; github_says "$UNKNOWN"; run
check "stops with exit 1"                         '[ "$RC" -eq 1 ]'
check "says it is not there yet, in plain words"  'grep -q "Not yet: GitHub does not know this key" <<< "$OUT"'
check "shows the key to send"                     'grep -qF "$(cat "$T/home/.ssh/ephem_addons_deploy.pub")" <<< "$OUT"'
check "says what to run afterwards"               'grep -q "bash scripts/clone-addons.sh" <<< "$OUT"'
check "the clone folder is still there, empty"    'empty "$CORE"'
check "Odoo is not restarted"                     '[ "$(restarts)" -eq 0 ]'
check "asks GitHub with the deploy key's alias, never prompting" \
      'grep -q "BatchMode=yes" "$FAKE/ssh.log" && grep -q "git@github-ephem-addons" "$FAKE/ssh.log"'

fresh server nokey; github_says "$UNKNOWN"; run
check "with no key yet: makes one and shows it"   '[ "$RC" -eq 1 ] && [ -f "$T/home/.ssh/ephem_addons_deploy" ] && grep -qF "$(cat "$T/home/.ssh/ephem_addons_deploy.pub")" <<< "$OUT"'
check "and gives it its ssh alias"                'grep -q "^Host github-ephem-addons$" "$T/home/.ssh/config"'

fresh server; github_says "$NO_NETWORK"; run
check "no network: exit 1, says GitHub could not be reached" '[ "$RC" -eq 1 ] && grep -q "GitHub could not be reached" <<< "$OUT"'
check "no network: does not ask to send the key again"       '! grep -q "ACTION REQUIRED" <<< "$OUT"'
check "no network: folder untouched"                          'empty "$CORE"'

fresh server; rm -f "$T/home/.ssh/known_hosts"; github_says "$ACCEPTED"; run
check "GitHub's host key not verified: stops before the key is used" \
      '[ "$RC" -eq 1 ] && grep -q "host key could not be verified" <<< "$OUT" && [ ! -s "$FAKE/ssh.log" ] && empty "$CORE"'

echo; echo "The key has access"
fresh server; github_says "$ACCEPTED"; run
check "exit 0"                                    '[ "$RC" -eq 0 ]'
check "the modules are in addons/$CORE_NAME, a git clone on $CORE_BRANCH" \
      '[ -d "$CORE/.git" ] && [ -f "$CORE/eoc_base/__manifest__.py" ] && [ "$(git -C "$CORE" branch --show-current)" = "$CORE_BRANCH" ]'
check "a shallow clone, as setup makes it"        '[ "$(git -C "$CORE" rev-list --count HEAD)" -eq 1 ] && [ -f "$CORE/.git/shallow" ]'
check "origin is the deploy key's address, so later updates use the key" \
      '[ "$(HOME="$T/home" git -C "$CORE" config remote.origin.url)" = "git@github-ephem-addons:$CORE_REPO.git" ]'
check "odoo.conf lists the clone, other lines kept" \
      'grep -q "^addons_path = /mnt/extra-addons/$CORE_NAME," "$T/co/odoo.conf" && grep -q "^workers = 2$" "$T/co/odoo.conf"'
check "Odoo restarted once"                       '[ "$(restarts)" -eq 1 ]'
check "waits until Odoo answers"                  'grep -q " exec -T odoo " "$FAKE/docker.log" && grep -q "Odoo restarted and answering" <<< "$OUT"'
check "nothing left over from the download"       '[ "$(leftovers)" -eq 0 ]'
check "asks nothing (stdin closed, no hang)"      'grep -q "The ePHEM modules are ready" <<< "$OUT"'

rm -f "$FAKE/docker.log"; run
check "a second run: says they are there, exit 0, no restart" \
      '[ "$RC" -eq 0 ] && grep -q "already has the ePHEM modules (1 module(s)" <<< "$OUT" && [ "$(restarts)" -eq 0 ]'

fresh server; github_says "$ACCEPTED"; echo exited > "$FAKE/state"; run
check "Odoo stopped: modules downloaded, Odoo left stopped" \
      '[ "$RC" -eq 0 ] && [ -d "$CORE/.git" ] && [ "$(restarts)" -eq 0 ] && grep -q "Odoo is stopped" <<< "$OUT"'

fresh server; github_says "$ACCEPTED"; rm -f "$FAKE/state"; run
check "no Odoo container: modules downloaded, points at setup" \
      '[ "$RC" -eq 0 ] && [ -d "$CORE/.git" ] && [ "$(restarts)" -eq 0 ] && grep -q "bash setup.sh starts ePHEM" <<< "$OUT"'

fresh demo; github_says "$ACCEPTED"; run
check "demo mode: the same"                       '[ "$RC" -eq 0 ] && [ -d "$CORE/.git" ] && [ "$(restarts)" -eq 1 ]'

fresh server; github_says "$ACCEPTED"; rmdir "$CORE"; run "$T"
check "run from another folder, clone folder missing: works" '[ "$RC" -eq 0 ] && [ -d "$CORE/.git" ]'

echo; echo "When it must not touch anything"
fresh server; github_says "$ACCEPTED"; git_origin "file://$T/no-such-repo.git"; run
check "download fails: exit 1, says the key is fine" '[ "$RC" -eq 1 ] && grep -q "The key is fine" <<< "$OUT"'
check "download fails: folder as it was, nothing left over, no restart" \
      'empty "$CORE" && [ "$(leftovers)" -eq 0 ] && [ "$(restarts)" -eq 0 ]'

fresh server; github_says "$ACCEPTED"; echo mine > "$CORE/notes.txt"; run
check "folder with someone's files in it: refused, files kept" \
      '[ "$RC" -eq 1 ] && [ "$(cat "$CORE/notes.txt")" = mine ] && [ ! -s "$FAKE/ssh.log" ]'

fresh dev; github_says "$ACCEPTED"; run
check "developer mode: refused (own GitHub key there)" '[ "$RC" -eq 1 ] && empty "$CORE" && grep -q "developer" <<< "$OUT"'

fresh server; github_says "$ACCEPTED"; rm -f "$T/co/.env"; run
check "no .env: sends to setup"                   '[ "$RC" -eq 1 ] && grep -q "bash setup.sh" <<< "$OUT" && empty "$CORE"'

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
