# System base
FROM nvidia/cuda:13.3.0-cudnn-runtime-ubuntu24.04 AS system

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /sandbox

# Core system dependencies
# acl: getfacl/setfacl
# iproute2: network namespace management (ip netns, veth pairs)
# iptables: legacy bypass detection (kept for transition)
# nftables: bypass detection — log + reject rules for direct connection diagnostics
# dnsutils: dig, nslookup
# Python is managed entirely by uv (see devtools stage).
RUN apt-get update && apt-get install -y --no-install-recommends \
        wget \
        curl \
        git \
        build-essential \
        acl \
        ca-certificates \
        curl \
        dnsutils \
        iproute2 \
        iptables \
        nftables \
        iputils-ping \
        net-tools \
        netcat-openbsd \
        openssh-sftp-server \
        procps \
        traceroute \
        jq \
        vim \
        iputils-ping \
        passwd \
    && rm -rf /var/lib/apt/lists/*

# yq (https://github.com/mikefarah/yq) -- the Go implementation, not Ubuntu's
# apt "yq" package (a different, jq-wrapping Python tool with incompatible
# syntax). Pinned for reproducibility.
RUN curl -fsSL https://github.com/mikefarah/yq/releases/download/v4.53.6/yq_linux_amd64 \
        -o /usr/local/bin/yq \
    && chmod +x /usr/local/bin/yq

# Create supervisor users/groups
RUN groupadd -r  supervisor && useradd -r -g supervisor -s /usr/sbin/nologin supervisor 

# Developer tools
FROM system AS devtools

# Node.js 22 + build toolchain (needed by npm packages with native addons).
# Pin to a specific patch version for reproducible builds.
# CVE-2026-21637, CVE-2025-59466, CVE-2025-59465, CVE-2025-55131 affect
# Node.js <= 22.22.1. Update to 22.23.0+ when a patched release ships.
#
# npm is upgraded to v11 in the same layer to avoid caching the old npm.
# npm 11 ships tar@^7.5.9, fixing tar@6.2.1 vulns bundled in npm 10
# (GHSA-r6q2-hw4h-h46w, GHSA-8qq5-rm4j-mr97, GHSA-83g3-92jg-28cx,
# GHSA-34x7-hfp2-rc4v, GHSA-qffp-2rhf-9h96).
RUN curl -fsSL https://deb.nodesource.com/setup_22.x | bash - && \
    apt-get install -y --no-install-recommends \
        build-essential \
        git \
        nodejs=22.22.1-1nodesource1 \
        vim-tiny \
        nano \
    && rm -rf /var/lib/apt/lists/* \
    && npm install -g npm@11.11.0

# Global npm packages — pinned for reproducibility.
# tar + @hono/node-server: transitive vuln fixes
#   (GHSA-qffp-2rhf-9h96, GHSA-9ppj-qmqm-q256, GHSA-8qq5-rm4j-mr97,
#    GHSA-r6q2-hw4h-h46w, GHSA-34x7-hfp2-rc4v, GHSA-83g3-92jg-28cx,
#    GHSA-wc8c-qw6v-h7f6).
RUN npm install -g \
        tar@7.5.11 \
        @hono/node-server@1.19.11

# Install Claude CLI via native installer (npm method is deprecated)
RUN curl -fsSL https://claude.ai/install.sh | bash \
    && mkdir -p /sandbox/.local/bin/ \
    && cp /root/.local/bin/claude /sandbox/.local/bin/claude \
    && chmod 755 /sandbox/.local/bin/

# uv (Python package/project manager) — pinned for reproducibility.
# uv manages the Python toolchain; no system Python packages are needed.
COPY --from=ghcr.io/astral-sh/uv:0.10.8 /uv /usr/local/bin/uv
ENV UV_PYTHON_INSTALL_DIR="/sandbox/.uv/python"
RUN uv python install 3.14.3 && \
    ln -s $(uv python find 3.14.3) /usr/local/bin/python3 && \
    ln -s $(uv python find 3.14.3) /usr/local/bin/python && \
    uv cache clean

# Final base image
FROM devtools AS final

# Add venvs to PATH -- /sandbox/.venv (writable, user-installed packages)
# takes priority over system paths.
# VIRTUAL_ENV and UV_PYTHON_INSTALL_DIR are also exported in .bashrc
# so that login shell sessions (interactive and exec) see them.
ENV PATH="/sandbox/.venv/bin:/usr/local/bin:/usr/bin:/bin" \
    VIRTUAL_ENV="/sandbox/.venv"

RUN /usr/sbin/usermod -d /sandbox/ ubuntu && cp -aT /home/ubuntu /sandbox

# Create a writable venv using uv-managed Python 3.14.3.
# Sandbox users can `uv pip install` (or `pip install`) into
# this venv without touching the base image layer.
RUN uv venv --python 3.14.3 --seed /sandbox/.venv && \
    uv pip install --python /sandbox/.venv/bin/python cloudpickle && \
    uv cache clean && \
    chown -R 1000:1000 /sandbox/.venv && \
    # Minimal shell init files so interactive and non-interactive shells
    # get a sane PATH and prompt.  Without these, bash sources nothing
    # under /sandbox and tools like VS Code Remote-SSH may mis-detect
    # the platform.
    # HISTFILE lives in the per-workdir .claude/projects volume so shell
    # history persists across sandbox recreation. histappend + `history -a`
    # flush each command as it runs, so history also survives a hard kill.
    printf 'export PATH="/sandbox/.venv/bin:/usr/local/bin:/sandbox/.local/bin:/usr/bin:/bin"\nexport VIRTUAL_ENV="/sandbox/.venv"\nexport UV_PYTHON_INSTALL_DIR="/sandbox/.uv/python"\nexport PS1="\\u@\\h:\\w\\$ "\nexport HISTFILE="/sandbox/.claude/projects/.bash_history"\nexport HISTSIZE=100000\nexport HISTFILESIZE=100000\nshopt -s histappend\nexport PROMPT_COMMAND="history -a"\n' \
        > /sandbox/.bashrc && \
    printf '[ -f ~/.bashrc ] && . ~/.bashrc\n' > /sandbox/.profile   

# ActivateSkills/DeactivateSkills <prefix>: toggle skillOverrides for every
# skill under /sandbox/.claude/skills whose name starts with <prefix>.
# Available from here on in every Dockerfile layer (base and profiles, since
# profile Dockerfiles build FROM this image) and in pre-entrypoint.d scripts,
# so a profile that's always baked in (see profile-006-gsd) can deactivate
# its skills by default and re-activate them only when actually running.
COPY activate-skills.sh /sandbox/activate-skills.sh
COPY deactivate-skills.sh /sandbox/deactivate-skills.sh
RUN ln -s /sandbox/activate-skills.sh /usr/local/bin/ActivateSkills && \
    ln -s /sandbox/deactivate-skills.sh /usr/local/bin/DeactivateSkills

# ActivateAgents/DeactivateAgents <prefix>: same idea, but for agents. There's
# no per-agent settings.json toggle, so agents are moved between
# /sandbox/.claude/agents and /sandbox/.claude/agents-deactivated instead.
COPY activate-agents.sh /sandbox/activate-agents.sh
COPY deactivate-agents.sh /sandbox/deactivate-agents.sh
RUN ln -s /sandbox/activate-agents.sh /usr/local/bin/ActivateAgents && \
    ln -s /sandbox/deactivate-agents.sh /usr/local/bin/DeactivateAgents

# EnablePlugin <name>: idempotent `claude plugin enable` -- succeeds if the
# plugin is already enabled (pre-entrypoint.d scripts run under `set -e` and
# may run more than once against the same container), but still propagates
# any other failure instead of masking it.
COPY enable-plugin.sh /sandbox/enable-plugin.sh
RUN ln -s /sandbox/enable-plugin.sh /usr/local/bin/EnablePlugin

COPY yolo.sh /sandbox/yolo.sh
RUN ln -s /sandbox/yolo.sh /usr/local/bin/yolo

RUN chown -R 1000:1000 /sandbox/

USER 1000
RUN /sandbox/.local/bin/claude plugin marketplace add anthropics/claude-plugins-official

# Clean architecture / SOLID guidance skill -- always-on base skill like
# ponytail/security-guidance: baked in inert (deactivated below, same as every
# other profile-installed plugin, so the image stays deterministic regardless
# of which profiles are active), then unconditionally re-activated in
# profile-999-end/entrypoint.sh since it isn't profile-gated.
COPY --chown=1000:1000 skills/clean-architecture /sandbox/.claude/skills/clean-architecture
RUN /sandbox/deactivate-skills.sh "clean-architecture"
COPY --chown=1000:1000 hooks/clean-architecture-activate.sh /sandbox/.claude/hooks/clean-architecture-activate.sh

# Shared defer-marker helper for the Go/Java/Rust quality-check Stop hooks (see
# profile-050-go, profile-070-java, profile-100-rust) -- inert unless one of
# those hooks sources it.
COPY --chown=1000:1000 hooks/quality-defer-lib.sh /sandbox/.claude/hooks/quality-defer-lib.sh

ENTRYPOINT ["/bin/bash"]