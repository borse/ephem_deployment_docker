#!/bin/bash
# ──────────────────────────────────────────────
# ePHEM — Request Access to Custom Addons
#
# This script generates a deploy key for read-only
# access to the private ePHEM addons repository.
#
# Usage: bash scripts/request-addons-access.sh
# ──────────────────────────────────────────────

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

DEPLOY_KEY="$HOME/.ssh/ephem_addons_deploy"
SSH_CONFIG="$HOME/.ssh/config"

echo ""
echo "========================================="
echo "  ePHEM — Request Addons Access"
echo "========================================="
echo ""

# ── Step 1: Check if key already exists ──────
if [ -f "$DEPLOY_KEY" ]; then
    echo -e "${YELLOW}!${NC} A deploy key already exists."
    echo ""
    echo "Your public key:"
    echo ""
    echo -e "${CYAN}$(cat ${DEPLOY_KEY}.pub)${NC}"
    echo ""
    echo "If access is already set up, test with:"
    echo "  ssh -T git@github-ephem-addons"
    echo ""

    read -p "Generate a new key? (y/n) " -n 1 -r
    echo ""
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        exit 0
    fi
fi

# ── Step 2: Ask for identifier ───────────────
echo ""
read -p "Enter your country or server name (e.g. yemen, training-01): " SERVER_NAME
SERVER_NAME="${SERVER_NAME:-unknown}"

# ── Step 3: Generate the key ─────────────────
echo ""
echo "Generating deploy key..."

mkdir -p ~/.ssh
chmod 700 ~/.ssh

# RSA 4096, not Ed25519: the 256-bit curves are the ones the advisories of
# December 2026 ask to leave (HARDENING.md, section 5f).
ssh-keygen -t rsa -b 4096 -f "$DEPLOY_KEY" -C "ephem-addons-${SERVER_NAME}" -N "" -q

chmod 600 "$DEPLOY_KEY"
chmod 644 "${DEPLOY_KEY}.pub"

echo -e "${GREEN}✓${NC} Key generated"

# ── Step 4: Configure SSH ────────────────────
# Add the host alias if not already present
if ! grep -q "github-ephem-addons" "$SSH_CONFIG" 2>/dev/null; then
    cat >> "$SSH_CONFIG" << EOF

Host github-ephem-addons
    HostName github.com
    User git
    IdentityFile $DEPLOY_KEY
    IdentitiesOnly yes
EOF
    chmod 600 "$SSH_CONFIG"
    echo -e "${GREEN}✓${NC} SSH config updated"
else
    echo -e "${GREEN}✓${NC} SSH config already has github-ephem-addons"
fi

# ── Step 5: Trust GitHub host key ────────────
# Only keys with the fingerprints GitHub publishes (scripts/ssh-hostkeys-lib.sh).
# shellcheck source=scripts/ssh-hostkeys-lib.sh
source "$(cd "$(dirname "$0")" && pwd)/ssh-hostkeys-lib.sh"
if ! ssh-keygen -F github.com -f ~/.ssh/known_hosts >/dev/null 2>&1; then
    # Port 22, or GitHub's port 443 where a firewall lets nothing out on 22.
    # scripts/clone-addons.sh points the alias at the one that answers.
    # shellcheck disable=SC2086  # two words on purpose: name and port
    if ROUTE=$(ssh_route_pick github.com) && known_host_add $ROUTE; then
        echo -e "${GREEN}✓${NC} GitHub host key trusted (matches GitHub's published fingerprints; reached as ${ROUTE% *}, port ${ROUTE#* })"
    else
        echo -e "${RED}✗${NC} GitHub's host key could not be verified (it has to answer on port 22, or on port 443 as ssh.github.com)."
        echo "   Stopping: fix the network and run this again."
        exit 1
    fi
fi

# ── Step 6: Show the public key ──────────────
echo ""
echo "========================================="
echo -e "${GREEN}✓ Deploy key ready!${NC}"
echo "========================================="
echo ""
echo "Send the following public key to the ePHEM team at:"
echo ""
echo -e "  ${BOLD}ephem@pheoc.com${NC}"
echo ""
echo "Include your country/server name in the email subject."
echo ""
echo "─────────────────────────────────────────"
cat "${DEPLOY_KEY}.pub"
echo "─────────────────────────────────────────"
echo ""
echo "The ePHEM team will add it to the repository and confirm."
echo "Once they confirm, run:"
echo ""
echo "  bash scripts/clone-addons.sh"
echo ""
echo "In the meantime, you can use ePHEM without"
echo "custom modules — just run: bash setup.sh"
echo "========================================="
echo ""