#!/bin/bash
# ──────────────────────────────────────────────
# ePHEM: sign-in to the databases, checks (developer machine, not the server)
#
# A database restored from a developer's machine, or made by hand, still has
# the login it started with: admin, password admin. The Security check and
# the restore look for such logins, and the check also says whether there is
# a rule for new passwords and whether the administrators use a second
# factor. Three parts, in throwaway containers on a network of their own;
# nothing of a running stack is touched.
#
#  1. scripts/weak-logins.py alone, on stored passwords made here: which
#     logins it finds open and which not, what it does with a password that
#     is not a hash, with a scheme it cannot read, with nothing at all.
#
#  2. The functions of scripts/stack-lib.sh against a real Odoo database made
#     by the app image, on a real PostgreSQL: the logins found open (and that
#     Odoo itself agrees), with Odoo running and with Odoo stopped; the lines
#     about the password rule and the second factor for each state of the
#     settings; new random passwords set through the Odoo shell, also for a
#     login with quotes in it.
#
#  3. The screens of old_manage.sh: what a restore says and asks, that "no"
#     changes nothing, that a developer machine is left alone, and the part
#     of the Security check.
#
# Needs: docker, python3; images borrs/ephem (the app image) and
# postgres:16-alpine (pulled if missing).
# Usage: bash scripts/test-signin.sh          (about three minutes)
#        EPHEM_TEST_IMAGE=borrs/ephem:1.0.6 bash scripts/test-signin.sh
# ──────────────────────────────────────────────
set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
IMAGE="${EPHEM_TEST_IMAGE:-borrs/ephem:latest}"
NET=ephem-signin-test
PG=ephem-signin-test-pg
PW=test_only_0123456789abcdef
DB=signin_t

T="$(mktemp -d)"
cleanup() {
    docker rm -f -v "$PG" >/dev/null 2>&1
    docker network rm "$NET" >/dev/null 2>&1
    rm -rf "$T"
}
trap cleanup EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  \033[0;32m✓\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[0;31m✗\033[0m %s\n' "$1"; }
has() { grep -qF -- "$2" <<< "$1"; }
is()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got: $(printf '%s' "$2" | head -c 200))"; fi; }
yes() { if has "$2" "$3"; then ok "$1"; else bad "$1 (not in: $(printf '%s' "$2" | head -c 300))"; fi; }
no()  { if has "$2" "$3"; then bad "$1 (found: $3)"; else ok "$1"; fi; }
TAB=$'\t'

# ── 1. The file that tries the passwords ──────
echo "1. scripts/weak-logins.py on stored passwords made here"

# A stored password the way Odoo keeps one (passlib's pbkdf2-sha512).
mkhash() {  # mkhash PASSWORD [ROUNDS]
    python3 -I -c '
import base64, hashlib, os, sys
pw, rounds = sys.argv[1], int(sys.argv[2])
salt = os.urandom(16)
ab = lambda b: base64.b64encode(b).decode().rstrip("=").replace("+", ".")
print("$pbkdf2-sha512$%d$%s$%s" % (rounds, ab(salt), ab(hashlib.pbkdf2_hmac("sha512", pw.encode(), salt, rounds, 64))))' "$1" "${2:-1000}"
}
row() { printf '%s\037%s\037%s\037%s\n' "$1" "$2" "$3" "$4"; }   # login, t|f, users in all, stored
ask() { python3 -I "$REPO/scripts/weak-logins.py"; }

out="$( {
    row admin t 9 "$(mkhash admin)"
    row clerk f 9 "$(mkhash clerk)"
    row nurse f 9 "$(mkhash 'a-long-one-nobody-guesses-41')"
    row boss  t 9 "$(mkhash odoo)"
    row aide  f 9 "$(mkhash odoo)"
    row guest f 9 "$(mkhash admin)"
    row "o'brien \"x\"" f 9 "$(mkhash "o'brien \"x\"")"
    row real  t 9 "$(mkhash admin 600000)"
    row early t 9 "$(mkhash changeme 25000)"
} | ask)"
yes "admin with the password admin is found, and marked an administrator" "$out" "open${TAB}admin${TAB}admin${TAB}t"
yes "a user whose password is the login is found"                  "$out" "open${TAB}clerk${TAB}clerk${TAB}f"
no  "a user with a password of their own is not"                   "$out" "open${TAB}nurse"
yes "an administrator with one of the first passwords anybody tries is found" "$out" "open${TAB}boss${TAB}odoo${TAB}t"
no  "the longer list is tried on administrators only"              "$out" "open${TAB}aide"
yes "any user with the password admin is found"                    "$out" "open${TAB}guest${TAB}admin${TAB}f"
yes "a login with quotes and spaces in it is read whole"           "$out" "open${TAB}o'brien \"x\"${TAB}o'brien \"x\"${TAB}f"
yes "a password stored with Odoo's 600 000 rounds is worked out"   "$out" "open${TAB}real${TAB}admin${TAB}t"
yes "and one stored with the fewer rounds of an older version"     "$out" "open${TAB}early${TAB}changeme${TAB}t"
yes "the last line counts the users tried and the users there are" "$out" "tested${TAB}9${TAB}9${TAB}0"

out="$( { row admin t 250 admin; row nurse f 250 'S3cret-and-long'; } | ask)"
yes "a password that is not a hash is taken as the password itself" "$out" "open${TAB}admin${TAB}admin${TAB}t"
no  "and compared, not found by chance"                             "$out" "open${TAB}nurse"
yes "the number of users in all is passed on when more exist than were tried" "$out" "tested${TAB}2${TAB}250${TAB}0"

out="$( { row old1 f 3 '$6$rounds=5000$abc$def'; row old2 t 3 '$pbkdf2-sha512$notanumber$x$y'; row fine f 3 "$(mkhash fine)"; } | ask)"
yes "a scheme it cannot read is counted, not guessed at" "$out" "tested${TAB}1${TAB}3${TAB}2"
no  "and such a login is not called open"                "$out" "open${TAB}old"
is  "no user at all: one line, nothing tried" "$(printf '' | ask)" "tested${TAB}0${TAB}0${TAB}0"
is  "lines that are not users are skipped" "$(printf 'something else\n\nadmin\037t\n' | ask)" "tested${TAB}0${TAB}0${TAB}0"

# ── 2. A real Odoo database ───────────────────
echo ""
echo "2. A real Odoo database on a real PostgreSQL"
docker image inspect "$IMAGE" >/dev/null 2>&1 || docker pull -q "$IMAGE" >/dev/null 2>&1
docker image inspect postgres:16-alpine >/dev/null 2>&1 || docker pull -q postgres:16-alpine >/dev/null 2>&1
docker rm -f -v "$PG" >/dev/null 2>&1; docker network rm "$NET" >/dev/null 2>&1
docker network create "$NET" >/dev/null 2>&1 || { bad "could not create the test network"; exit 1; }
docker run -d --name "$PG" --network "$NET" -e POSTGRES_PASSWORD="$PW" postgres:16-alpine >/dev/null
for _ in $(seq 1 40); do
    docker exec "$PG" psql -U postgres -qAtc 'select 1' >/dev/null 2>&1 && break
    sleep 1
done
docker exec "$PG" psql -U postgres -qc "CREATE ROLE ephem_app LOGIN CREATEDB PASSWORD '$PW'" >/dev/null 2>&1
docker exec "$PG" psql -U postgres -qc "CREATE DATABASE plain_t OWNER ephem_app" >/dev/null 2>&1

app() { docker run --rm -i --network "$NET" -e HOST="$PG" -e PORT=5432 -e USER=ephem_app -e PASSWORD="$PW" "$IMAGE" "$@"; }
oshell() { app odoo shell -d "$DB" --no-http 2>/dev/null; }
sql() { docker exec "$PG" psql -U ephem_app -d "$DB" -qAtc "$1" 2>&1; }

# Made the way a database is made by hand: admin keeps the password admin.
app odoo -d "$DB" -i base --without-demo=all --stop-after-init </dev/null >"$T/create.log" 2>&1
if [ "$(sql "SELECT count(*) FROM ir_module_module WHERE state = 'installed'")" -gt 0 ] 2>/dev/null; then
    ok "an Odoo database made by the app image, as by hand"
else
    bad "could not make an Odoo database"; tail -5 "$T/create.log" | sed 's/^/       /'
    echo ""; echo "$PASS passed, $FAIL failed"; exit 1
fi
made="$(oshell <<'PY'
G = env.ref('base.group_system').id
P = env.ref('base.group_portal').id
U = env['res.users'].with_context(no_reset_password=True)
U.create({'name': 'Second', 'login': 'second', 'password': 'odoo', 'groups_id': [(4, G)]})
U.create({'name': 'Clerk', 'login': 'clerk', 'password': 'clerk'})
U.create({'name': 'Nurse', 'login': 'nurse', 'password': 'a-long-one-nobody-guesses-41'})
U.create({'name': 'Brien', 'login': 'o\'brien "x"', 'password': 'o\'brien "x"'})
U.create({'name': 'Visitor', 'login': 'visitor', 'password': 'visitor', 'groups_id': [(6, 0, [P])]})
env.cr.commit()
print('ephem-made')
PY
)"
yes "five more users: an administrator, three who work in it, one portal user" "$made" "ephem-made"

# The functions under test, with the stack stood in for: the database is the
# container above, "the Odoo container" a throwaway one of the app image.
# shellcheck source=stack-lib.sh
source "$REPO/scripts/stack-lib.sh"
# shellcheck disable=SC2034  # these are read by the functions loaded from the two files
{ RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
  DB_USER=ephem_app; ODOO_SVC=odoo; }
STATE=running
db_external() { return 1; }
db_exec() { docker exec -i "$PG" "$@"; }
# shellcheck disable=SC2329  # called by the functions loaded from old_manage.sh
db_state() { echo running; }
svc_state() { echo "$STATE"; }
compose() {
    case "$1" in
        exec)   # compose exec -T odoo python3 -I -c CODE
            echo exec >> "$T/compose.log"
            shift 3
            docker run --rm -i --network none --entrypoint "$1" "$IMAGE" "${@:2}" ;;
        run)
            if [ "$5" = --entrypoint ]; then   # compose run --rm -T --no-deps --entrypoint python3 odoo -I -c CODE
                echo run-python >> "$T/compose.log"
                docker run --rm -i --network none --entrypoint "$6" "$IMAGE" "${@:8}"
            else                               # compose run --rm -T --no-deps odoo odoo shell -d DB --no-http
                echo run-shell >> "$T/compose.log"
                app "${@:6}"
            fi ;;
    esac
}
plain() { sed 's/\x1b\[[0-9;]*m//g'; }

if db_is_odoo "$DB"; then ok "db_is_odoo: yes for the Odoo database"; else bad "db_is_odoo says no for the Odoo database"; fi
if db_is_odoo plain_t; then bad "db_is_odoo says yes for an empty database"; else ok "db_is_odoo: no for a database that is not Odoo's"; fi

: > "$T/compose.log"
out="$(db_weak_logins "$DB")"; rc=$?
is  "db_weak_logins answers" "$rc" 0
yes "admin with the password admin is found in the real database" "$out" "open${TAB}admin${TAB}admin${TAB}t"
yes "the second administrator with the password odoo"            "$out" "open${TAB}second${TAB}odoo${TAB}t"
yes "the user whose password is the login"                       "$out" "open${TAB}clerk${TAB}clerk${TAB}f"
yes "the login with quotes in it"                                "$out" "open${TAB}o'brien \"x\"${TAB}o'brien \"x\"${TAB}f"
no  "not the user with a password of their own"                  "$out" "open${TAB}nurse"
no  "a portal user is not tried"                                 "$out" "visitor"
yes "five users tried of five"                                   "$out" "tested${TAB}5${TAB}5${TAB}0"
is  "asked in the running Odoo container" "$(cat "$T/compose.log")" "exec"

# Odoo's own word on the same four and on the one that must stay closed.
cred="$(oshell <<'PY'
from odoo.exceptions import AccessDenied
def opens(login, pw):
    u = env['res.users'].search([('login', '=', login)])
    try:
        u.with_user(u)._check_credentials({'type': 'password', 'login': login, 'password': pw}, {'interactive': False})
        return 'yes'
    except AccessDenied:
        return 'no'
print('ephem-cred', opens('admin', 'admin'), opens('second', 'odoo'), opens('clerk', 'clerk'), opens('o\'brien "x"', 'o\'brien "x"'), opens('nurse', 'nurse'), opens('nurse', 'admin'))
PY
)"
yes "Odoo itself agrees: the four open, the fifth does not" "$cred" "ephem-cred yes yes yes yes no no"

STATE=stopped; : > "$T/compose.log"
out2="$(db_weak_logins "$DB")"
is "with Odoo stopped the answer is the same" "$out2" "$out"
is "and comes from a throwaway container of the image" "$(cat "$T/compose.log")" "run-python"
STATE=running

out="$(WEAK_LOGIN_MAX=2 db_signin_logins "$DB")"
yes "with more users than are tried, the line says how many were" "$out" "(the first 2 of 5 were tried, administrators first)"
yes "and the administrators were the ones tried: admin"  "$out" "open${TAB}admin${TAB}"
yes "and second"                                         "$out" "open${TAB}second${TAB}"
no  "not a user after them"                              "$out" "open${TAB}clerk"

out="$(db_signin_logins "$DB")"
yes "the line for the check: four logins open" "$out" "bad${TAB}$DB: 4 logins open with a password everybody knows:"
out="$(db_signin_logins no_such_database)"
yes "a database that cannot be asked gets a note, not a verdict" "$out" "note${TAB}no_such_database: the passwords everybody knows could not be tried"
if db_weak_logins no_such_database >/dev/null 2>&1; then bad "db_weak_logins answers 0 for a database that is not there"; else ok "db_weak_logins fails for a database that is not there"; fi

# The password rule and the second factor, for each state of the settings.
out="$(db_signin_rules "$DB")"
yes "no Password Policy module: said, with where to read on" "$out" "warn${TAB}$DB: no rule for new passwords"
yes "two administrators, neither with a second factor: both named" "$out" "warn${TAB}$DB: 2 of 2 administrators sign in with a password alone: admin, second"
sql "UPDATE ir_module_module SET state = 'installed' WHERE name = 'auth_password_policy'" >/dev/null
out="$(db_signin_rules "$DB")"
yes "the module installed and no length set" "$out" "warn${TAB}$DB: a new password may be of any length"
sql "INSERT INTO ir_config_parameter (key, value) VALUES ('auth_password_policy.minlength', '8') ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value" >/dev/null
out="$(db_signin_rules "$DB")"
yes "eight characters are too few" "$out" "warn${TAB}$DB: a new password needs only 8 characters"
sql "UPDATE ir_config_parameter SET value = '12' WHERE key = 'auth_password_policy.minlength'" >/dev/null
out="$(db_signin_rules "$DB")"
yes "twelve are enough" "$out" "ok${TAB}$DB: a new password needs 12 characters or more"
sql "UPDATE res_users SET totp_secret = 'JBSWY3DPEHPK3PXP' WHERE login = 'admin'" >/dev/null
out="$(db_signin_rules "$DB")"
yes "one administrator with a second factor, one without: the one without is named" "$out" "warn${TAB}$DB: 1 of 2 administrators sign in with a password alone: second"
sql "UPDATE res_users SET totp_secret = 'JBSWY3DPEHPK3PXP' WHERE login = 'second'" >/dev/null
out="$(db_signin_rules "$DB")"
yes "both with a second factor" "$out" "ok${TAB}$DB: all 2 administrators sign in with a second factor"
sql "UPDATE res_users SET totp_secret = NULL" >/dev/null
sql "UPDATE ir_module_module SET state = 'installed' WHERE name = 'auth_totp_mail_enforce'" >/dev/null
sql "INSERT INTO ir_config_parameter (key, value) VALUES ('auth_totp.policy', 'employee_required') ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value" >/dev/null
out="$(db_signin_rules "$DB")"
yes "a second factor asked of everybody who works in the application" "$out" "ok${TAB}$DB: every user who works in the application needs a second factor to sign in"
sql "UPDATE ir_config_parameter SET value = 'all_required' WHERE key = 'auth_totp.policy'" >/dev/null
out="$(db_signin_rules "$DB")"
yes "asked of every user" "$out" "ok${TAB}$DB: every user needs a second factor to sign in"
sql "UPDATE ir_module_module SET state = 'uninstalled' WHERE name = 'auth_totp_mail_enforce'" >/dev/null
out="$(db_signin_rules "$DB")"
yes "the setting left behind by a module no longer installed does not count" "$out" "warn${TAB}$DB: 2 of 2 administrators sign in with a password alone"
out="$(db_signin_rules plain_t)"
yes "a database whose settings cannot be read gets a note" "$out" "note${TAB}plain_t: its settings for passwords and two-factor sign-in could not be read"

# ── 3. The screens ────────────────────────────
echo ""
echo "3. What a restore and the Security check say and ask"
# The functions of old_manage.sh, taken from the file as they are.
eval "$(sed -n '/^# ── Sign-in to the databases/,/^menu_security() {/p' "$REPO/old_manage.sh" | sed '$d')"
if declare -f restored_logins_check >/dev/null && declare -f security_signin >/dev/null; then
    ok "the screens are read from old_manage.sh"
else
    bad "old_manage.sh no longer has the sign-in block where this test looks for it"
fi

# shellcheck disable=SC2034  # read by restored_logins_check
EPHEM_MODE=dev
out="$(restored_logins_check "$DB" </dev/null 2>&1 | plain)"
is "on a developer machine a restore says nothing about logins" "$out" ""
# shellcheck disable=SC2034  # read by restored_logins_check
EPHEM_MODE=server
out="$(restored_logins_check plain_t </dev/null 2>&1 | plain)"
is "nor for a database that is not Odoo's" "$out" ""

: > "$T/compose.log"
out="$(restored_logins_check "$DB" <<< "n" 2>&1 | plain)"
yes "after a restore: the open logins are listed" "$out" "✗ $DB: 4 logins open with a password everybody knows:"
yes "admin, with its password and that it is an administrator" "$out" "password: admin (the login itself), an administrator"
yes "the one with another well known password" "$out" "password: odoo, an administrator"
yes "what such a login means is said before the question" "$out" "Anyone who can open the sign-in page of this server can use them."
yes "answered no: left, with where to change them" "$out" "Left as they are. Change them in Odoo"
no  "no Odoo shell was started for a no" "$(cat "$T/compose.log")" "run-shell"
yes "and nothing was changed" "$(db_weak_logins "$DB")" "open${TAB}admin${TAB}admin${TAB}t"

out="$(restored_logins_check "$DB" <<< "" 2>&1 | plain)"
yes "answered with Enter: new passwords, shown once" "$out" "✓ New passwords for '$DB'. Shown here once and kept nowhere:"
newpw() { printf '%s\n' "$out" | awk -v l="$1" '$1 == l && length($NF) == 24 { print $NF }' | tail -n1; }
ADMIN_PW="$(newpw admin)"; CLERK_PW="$(newpw clerk)"
BRIEN_PW="$(printf '%s\n' "$out" | grep -F "o'brien \"x\"" | awk 'length($NF) == 24 { print $NF }' | tail -n1)"
is "a password of 24 characters for admin" "${#ADMIN_PW}" 24
is "one for the login with quotes in it" "${#BRIEN_PW}" 24
if [ -n "$ADMIN_PW" ] && [ "$ADMIN_PW" != "$CLERK_PW" ]; then ok "each login its own"; else bad "two logins were given the same password, or none"; fi
after="$(db_weak_logins "$DB")"
no  "afterwards no login opens with a known password" "$after" "open${TAB}"
yes "and all five were tried again" "$after" "tested${TAB}5${TAB}5${TAB}0"
cred="$(oshell <<PY
from odoo.exceptions import AccessDenied
def opens(login, pw):
    u = env['res.users'].search([('login', '=', login)])
    try:
        u.with_user(u)._check_credentials({'type': 'password', 'login': login, 'password': pw}, {'interactive': False})
        return 'yes'
    except AccessDenied:
        return 'no'
print('ephem-cred', opens('admin', 'admin'), opens('admin', '$ADMIN_PW'), opens('o\'brien "x"', 'o\'brien "x"'), opens('o\'brien "x"', '$BRIEN_PW'), opens('nurse', 'a-long-one-nobody-guesses-41'))
PY
)"
yes "Odoo itself: the old ones refused, the new ones accepted, the user who was fine untouched" "$cred" "ephem-cred no yes no yes yes"

out="$(db_new_passwords "$DB" nobody-by-that-name clerk)"
no  "a login that does not exist is not reported as changed" "$out" "nobody-by-that-name"
yes "the one next to it is" "$out" "clerk${TAB}"
is  "nothing to change: nothing done, no error" "$(db_new_passwords "$DB"; echo "rc=$?")" "rc=0"

# The part of the Security check: every database, and no question when
# nothing is open.
sql "UPDATE res_users SET totp_secret = NULL" >/dev/null
out="$(security_signin <<< "" 2>&1 | plain)"
yes "the check: the database's logins are fine now" "$out" "✓ $DB: none of its 5 users opens with a password everybody knows"
yes "the password rule is on the same screen" "$out" "✓ $DB: a new password needs 12 characters or more"
yes "and the administrators without a second factor" "$out" "! $DB: 2 of 2 administrators sign in with a password alone: admin, second"
yes "a database that is not Odoo's is passed over, by name" "$out" "→ plain_t: not an Odoo database, nothing to ask"
no  "nothing is asked when nothing is open" "$out" "random password"

# One login open again: the check lists it and asks, with no as the answer of
# Enter. (The rule for new passwords is lifted while the weak one is set: it
# refuses it, as it should.)
sql "UPDATE ir_config_parameter SET value = '0' WHERE key = 'auth_password_policy.minlength'" >/dev/null
oshell >/dev/null <<'PY'
env['res.users'].search([('login', '=', 'clerk')]).password = 'clerk'
env.cr.commit()
PY
sql "UPDATE ir_config_parameter SET value = '12' WHERE key = 'auth_password_policy.minlength'" >/dev/null
: > "$T/compose.log"
out="$(security_signin <<< "" 2>&1 | plain)"
yes "the check: one login open, named" "$out" "✗ $DB: 1 login opens with a password everybody knows:"
yes "it asks, and Enter leaves the login as it is" "$out" "Left as they are."
first() { printf '%s\n' "$out" | grep -nF -- "$1" | head -n1 | cut -d: -f1; }
if [ "$(first "Left as they are.")" -lt "$(first "a new password needs")" ] 2>/dev/null; then
    ok "the question comes right under the logins, before the lines about the rules"
else
    bad "the question is not under the logins it is about"
fi
yes "how to turn the second factor on is said in words that fit one administrator or several" "$out" "To turn it on: Preferences (in the menu under the user's name), Account Security, Two-factor authentication"
no  "and starts no Odoo shell" "$(cat "$T/compose.log")" "run-shell"
out="$(security_signin <<< "y" 2>&1 | plain)"
yes "answered yes: a new password for it" "$out" "✓ New passwords for '$DB'."
no  "and the login is closed" "$(db_weak_logins "$DB")" "open${TAB}"

db_state() { echo stopped; }
out="$(security_signin <<< "" 2>&1 | plain)"
yes "with the database stopped the check says so and asks nothing" "$out" "the database is not running: not looked at"

echo ""
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
