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

  # SSH agent forwarding: if the host shell has a live agent socket (you
  # ssh'd in with `ssh -A` or have `ForwardAgent yes` in ~/.ssh/config),
  # forward it into the container. Your private key stays on your laptop;
  # the container talks back through the socket. Nothing private lands on
  # this shared box.
  ENV_ARGS=()
  if [[ -n "${SSH_AUTH_SOCK:-}" && -S "${SSH_AUTH_SOCK:-}" ]]; then
    echo ">> forwarding SSH agent ($SSH_AUTH_SOCK -> /ssh-agent in container)"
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
