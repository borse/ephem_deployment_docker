#!/bin/bash
# ──────────────────────────────────────────────
# ePHEM: clone-addons.sh check (developer machine, not the server)
#
# Runs scripts/clone-addons.sh in a throwaway copy of this checkout, with a
# home folder of its own, against stand-ins: an `ssh` that answers what GitHub
# answers (key accepted, key unknown, no network), an `ssh-keyscan` that
# answers per host and port with the host key it is told to (GitHub's own, an
# impostor's, or nothing for a closed port), a local git repository in place
# of the ePHEM one, and a `docker` that only records what it is asked.
# Nothing here reaches GitHub or Docker, and nothing on this machine changes.
#
# Checks what the command promises: it changes nothing until GitHub accepts
# the key, a download that stops leaves the folder as it was, the modules end
# up in addons/<clone> with odoo.conf pointing at them, and Odoo is restarted
# once, only when it is running. And the way to GitHub: where port 22 is
# closed, the deploy key's alias goes through GitHub's port 443, with the
# host keys held to GitHub's published fingerprints on either way.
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
# ssh-keyscan: FAKE/net says what answers, one "HOST PORT KEYFILE" a line. A
# host and port not listed is a closed port: no output, as the real one.
cat > "$BIN/ssh-keyscan" <<EOF
#!/bin/bash
port=22; host=""
while [ \$# -gt 0 ]; do
    case "\$1" in
        -p) port="\$2"; shift 2 ;;
        -T|-t) shift 2 ;;
        *) host="\$1"; shift ;;
    esac
done
echo "\$host \$port" >> "$FAKE/keyscan.log"
while read -r h p keyfile; do
    [ "\$h \$p" = "\$host \$port" ] || continue
    name="\$host"; [ "\$port" = 22 ] || name="[\$host]:\$port"
    echo "\$name \$(cat "\$keyfile")"
done < "$FAKE/net" 2>/dev/null
exit 0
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
    network "github.com 22 $GITHUB_KEY" "ssh.github.com 443 $GITHUB_KEY"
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
# What answers on the network: network "HOST PORT KEYFILE"... (none: nothing does)
network() { : > "$FAKE/net"; local l; for l in "$@"; do echo "$l" >> "$FAKE/net"; done; }
# GitHub's ed25519 host key (public; its fingerprint is the first one in
# scripts/ssh-hostkeys-lib.sh), and the key of a machine that poses as GitHub.
GITHUB_KEY="$FAKE/github.key"; IMPOSTOR_KEY="$FAKE/impostor.key"
echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl" > "$GITHUB_KEY"
ssh-keygen -q -t ed25519 -N "" -f "$FAKE/impostor" >/dev/null && cut -d' ' -f1,2 "$FAKE/impostor.pub" > "$IMPOSTOR_KEY"
alias_line() { awk -v a=github-ephem-addons -v k="$1" '$1 == "Host" { inb = ($2 == a) } inb && $1 == k { print $2 }' "$T/home/.ssh/config"; }
probed()     { tr '\n' ',' < "$FAKE/keyscan.log" 2>/dev/null; }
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

fresh server; rm -f "$T/home/.ssh/known_hosts"; github_says "$ACCEPTED"
network "github.com 22 $IMPOSTOR_KEY" "ssh.github.com 443 $IMPOSTOR_KEY"; run
check "a machine posing as GitHub (not its published host key): stops before the key is used" \
      '[ "$RC" -eq 1 ] && grep -q "host key could not be verified" <<< "$OUT" && [ ! -s "$FAKE/ssh.log" ] && empty "$CORE"'
check "and its key is not written into known_hosts" '! grep -q . "$T/home/.ssh/known_hosts" 2>/dev/null'

fresh server; rm -f "$T/home/.ssh/known_hosts"; github_says "$ACCEPTED"; run
check "GitHub's own host key, not trusted yet: verified, written, and the download goes on" \
      '[ "$RC" -eq 0 ] && grep -q "^github.com ssh-ed25519 " "$T/home/.ssh/known_hosts" && [ -d "$CORE/.git" ]'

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

echo; echo "Port 22 closed: GitHub's port 443"
fresh server; github_says "$ACCEPTED"; network "ssh.github.com 443 $GITHUB_KEY"
printf 'Host other\n    HostName example.org\n    Port 2222\n' > "$T/home/.ssh/config.head"
cat "$T/home/.ssh/config" >> "$T/home/.ssh/config.head"; printf '\nHost last\n    HostName example.net\n' >> "$T/home/.ssh/config.head"
mv "$T/home/.ssh/config.head" "$T/home/.ssh/config"; run
check "the modules are downloaded all the same"   '[ "$RC" -eq 0 ] && [ -d "$CORE/.git" ]'
check "the alias goes to ssh.github.com, port 443" '[ "$(alias_line HostName)" = ssh.github.com ] && [ "$(alias_line Port)" = 443 ]'
check "and keeps its key and its other lines"     '[ "$(alias_line IdentityFile)" = "$T/home/.ssh/ephem_addons_deploy" ] && [ "$(alias_line IdentitiesOnly)" = yes ] && [ "$(alias_line User)" = git ]'
check "the rest of ~/.ssh/config is as it was"    'grep -A2 "^Host other$" "$T/home/.ssh/config" | grep -q "Port 2222" && grep -A1 "^Host last$" "$T/home/.ssh/config" | grep -q "HostName example.net" && [ "$(grep -c "^Host " "$T/home/.ssh/config")" -eq 3 ]'
check "GitHub's key is trusted for that way, as ssh looks it up" 'grep -q "^\[ssh.github.com\]:443 ssh-ed25519 " "$T/home/.ssh/known_hosts"'
check "says which way it goes"                    'grep -q "goes through port 443 (ssh.github.com)" <<< "$OUT"'
check "origin still names the alias, so updates follow" '[ "$(HOME="$T/home" git -C "$CORE" config remote.origin.url)" = "git@github-ephem-addons:$CORE_REPO.git" ]'

fresh server nokey; github_says "$UNKNOWN"; network "ssh.github.com 443 $GITHUB_KEY"; run
check "no key yet: the alias made now goes through port 443 from the start" \
      '[ "$RC" -eq 1 ] && [ "$(alias_line HostName)" = ssh.github.com ] && [ "$(alias_line Port)" = 443 ] && grep -q "Not yet: GitHub does not know this key" <<< "$OUT"'

fresh server; github_says "$ACCEPTED"; network "ssh.github.com 443 $IMPOSTOR_KEY"; run
check "port 443 answered by a machine posing as GitHub: refused, the alias not changed" \
      '[ "$RC" -eq 1 ] && grep -q "host key could not be verified" <<< "$OUT" && [ "$(alias_line HostName)" = github.com ] && [ -z "$(alias_line Port)" ] && [ ! -s "$FAKE/ssh.log" ] && empty "$CORE"'

fresh server; github_says "$ACCEPTED"; network; run
check "neither port answers: exit 1, names both, nothing touched" \
      '[ "$RC" -eq 1 ] && grep -q "not on port 22 (github.com), not on port 443 (ssh.github.com)" <<< "$OUT" && [ ! -s "$FAKE/ssh.log" ] && empty "$CORE" && [ "$(alias_line HostName)" = github.com ]'

fresh server; github_says "$ACCEPTED"; network "ssh.github.com 443 $GITHUB_KEY"; run
rm -rf "$CORE"; mkdir -p "$CORE"; rm -f "$FAKE/keyscan.log"; network "github.com 22 $GITHUB_KEY" "ssh.github.com 443 $GITHUB_KEY"; run
check "already on port 443 and it answers: stays there, port 22 is not even tried" \
      '[ "$RC" -eq 0 ] && [ "$(alias_line Port)" = 443 ] && [ "$(probed)" = "ssh.github.com 443," ]'
rm -rf "$CORE"; mkdir -p "$CORE"; network "github.com 22 $GITHUB_KEY"; run
check "port 443 closed later, port 22 open: back to github.com, no Port line left" \
      '[ "$RC" -eq 0 ] && [ "$(alias_line HostName)" = github.com ] && [ -z "$(alias_line Port)" ] && grep -q "answers on port 22 again" <<< "$OUT"'

echo; echo "An origin that stopped answering (setup's update check, the menu's fetch)"
# deploy_route_repair, as setup.sh and manage.sh call it: with the clone folder.
repair() {  # repair → RC (0 = the alias was switched)
    OUT="$(HOME="$T/home" PATH="$BIN:$PATH" NO_COLOR=1 EPHEM_ROOT="$T/co" bash -c \
        "source '$T/co/scripts/stack-lib.sh' 2>/dev/null; deploy_route_repair '$CORE'" 2>&1 </dev/null)"; RC=$?
}
fresh server; github_says "$ACCEPTED"; run
network "ssh.github.com 443 $GITHUB_KEY"; repair
check "port 22 closed since the clone: the alias is switched to port 443" \
      '[ "$RC" -eq 0 ] && [ "$(alias_line HostName)" = ssh.github.com ] && [ "$(alias_line Port)" = 443 ] && grep -q "^\[ssh.github.com\]:443 " "$T/home/.ssh/known_hosts"'
rm -f "$FAKE/keyscan.log"; repair
check "asked again while that way answers: nothing switched, and the other way is not even tried" \
      '[ "$RC" -ne 0 ] && [ "$(alias_line Port)" = 443 ] && [ "$(probed)" = "ssh.github.com 443," ]'
network "github.com 22 $GITHUB_KEY"; repair
check "port 443 closed later, port 22 open: switched back to github.com" \
      '[ "$RC" -eq 0 ] && [ "$(alias_line HostName)" = github.com ] && [ -z "$(alias_line Port)" ]'
network; repair
check "neither way answers: nothing switched" '[ "$RC" -ne 0 ] && [ "$(alias_line HostName)" = github.com ] && [ -z "$(alias_line Port)" ]'
network "ssh.github.com 443 $GITHUB_KEY"; repair
network "github.com 22 $GITHUB_KEY" "ssh.github.com 443 $GITHUB_KEY"
HOME="$T/home" git -C "$CORE" remote set-url origin "https://github.com/$CORE_REPO.git"; repair
check "an origin that is not an alias of ours (https): left alone" '[ "$RC" -ne 0 ] && [ "$(alias_line Port)" = 443 ]'

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
