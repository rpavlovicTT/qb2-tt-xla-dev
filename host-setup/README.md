# Host setup (per QB2)

These steps make `run.sh` survive SSH reconnects and VS Code Remote-SSH
attaches without breaking the container's `ssh-add` / GitHub auth.

The container itself bind-mounts the bridge's stable directory, but the
bridge has to be installed and hooked into your shell on each QB2 host
(once per machine).

## What it does

Each SSH session creates its own agent socket at `/tmp/ssh-XXXX/agent.PID`.
Docker bind-mounts the socket at container-create time, pinning its inode
— so when the session ends, the container is stuck with a dead socket.

`tt-ssh-agent-bridge.sh` runs a `socat` listener at a stable host path
(`/tmp/ssh-agent-ttuser-bridge/sock`) that forwards to whichever
`$SSH_AUTH_SOCK` last called it. `run.sh` bind-mounts the **directory**
(not the socket file), so a freshly-spawned socket inside the directory
is visible live to the container. Reconnect, log in again, the bashrc
hook re-targets the bridge to the new agent, container keeps working.

Shared-ttuser caveat: all humans sharing `ttuser` on the box share the
bridge. Whoever opened a shell most recently owns the agent the
container sees.

## Install (one-time per QB2)

```bash
sudo apt install -y socat

# Drop the bridge script on PATH
mkdir -p ~/.local/bin
cp host-setup/tt-ssh-agent-bridge.sh ~/.local/bin/
chmod +x ~/.local/bin/tt-ssh-agent-bridge.sh

# Add hook to ~/.bashrc (idempotent — skip if already present)
if ! grep -q tt-ssh-agent-bridge ~/.bashrc; then
  cat >> ~/.bashrc <<'EOF'

# Keep a stable SSH-agent socket bridge alive (host-only; not inside containers).
# Lets dev containers survive SSH reconnects without ssh-add breaking.
if [ ! -e /.dockerenv ] && [ -n "${SSH_AUTH_SOCK:-}" ] && [ -S "${SSH_AUTH_SOCK:-}" ] \
   && [ -x "$HOME/.local/bin/tt-ssh-agent-bridge.sh" ]; then
    "$HOME/.local/bin/tt-ssh-agent-bridge.sh" >/dev/null 2>&1 || true
fi
EOF
fi
```

Reconnect (or `source ~/.bashrc`) and you're set. Verify with:
```
ls /tmp/ssh-agent-ttuser-bridge/sock     # should exist
SSH_AUTH_SOCK=/tmp/ssh-agent-ttuser-bridge/sock ssh-add -l   # should list your key
```

## Fallback

If the bridge isn't installed, `run.sh` falls back to bind-mounting the
current session's `$SSH_AUTH_SOCK` directly — same behavior as before,
fragile on reconnect. So the bridge is optional but recommended.
