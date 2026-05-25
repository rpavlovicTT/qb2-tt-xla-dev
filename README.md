# tt-xla-dev container

Reusable dev container for tt-xla work on bare QB2 machines.

## What's in the image
Base: `ghcr.io/tenstorrent/tt-xla/tt-xla-ird-ubuntu-24-04:latest` (ttmlir
toolchain, clang-20, gcc-13, cmake, ninja, python3.12 already installed).

On top:
- `gh` (GitHub CLI)
- `pipx`
- `tt-perf-report` (https://github.com/tenstorrent/tt-perf-report)
- `gh-perf-report` (https://github.com/rpavlovicTT/gh-perf-report)
- `claude` (Claude Code, baked in so the container works without host mounts)

## Usage
```bash
./run.sh                # build image if needed, create+start `tt-xla-dev`, drop you into bash
./run.sh my-name        # same, but name the container `my-name`
./run.sh --build        # rebuild the image
./run.sh --shell        # just exec into an existing running container
```

The container's `/home/ttuser` is bind-mounted from
`/localdev/ttuser/<name>-home/` so heavy clones (tt-xla, build artifacts)
live on the big NVMe partition. Host dotfiles (`.ssh`, `.gitconfig`,
`.bashrc`, `.claude*`, `.local`) are overlaid on top, so your identity and
credentials follow you in.

All Tenstorrent device nodes under `/dev/tenstorrent/` are passed through —
tt-xla requires the full set; isolating to a single node breaks it.

## Portability
Copy this directory to any QB2 host that already has the HW set up
(hugepages + `/dev/tenstorrent` nodes) and run `./run.sh`. The script
auto-detects which bind sources exist on the host and skips missing ones.

For best UX (containers that survive SSH reconnects + VS Code attaches),
install the SSH-agent bridge on each new QB2 once — see
[host-setup/README.md](host-setup/README.md).

## First-time tt-xla setup inside the container
Per https://github.com/tenstorrent/tt-xla/blob/main/docs/source/getting_started.md
(HW setup skipped — already done on the QB2 host):
```bash
git clone https://github.com/tenstorrent/tt-xla.git
cd tt-xla
git submodule update --init --recursive
source venv/activate
cmake -G Ninja -B build
cmake --build build
python -c "import jax; print(jax.devices('tt'))"
```
`TTMLIR_TOOLCHAIN_DIR=/opt/ttmlir-toolchain` is exported by the image.
