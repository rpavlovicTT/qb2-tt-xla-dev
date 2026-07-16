#!/usr/bin/env bash
# Launch (or attach to) a tt-xla dev container on a bare QB2 machine.
#
# Convention copied from the existing qb2-13-forge-benchmark-perf-* containers
# on this fleet:
#   - Per-container HOME lives at /localdev/ttuser/<container>-home
#   - Selected host dotfiles (.ssh, .gitconfig, .claude*, .local) are
#     bind-mounted on top, so identity/credentials follow the host ttuser.
#     (.bashrc/.bash_aliases are seeded as copies, not bind-mounts, so the
#      dotfiles' install.sh can append to them without touching the host files.)
#   - Personal dotfiles (git@github.com:rpavlovicTT/dotfiles) are cloned +
#     applied inside the container over the forwarded SSH agent — see
#     apply_dotfiles / DOTFILES_REPO. Best-effort; never blocks getting a shell.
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
#   ./run.sh --dotfiles           # (re)clone + apply the dotfiles in a running container
#   ./run.sh --no-dotfiles        # create the container but skip dotfiles setup
#   IMAGE=foo ./run.sh            # override image tag
#   USER_IN=root ./run.sh         # exec as root instead of ttuser
#   DOTFILES_REPO=<url> ./run.sh  # override the dotfiles repo to clone

set -euo pipefail

NAME="tt-xla-dev"
DO_BUILD=0
SHELL_ONLY=0
DOTFILES=auto          # auto = apply on first create; force = re-apply now; off = skip
while [[ $# -gt 0 ]]; do
  case "$1" in
    --build)        DO_BUILD=1 ;;
    --shell)        SHELL_ONLY=1 ;;
    --dotfiles)     DOTFILES=force ;;
    --no-dotfiles)  DOTFILES=off ;;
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

# Inside the container `ttuser` is uid 1000; the per-container HOME is this host
# dir bind-mounted at /home/ttuser. If it's owned by anyone else, the container's
# ttuser can't write to its own home ("Permission denied" on the simplest touch).
# This happens when run.sh is invoked via sudo, or when /localdev/ttuser was
# pre-created by root so mkdir -p inherits root ownership.
CONTAINER_UID=1000
CONTAINER_GID=1000

# Create $HOST_HOME_FOR_CONTAINER if missing and make sure it's owned by the
# container user (uid 1000), self-healing an already-broken root-owned home.
ensure_home_owned() {
  local dir="$1"
  if [[ ! -d "$dir" ]]; then
    mkdir -p "$dir" 2>/dev/null || sudo mkdir -p "$dir"
  fi
  local owner
  owner="$(stat -c '%u' "$dir")"
  if [[ "$owner" != "$CONTAINER_UID" ]]; then
    echo ">> fixing ownership of $dir (uid $owner -> $CONTAINER_UID so container ttuser can write its home)"
    if [[ "$(id -u)" -eq 0 ]]; then
      chown "$CONTAINER_UID:$CONTAINER_GID" "$dir"
    else
      sudo chown "$CONTAINER_UID:$CONTAINER_GID" "$dir"
    fi
  fi
  # Warn (once) if we're running under sudo — the seeded files below and any
  # future writes would land as root; running run.sh as plain ttuser avoids this.
  if [[ "$(id -u)" -eq 0 && -n "${SUDO_USER:-}" ]]; then
    echo ">> note: run.sh was invoked via sudo; prefer running it as ttuser to keep home writable"
  fi
}

# Personal dotfiles. Cloned + applied INSIDE the container so the private repo is
# fetched over the forwarded SSH agent (the key never lands on this shared host),
# and so install.sh's apt/oh-my-zsh/neovim steps run against the container, not
# the host. Everything here is best-effort: no agent or no network only skips the
# step, it never blocks you from getting a shell.
DOTFILES_REPO="${DOTFILES_REPO:-git@github.com:rpavlovicTT/dotfiles.git}"
DOTFILES_DIR_IN="/home/ttuser/dotfiles"

apply_dotfiles() {
  echo ">> dotfiles: setting up $DOTFILES_REPO (inside container, best-effort)"
  # bash -c (not -lc): non-interactive, so the dotfiles' interactive auto-exec-zsh
  # hook can't hijack this setup shell. SSH_AUTH_SOCK is inherited from the
  # container's create-time env, so the clone uses the forwarded agent.
  docker exec -u "$USER_IN" \
    -e DOTFILES_REPO="$DOTFILES_REPO" -e DOTFILES_DIR="$DOTFILES_DIR_IN" \
    "$NAME" bash -c '
      set -u
      if [ -d "$DOTFILES_DIR/.git" ]; then
        echo "   already cloned -> $DOTFILES_DIR (git pull, best-effort)"
        git -C "$DOTFILES_DIR" pull --ff-only >/dev/null 2>&1 || echo "   pull skipped"
      elif ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=8 \
             -T git@github.com 2>&1 | grep -qiE "successfully authenticated|^hi "; then
        echo "   cloning via forwarded SSH agent..."
        git clone "$DOTFILES_REPO" "$DOTFILES_DIR" || { echo "   clone failed — skipping"; exit 0; }
      else
        echo "   no working SSH agent in container — skipping dotfiles setup"
        echo "   (reconnect the host with:  ssh -A ttuser@<host>  then:  ./run.sh --dotfiles)"
        exit 0
      fi
      if [ -x "$DOTFILES_DIR/install.sh" ]; then
        echo "   running install.sh (zsh / oh-my-zsh / neovim / mcfly — all best-effort)..."
        "$DOTFILES_DIR/install.sh" || echo "   install.sh reported issues (non-fatal)"
      fi
      # mcfly refuses to start until its history file exists, and zsh only creates
      # ~/.zsh_history on first write — so seed an empty one for a fresh home.
      [ -e "$HOME/.zsh_history" ] || { touch "$HOME/.zsh_history" && chmod 600 "$HOME/.zsh_history"; }
    ' || true
}

# --- exec into existing container if requested ---------------------------
if [[ $SHELL_ONLY -eq 1 ]]; then
  exec docker exec -it -u "$USER_IN" -e TERM="${TERM:-xterm-256color}" -w "/home/ttuser" "$NAME" bash
fi

# --- build image if missing or --build ----------------------------------
if [[ $DO_BUILD -eq 1 ]] || ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  echo ">> building $IMAGE"
  docker build -t "$IMAGE" "$HERE"
fi

# --- ensure the per-container HOME exists and is writable by ttuser ------
ensure_home_owned "$HOST_HOME_FOR_CONTAINER"

# --- start container if not running -------------------------------------
CREATED=0
if docker ps -a --format '{{.Names}}' | grep -qx "$NAME"; then
  state=$(docker inspect -f '{{.State.Status}}' "$NAME")
  if [[ "$state" != "running" ]]; then
    echo ">> starting existing container $NAME"
    docker start "$NAME" >/dev/null
  fi
else
  CREATED=1
  echo ">> creating container $NAME (home=$HOST_HOME_FOR_CONTAINER)"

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

  # Seed .bashrc as a COPY rather than bind-mounting the host file: the dotfiles'
  # install.sh appends a hook (and an interactive auto-exec of zsh) to ~/.bashrc,
  # and a file bind-mount would write that straight back into the shared host's
  # ~/.bashrc. A copy gives the container its own editable .bashrc to append to.
  if [[ -f /home/ttuser/.bashrc && ! -e "$HOST_HOME_FOR_CONTAINER/.bashrc" ]]; then
    cp /home/ttuser/.bashrc "$HOST_HOME_FOR_CONTAINER/.bashrc"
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

# --- personal dotfiles: on first create (auto), or on demand (--dotfiles) ----
if [[ "$DOTFILES" == "force" || ( $CREATED -eq 1 && "$DOTFILES" != "off" ) ]]; then
  apply_dotfiles
fi

echo ">> attaching as $USER_IN (Ctrl-D to exit; container keeps running)"
exec docker exec -it -u "$USER_IN" -e TERM="${TERM:-xterm-256color}" -w "/home/ttuser" "$NAME" bash
