#!/bin/bash
# ──────────────────────────────────────────────
# ePHEM — SSH host keys  (sourced, never run directly)
#
# `ssh-keyscan HOST >> known_hosts` trusts whoever answers first: on the one
# connection that matters (the first one, from a server that is about to
# receive a deploy key) a man in the middle would be written into known_hosts
# for good. For github.com the keys are therefore accepted only when their
# fingerprints are the ones GitHub publishes
# (docs.github.com → "GitHub's SSH key fingerprints"). Any other git host
# keeps the old trust on first use, but the fingerprints are printed so the
# operator can compare them with the host's own page.
#
# Some networks let nothing out on port 22. The large git hosts answer SSH on
# port 443 as well, under another name and with the same host keys
# (ssh_alt_route). ssh_route_pick says which of the two ways works from here;
# known_host_add takes the port, and GitHub's keys are held to the published
# fingerprints on either way.
# ──────────────────────────────────────────────

GITHUB_HOST_FINGERPRINTS=(
    "SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU"   # ED25519
    "SHA256:p2QAMXNIC1TJYWeIOttrVc98/R1BUFWu3/LiyKgUfQM"   # ECDSA
    "SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s"   # RSA
)

# The other way to a git host: its name and port for SSH over port 443.
# Prints nothing for a host that has none.
ssh_alt_route() {  # ssh_alt_route HOST → "NAME PORT"
    case "$1" in
        github.com)    echo "ssh.github.com 443" ;;
        gitlab.com)    echo "altssh.gitlab.com 443" ;;
        bitbucket.org) echo "altssh.bitbucket.org 443" ;;
    esac
    return 0
}

# The usual name of a host that may be given by its port 443 name.
ssh_base_host() {  # ssh_base_host NAME
    case "$1" in
        ssh.github.com)       echo "github.com" ;;
        altssh.gitlab.com)    echo "gitlab.com" ;;
        altssh.bitbucket.org) echo "bitbucket.org" ;;
        *)                    echo "$1" ;;
    esac
}

# An SSH server answers at HOST PORT: its host keys can be read. More than an
# open port: a proxy that answers 443 with something else does not count.
ssh_answers() {  # ssh_answers HOST [PORT]
    [ -n "$(ssh-keyscan -T "${SSH_PROBE_SECONDS:-8}" -p "${2:-22}" -t ed25519,ecdsa,rsa "$1" 2>/dev/null)" ]
}

# The way to HOST that works from here, as "NAME PORT": HOST on port 22, or
# its other way. The way in use, when given, is tried first: a server that
# already goes by port 443 does not wait for port 22 at every run. Prints
# nothing and returns 1 when no way answers.
ssh_route_pick() {  # ssh_route_pick HOST [NAME-IN-USE PORT-IN-USE]
    local host="$1" used="" alt
    alt=$(ssh_alt_route "$host")
    if [ -n "${2:-}" ]; then
        used="$2 ${3:-22}"
        if ssh_answers "$2" "${3:-22}"; then echo "$used"; return 0; fi
    fi
    if [ "$used" != "$host 22" ] && ssh_answers "$host" 22; then echo "$host 22"; return 0; fi
    # shellcheck disable=SC2086  # two words on purpose: name and port
    if [ -n "$alt" ] && [ "$used" != "$alt" ] && ssh_answers $alt; then echo "$alt"; return 0; fi
    return 1
}

# Trust HOST's SSH host keys, once. Returns 0 when HOST is trusted afterwards
# (already known, or added now), 1 when it could not be done safely. With a
# port other than 22 the keys are kept the way ssh looks them up: [HOST]:PORT.
known_host_add() {  # known_host_add HOST [PORT]
    local host="$1" port="${2:-22}" name kh="$HOME/.ssh/known_hosts" scan line fp ok f keep=""
    name="$host"; [ "$port" = 22 ] || name="[$host]:$port"
    mkdir -p "$HOME/.ssh"; chmod 700 "$HOME/.ssh"
    if ssh-keygen -F "$name" -f "$kh" >/dev/null 2>&1; then return 0; fi
    scan=$(ssh-keyscan -T 10 -p "$port" -t ed25519,ecdsa,rsa "$host" 2>/dev/null) || scan=""
    if [ -z "$scan" ]; then
        echo "  Could not fetch the SSH host keys of $host, port $port (no network, the port is closed, or the host is down)." >&2
        return 1
    fi
    if [ "$(ssh_base_host "$host")" = "github.com" ]; then
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            fp=$(printf '%s\n' "$line" | ssh-keygen -lf - 2>/dev/null | awk '{print $2}')
            ok=0
            for f in "${GITHUB_HOST_FINGERPRINTS[@]}"; do [ "$fp" = "$f" ] && ok=1; done
            [ "$ok" -eq 1 ] && keep+="$line"$'\n'
        done <<< "$scan"
        if [ -z "$keep" ]; then
            echo "  The SSH host keys answering for $host do not match GitHub's published fingerprints." >&2
            echo "  Not trusting them: something between this server and GitHub may be impersonating it." >&2
            return 1
        fi
        scan="$keep"
    else
        echo "  First connection to $host. Its SSH host key fingerprints (compare with the host's documentation):" >&2
        printf '%s\n' "$scan" | ssh-keygen -lf - 2>/dev/null | sed 's/^/    /' >&2
    fi
    printf '%s\n' "$scan" >> "$kh"
    chmod 644 "$kh" 2>/dev/null || true
    return 0
}
