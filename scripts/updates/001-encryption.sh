#!/bin/bash
# title: Encryption brought up to date: post-quantum key exchange, P-384 certificate keys
# does: nginx itself when it is too old, the nginx config, the renewal of certificates, and a P-384 key for each Let's Encrypt certificate on P-256
# stops: the site for a few seconds, and only when nginx itself is updated. Odoo is not restarted.
#
# Update 1 of a server's setup (scripts/server-update.sh runs it). The work
# is scripts/encryption-update.sh, which finds for itself what this server
# still has from before and ends with 0 when nothing is left that a script
# can change. Why: HARDENING.md, section 5f.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
exec bash "$ROOT/scripts/encryption-update.sh" --yes
