#!/bin/bash
# Maintain a stable SSH-agent socket path for forwarding into containers.
#
# Why this exists:
#   Each SSH session creates a unique agent socket at /tmp/ssh-XXXXX/agent.PID.
#   Docker bind-mounts that socket at container-create time, pinning its
#   inode. When the SSH session ends (or you reconnect, or VS Code attaches
#   over a new Remote-SSH session), the original socket dies but the
#   container is still pointed at it — `ssh-add -l` returns "Connection
#   refused". Recreating the container on every reconnect is painful.
#
# What this does:
#   Runs a `socat` listener at a STABLE host path
#     /tmp/ssh-agent-ttuser-bridge/sock
#   forwarding to whatever the calling shell's $SSH_AUTH_SOCK is. The
#   container mounts the DIRECTORY (not the file), so the live socket
#   inside it is seen — bind-mount-inode trap avoided.
#
#   Re-running this script (called from .bashrc on every interactive
#   login) re-targets the bridge to the latest live agent socket. The
#   container keeps working across reconnects.
#
# Shared-ttuser caveat:
#   All humans logged in as ttuser share one bridge. Whoever logged in
#   most recently owns the agent the container sees. That's the same
#   trade-off the user already accepted for this setup.
#
# Exit codes (intended for unattended/.bashrc use):
#   0 — bridge is up and pointing at the current $SSH_AUTH_SOCK
#   1 — no live $SSH_AUTH_SOCK to bridge to (silently OK; means the
#       calling shell isn't agent-forwarded)

set -euo pipefail

BRIDGE_DIR=/tmp/ssh-agent-ttuser-bridge
BRIDGE_SOCK="$BRIDGE_DIR/sock"

if [[ -z "${SSH_AUTH_SOCK:-}" || ! -S "${SSH_AUTH_SOCK:-}" ]]; then
  exit 1
fi

# Don't bridge to ourselves (in case SSH_AUTH_SOCK is already the bridge).
if [[ "$SSH_AUTH_SOCK" == "$BRIDGE_SOCK" ]]; then
  exit 0
fi

mkdir -p "$BRIDGE_DIR"
chmod 700 "$BRIDGE_DIR"

# If an existing bridge is already proxying *this* same target, no-op.
# Matching by full command line to be exact.
target_pat="UNIX-CONNECT:${SSH_AUTH_SOCK}"
if [[ -S "$BRIDGE_SOCK" ]] \
   && pgrep -u "$(id -u)" -f "socat .*${BRIDGE_SOCK}.*${target_pat}\$" >/dev/null 2>&1; then
  exit 0
fi

# Kill any stale bridge processes for this listen path, then restart.
pkill -u "$(id -u)" -f "socat .*UNIX-LISTEN:${BRIDGE_SOCK}" 2>/dev/null || true
# Give them a moment to release the socket
sleep 0.05
rm -f "$BRIDGE_SOCK"

# Start fresh bridge, detached from this shell.
nohup setsid socat \
    "UNIX-LISTEN:${BRIDGE_SOCK},fork,unlink-early,user=$(id -u),mode=600" \
    "UNIX-CONNECT:${SSH_AUTH_SOCK}" \
    >/dev/null 2>&1 < /dev/null &
disown 2>/dev/null || true

# Wait briefly for socket to appear.
for _ in $(seq 1 20); do
  [[ -S "$BRIDGE_SOCK" ]] && exit 0
  sleep 0.05
done

[[ -S "$BRIDGE_SOCK" ]]
