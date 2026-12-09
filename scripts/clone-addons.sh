#!/bin/bash
# ──────────────────────────────────────────────
# ePHEM: download the ePHEM modules once the deploy key has access
#
# For a server or demo install that setup.sh started without the modules:
# the deploy key of this machine had no access to the ePHEM repository yet,
# and setup showed the key to send to the ePHEM team. When they have added
# it, this is the one command to run. It asks nothing:
#
#   bash scripts/clone-addons.sh
#
# It checks that GitHub accepts the key, downloads the modules into
# addons/<ePHEM clone> and restarts Odoo so that it sees them. While the key
# has no access it changes nothing and shows the key again. (bash setup.sh
# does the same download, after all of its questions.)
#
# Later updates of the modules are bash manage.sh, as on every install.
# Exit 0 = the modules are there, 1 = not yet, or an error said above.
# ──────────────────────────────────────────────
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$SCRIPT_DIR"
# shellcheck source=stack-lib.sh
source "$SCRIPT_DIR/scripts/stack-lib.sh"
stack_init || true

ok()   { echo -e "${GREEN}✓${NC} $1"; }
warn() { echo -e "${YELLOW}!${NC} $1"; }
fail() { echo -e "${RED}✗${NC} $1"; shift; for line in "$@"; do echo "  $line"; done; exit 1; }

if [ ! -f .env ]; then
    fail "ePHEM is not set up in this folder yet." "Run: bash setup.sh"
fi
case "$EPHEM_MODE" in
    server|demo) ;;
    *) fail "This checkout is in $(ephem_mode_label) mode: its modules are cloned with your own GitHub key." \
            "bash setup.sh does that; bash manage.sh updates them." ;;
esac

TARGET="$CORE_DIR"                       # addons/$CORE_NAME
SHOWN="$ADDONS_NAME/$CORE_NAME"
KEY="$(deploy_key_for "$CORE_NAME")"
ALIAS="$(deploy_alias_for "$CORE_NAME")"

if [ -d "$TARGET/.git" ]; then
    ok "$SHOWN already has the ePHEM modules ($(src_module_count "$TARGET") module(s), branch $(src_branch "$TARGET"))."
    echo "  Updates: bash manage.sh"
    exit 0
fi
# setup leaves an empty folder there so that the mount exists. Anything else
# in it is not ours to delete.
if [ -d "$TARGET" ] && [ -n "$(ls -A "$TARGET" 2>/dev/null)" ]; then
    fail "$SHOWN holds files but is not a git clone: left as it is." \
         "Move that folder away, then run this again."
fi

# The key and its ssh alias, made now when setup has not made them yet (then
# the answer below is "no access yet", with the key to send). The alias is
# pointed at the way to GitHub that answers from here: port 22, or GitHub's
# port 443 where a firewall lets nothing out on 22. GitHub's host keys are
# accepted on either way only when they match its published fingerprints.
ensure_deploy_key "$CORE_NAME" github.com
if [ -z "$DEPLOY_ROUTE" ]; then
    fail "GitHub does not answer from this server: not on port 22 (github.com), not on port 443 (ssh.github.com). Nothing was changed." \
         "The modules are downloaded over one of the two: have one opened, outgoing, then run this again."
fi
# shellcheck disable=SC2086  # two words on purpose: name and port
if ! known_host_add $DEPLOY_ROUTE; then
    fail "GitHub's SSH host key could not be verified; not trusting it." \
         "Check the network (and that nothing sits between this server and GitHub), then run this again."
fi

echo "Asking GitHub whether this machine's deploy key has access..."
SSH_OUTPUT="$(ssh -o BatchMode=yes -o ConnectTimeout=15 -T "git@$ALIAS" 2>&1 </dev/null || true)"
if ! printf '%s' "$SSH_OUTPUT" | grep -qi "successfully authenticated"; then
    if printf '%s' "$SSH_OUTPUT" | grep -qi "permission denied"; then
        warn "Not yet: GitHub does not know this key. Nothing was changed."
        print_deploy_key_notice "$CORE_NAME" "$KEY.pub" "$CORE_REPO"
        echo "  When the ePHEM team confirms that the key has been added, run this again:"
        echo "    bash scripts/clone-addons.sh"
        echo ""
        exit 1
    fi
    fail "GitHub could not be reached, so the key could not be tested. Nothing was changed." \
         "ssh said: $(printf '%s' "$SSH_OUTPUT" | tail -1)" \
         "Check the network (port 22 to github.com, or port 443 to ssh.github.com), then run this again."
fi
ok "Access granted"

# Downloaded next to its place and moved in when complete: a download that
# stops halfway leaves the folder as it was.
PART="$ADDONS_DIR/.$CORE_NAME.download.$$"
trap 'rm -rf "$PART"' EXIT
mkdir -p "$ADDONS_DIR"
echo "Downloading the ePHEM modules (branch $CORE_BRANCH)..."
echo ""
if ! GIT_SSH_COMMAND="ssh -o ConnectTimeout=30" GIT_TERMINAL_PROMPT=0 \
     git clone "$(git_url_ssh "$ALIAS" "$CORE_REPO")" --depth 1 --branch "$CORE_BRANCH" \
         --single-branch "$PART" --progress; then
    echo ""
    fail "The download stopped, although GitHub accepted the deploy key. Nothing was changed." \
         "The key is fine (no need to send it again): the problem is on this machine, and git" \
         "says what it is just above. The usual causes: a full disk, the network dropping out," \
         "or a folder that refuses file permissions (a Windows drive, a synced or network folder)."
fi
echo ""
if [ -d "$TARGET" ]; then rmdir "$TARGET"; fi
mv "$PART" "$TARGET"
ok "ePHEM modules downloaded into $SHOWN ($(src_module_count "$TARGET") module(s), branch $(src_branch "$TARGET"))"

# odoo.conf lists the folder already (setup writes it while it is still
# empty); written again so that it matches what is on disk whatever happened
# in between.
if [ -f "$ODOO_CONF" ]; then
    odoo_conf_set_addons_path "$ODOO_CONF" "$ADDONS_DIR"
else
    warn "$(basename "$ODOO_CONF") not found: bash setup.sh writes it."
fi

# Odoo reads the list of modules when it starts.
case "$(svc_state "$ODOO_SVC")" in
    running)
        BEFORE="$(odoo_cid)"
        if svc_restart "$ODOO_SVC"; then
            printf "  Waiting for Odoo to accept requests"
            WAITED=0
            until compose exec -T "$ODOO_SVC" python3 -c \
                    "import socket,sys; s=socket.socket(); s.settimeout(2); sys.exit(s.connect_ex(('127.0.0.1',8069)))" \
                    </dev/null >/dev/null 2>&1; do
                if [ "$WAITED" -ge 90 ]; then break; fi
                printf "."; sleep 2; WAITED=$((WAITED + 2))
            done
            echo ""
            if [ "$WAITED" -ge 90 ]; then
                warn "Odoo is still not answering after 90 seconds: bash manage.sh shows its state and its log."
            else
                ok "Odoo restarted and answering"
            fi
            nginx_follow_odoo "$BEFORE"
        else
            warn "Odoo could not be restarted: bash manage.sh shows its state. The modules are in place."
        fi
        ;;
    stopped)
        warn "Odoo is stopped: it will see the modules when it starts (bash manage.sh)."
        ;;
    *)
        warn "Odoo has no container yet: bash setup.sh starts ePHEM, with the modules now."
        ;;
esac

echo ""
echo "The ePHEM modules are ready."
echo "  • A database you already made has standard Odoo only. To see the ePHEM"
echo "    modules in it: open it, turn on developer mode, then Apps → Update Apps List."
echo "  • A new database sees them from the start (bash manage.sh → Databases and backups)."
echo "  • Later updates of the modules: bash manage.sh"
