# tt-xla dev container — extends the IRD base image with:
#   - GitHub CLI (gh)
#   - pipx
#   - tt-perf-report      (pipx, from PyPI)
#   - gh-perf-report      (pipx, from rpavlovicTT/gh-perf-report)
#   - Claude Code         (official installer, baked in for portability)
#
# The base image already ships ttmlir-toolchain, clang-20, gcc-13, cmake, ninja,
# python3.12, and a ttuser account (uid=1000, gid=1000) matching the QB2 host.

ARG BASE_IMAGE=ghcr.io/tenstorrent/tt-xla/tt-xla-ird-ubuntu-24-04:latest
FROM ${BASE_IMAGE}

ENV DEBIAN_FRONTEND=noninteractive

# Rename the base image's default uid=1000 `ubuntu` account to `ttuser` so
# it matches the QB2 host user — the on-machine convention all existing
# containers follow.
RUN if id ubuntu >/dev/null 2>&1 && ! id ttuser >/dev/null 2>&1; then \
        usermod  -l ttuser -d /home/ttuser -m ubuntu \
     && groupmod -n ttuser ubuntu \
     && echo 'ttuser ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/ttuser \
     && chmod 0440 /etc/sudoers.d/ttuser ; \
    fi

# gh CLI + pipx (Ubuntu 24.04 has both in apt repos; gh needs its own repo)
RUN install -dm 755 /etc/apt/keyrings \
 && curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
        -o /etc/apt/keyrings/githubcli-archive-keyring.gpg \
 && chmod 644 /etc/apt/keyrings/githubcli-archive-keyring.gpg \
 && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
        > /etc/apt/sources.list.d/github-cli.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends gh pipx zsh \
 && apt-get clean && rm -rf /var/lib/apt/lists/*

# Install perf-report tools into a system pipx location so all users see them.
ENV PIPX_HOME=/opt/pipx PIPX_BIN_DIR=/usr/local/bin
RUN pipx install tt-perf-report \
 && git clone --depth=1 https://github.com/rpavlovicTT/gh-perf-report /opt/gh-perf-report \
 && pipx install /opt/gh-perf-report

# Claude Code (official installer). The installer always drops files under
# $HOME/.local, so we point HOME at /opt/claude during install, then symlink
# /usr/local/bin/claude to the resulting binary and make the tree world-readable
# so any uid in the container (ttuser, root, ...) can run it.
RUN curl -fsSL https://claude.ai/install.sh -o /tmp/claude-install.sh \
 && HOME=/opt/claude bash /tmp/claude-install.sh \
 && rm -f /tmp/claude-install.sh \
 && chmod -R a+rX /opt/claude \
 && ln -sf /opt/claude/.local/bin/claude /usr/local/bin/claude

# Helpful default env for tt-xla
ENV TTMLIR_TOOLCHAIN_DIR=/opt/ttmlir-toolchain
