#!/usr/bin/env bash
# One-time per-host setup for a QB2 dev-container machine.
#
# Installs the stable SSH-agent bridge so dev containers (./run.sh) survive SSH
# reconnects, WITHOUT applying anyone's personal dotfiles. Run once per host, as
# the container user (ttuser), with your agent forwarded (ssh in with -A):
#
#     ./host-setup/bootstrap.sh
#
# Idempotent — safe to re-run. Automates the manual steps in host-setup/README.md.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE/tt-ssh-agent-bridge.sh"

info() { printf '\033[32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[!]\033[0m %s\n' "$*"; }

[[ -f "$SRC" ]] || { warn "missing $SRC — run from a checkout of this repo"; exit 1; }

# 1. socat (the relay engine) — needs root.
if ! command -v socat >/dev/null 2>&1; then
  warn "socat missing — installing (sudo)…"
  if   command -v apt-get >/dev/null 2>&1; then sudo apt-get install -y socat || warn "socat install failed; do it manually."
  elif command -v dnf     >/dev/null 2>&1; then sudo dnf install -y socat     || warn "socat install failed; do it manually."
  elif command -v yum     >/dev/null 2>&1; then sudo yum install -y socat     || warn "socat install failed; do it manually."
  else warn "no known package manager — install socat manually, then re-run."; fi
fi

# 2. Put the bridge script on PATH.
mkdir -p "$HOME/.local/bin"
install -m 0755 "$SRC" "$HOME/.local/bin/tt-ssh-agent-bridge.sh"
info "installed ~/.local/bin/tt-ssh-agent-bridge.sh"

# 3. Hook it into ~/.bashrc so every host login refreshes the bridge (idempotent).
if grep -q tt-ssh-agent-bridge "$HOME/.bashrc" 2>/dev/null; then
  info "~/.bashrc hook already present"
else
  cat >> "$HOME/.bashrc" <<'HOOK'

# Keep a stable SSH-agent socket bridge alive (host-only; not inside containers).
if [ ! -e /.dockerenv ] && [ -n "${SSH_AUTH_SOCK:-}" ] && [ -S "${SSH_AUTH_SOCK:-}" ] \
   && [ -x "$HOME/.local/bin/tt-ssh-agent-bridge.sh" ]; then
    "$HOME/.local/bin/tt-ssh-agent-bridge.sh" >/dev/null 2>&1 || true
fi
HOOK
  info "added ~/.bashrc hook"
fi

# 4. Start the bridge now (if this shell has a forwarded agent).
if [[ -n "${SSH_AUTH_SOCK:-}" && -S "${SSH_AUTH_SOCK:-}" ]]; then
  if "$HOME/.local/bin/tt-ssh-agent-bridge.sh"; then
    info "bridge live: /tmp/ssh-agent-ttuser-bridge/sock"
  else
    warn "bridge didn't start (no live agent?)."
  fi
else
  warn "no forwarded agent in this shell — ssh in with -A. The bridge starts on your next login via the hook."
fi

echo
info "Done. If a container already exists here, recreate it once so it mounts the bridge:"
echo "      docker rm -f tt-xla-dev && ./run.sh"
