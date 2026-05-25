#!/usr/bin/env bash
# Launch (or attach to) a tt-xla dev container on a bare QB2 machine.
#
# Convention copied from the existing qb2-13-forge-benchmark-perf-* containers
# on this fleet:
#   - Per-container HOME lives at /localdev/ttuser/<container>-home
#   - Selected host dotfiles (.ssh, .gitconfig, .bashrc, .claude*, .local) are
#     bind-mounted on top, so identity/credentials follow the host ttuser.
#   - All Tenstorrent devices are passed in (tt-xla expects the whole
#     /dev/tenstorrent dir; isolating to a single sub-device breaks tt-xla).
#   - CAP_SYS_ADMIN + unconfined seccomp/apparmor + --init, matching the IRD
#     base image's expectations.
#
# Usage:
#   ./run.sh                      # build (if needed) + start tt-xla-dev, exec into it
#   ./run.sh <name>               # use a custom container name
#   ./run.sh --build              # rebuild the image, then start
#   ./run.sh --shell              # just exec into a running container
#   IMAGE=foo ./run.sh            # override image tag
#   USER_IN=root ./run.sh         # exec as root instead of ttuser

set -euo pipefail

NAME="tt-xla-dev"
DO_BUILD=0
SHELL_ONLY=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --build)  DO_BUILD=1 ;;
    --shell)  SHELL_ONLY=1 ;;
    -h|--help)
      sed -n '2,28p' "$0"; exit 0 ;;
    *) NAME="$1" ;;
  esac
  shift
done

IMAGE="${IMAGE:-tt-xla-dev:local}"
USER_IN="${USER_IN:-ttuser}"
HERE="$(cd "$(dirname "$0")" && pwd)"
HOST_HOME_FOR_CONTAINER="/localdev/ttuser/${NAME}-home"

# --- exec into existing container if requested ---------------------------
if [[ $SHELL_ONLY -eq 1 ]]; then
  exec docker exec -it -u "$USER_IN" -e TERM="${TERM:-xterm-256color}" -w "/home/ttuser" "$NAME" bash
fi

# --- build image if missing or --build ----------------------------------
if [[ $DO_BUILD -eq 1 ]] || ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  echo ">> building $IMAGE"
  docker build -t "$IMAGE" "$HERE"
fi

# --- start container if not running -------------------------------------
if docker ps -a --format '{{.Names}}' | grep -qx "$NAME"; then
  state=$(docker inspect -f '{{.State.Status}}' "$NAME")
  if [[ "$state" != "running" ]]; then
    echo ">> starting existing container $NAME"
    docker start "$NAME" >/dev/null
  fi
else
  echo ">> creating container $NAME (home=$HOST_HOME_FOR_CONTAINER)"
  mkdir -p "$HOST_HOME_FOR_CONTAINER"

  # Seed the container's home with the host's user-level CLAUDE.md so the
  # symlink at ~/.claude/CLAUDE.md (relative, ../CLAUDE.md) resolves inside.
  if [[ -f /home/ttuser/CLAUDE.md && ! -e "$HOST_HOME_FOR_CONTAINER/CLAUDE.md" ]]; then
    cp /home/ttuser/CLAUDE.md "$HOST_HOME_FOR_CONTAINER/CLAUDE.md"
  fi

  # Seed .bash_aliases into the container's home dir. We don't bind-mount the
  # individual file because Docker captures the inode at mount time, and
  # atomic-rename editors break that link silently — see bashrc-bind-mount
  # footgun in memory. The container's home IS a directory bind mount, so
  # files dropped here are live.
  if [[ -f /home/ttuser/.bash_aliases && ! -e "$HOST_HOME_FOR_CONTAINER/.bash_aliases" ]]; then
    cp /home/ttuser/.bash_aliases "$HOST_HOME_FOR_CONTAINER/.bash_aliases"
  fi

  # Per tt-xla docs: pass the whole /dev/tenstorrent dir, not individual nodes.
  # `--device` doesn't accept a directory directly, so expand to each node.
  DEV_ARGS=()
  for dev in /dev/tenstorrent/*; do
    [[ -c "$dev" ]] && DEV_ARGS+=( --device "$dev" )
  done

  # Optional bind mounts — only include the ones that exist on this host,
  # so the same script works on a fresh QB2.
  BIND_ARGS=( -v "$HOST_HOME_FOR_CONTAINER:/home/ttuser" )
  for src in \
      /dev/hugepages-1G \
      /dev/shm \
      /home/ttuser/.ssh \
      /home/ttuser/.gitconfig \
      /home/ttuser/.bashrc \
      /home/ttuser/.claude \
      /home/ttuser/.claude.json \
      /home/ttuser/.local ; do
    [[ -e "$src" ]] && BIND_ARGS+=( -v "$src:$src" )
  done

  # SSH agent forwarding. Two paths:
  #   1. (Preferred) A stable host bridge at /tmp/ssh-agent-ttuser-bridge/
  #      maintained by tt-ssh-agent-bridge.sh (called from .bashrc on each
  #      host login). Bind-mounting the *directory* (not the socket file)
  #      sidesteps Docker's bind-mount-inode trap, so the container keeps
  #      working across SSH reconnects and VS Code Remote-SSH attaches.
  #   2. Fallback: bind-mount this session's $SSH_AUTH_SOCK directly. Works
  #      until you reconnect — at which point the socket dies and you have
  #      to recreate the container.
  # Set up the bridge first if it's missing but we have an agent.
  ENV_ARGS=()
  BRIDGE_DIR=/tmp/ssh-agent-ttuser-bridge
  if [[ ! -S "$BRIDGE_DIR/sock" && -x "$HOME/.local/bin/tt-ssh-agent-bridge.sh" \
        && -n "${SSH_AUTH_SOCK:-}" && -S "${SSH_AUTH_SOCK:-}" ]]; then
    "$HOME/.local/bin/tt-ssh-agent-bridge.sh" >/dev/null 2>&1 || true
  fi
  if [[ -S "$BRIDGE_DIR/sock" ]]; then
    echo ">> forwarding SSH agent via stable bridge ($BRIDGE_DIR/sock -> /ssh-agent-dir/sock)"
    BIND_ARGS+=( -v "$BRIDGE_DIR:/ssh-agent-dir" )
    ENV_ARGS+=( -e "SSH_AUTH_SOCK=/ssh-agent-dir/sock" )
  elif [[ -n "${SSH_AUTH_SOCK:-}" && -S "${SSH_AUTH_SOCK:-}" ]]; then
    echo ">> forwarding SSH agent (no bridge; using session socket directly — will go stale on reconnect)"
    BIND_ARGS+=( -v "$SSH_AUTH_SOCK:/ssh-agent" )
    ENV_ARGS+=( -e "SSH_AUTH_SOCK=/ssh-agent" )
  else
    echo ">> no SSH agent on host (ssh in with -A to enable agent forwarding)"
  fi

  docker create \
    --name "$NAME" \
    --hostname "$NAME" \
    --init \
    --cap-add CAP_SYS_ADMIN \
    --security-opt seccomp=unconfined \
    --security-opt apparmor=unconfined \
    --network bridge \
    "${DEV_ARGS[@]}" \
    "${BIND_ARGS[@]}" \
    "${ENV_ARGS[@]}" \
    "$IMAGE" \
    sleep infinity >/dev/null

  docker start "$NAME" >/dev/null
fi

echo ">> attaching as $USER_IN (Ctrl-D to exit; container keeps running)"
exec docker exec -it -u "$USER_IN" -e TERM="${TERM:-xterm-256color}" -w "/home/ttuser" "$NAME" bash
