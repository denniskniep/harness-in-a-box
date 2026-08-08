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
        build-essential \
        pkg-config \
        libgtk-3-dev  \
        libwebkit2gtk-4.1-dev \
        xvfb \
        libnss3 \
        libnspr4 \
        libatk1.0-0 \
        libatk-bridge2.0-0 \
        libcups2 \
        libdrm2 \
        libxkbcommon0 \
        libxcomposite1 \
        libxdamage1 \
        libxfixes3 \
        libxrandr2 \
        libgbm1 \
        libpango-1.0-0 \
        libcairo2 \
        libatspi2.0-0 \
        libwayland-client0 \
        ca-certificates \
        fonts-liberation \
    && rm -rf /var/lib/apt/lists/*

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
    printf 'export PATH="/sandbox/.venv/bin:/usr/local/bin:/sandbox/.local/bin:/usr/bin:/bin"\nexport VIRTUAL_ENV="/sandbox/.venv"\nexport UV_PYTHON_INSTALL_DIR="/sandbox/.uv/python"\nexport PS1="\\u@\\h:\\w\\$ "\n' \
        > /sandbox/.bashrc && \
    printf '[ -f ~/.bashrc ] && . ~/.bashrc\n' > /sandbox/.profile   

COPY install-tools.sh /sandbox/install-tools.sh
RUN /sandbox/install-tools.sh

COPY yolo.sh /sandbox/yolo.sh
RUN ln -s /sandbox/yolo.sh /usr/local/bin/yolo

RUN chown -R 1000:1000 /sandbox/ 
USER 1000

COPY install-skills.sh /sandbox/install-skills.sh
RUN /sandbox/install-skills.sh
COPY entrypoint.sh /sandbox/entrypoint.sh

COPY claude-settings.json /sandbox/claude-settings-extra.json
COPY claude-config.json /sandbox/.claude.json
COPY claude-CLAUDE.md /sandbox/.claude/CLAUDE.md

# Copy custom skills into the image.
# To add a skill, create a subdirectory under sandbox/skills/
# with a SKILL.md file (and any supporting files)
COPY skills/ /sandbox/.claude/skills/

# Copy custom agents into the image.
# To add a agent, create a markdownfile under sandbox/agents/
COPY agents/ /sandbox/.claude/agents/

COPY claude-statusline.sh /sandbox/.claude/statusline.sh

COPY hooks/ /sandbox/.claude/hooks/

ENTRYPOINT ["/bin/bash"]