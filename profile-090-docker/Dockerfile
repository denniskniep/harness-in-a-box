FROM openshell-sandbox-base

USER root

# Docker CLI + Compose v2 (the daemon runs in the microVM, not here).
RUN apt-get update \
    && apt-get install -y --no-install-recommends docker.io docker-compose-v2 \
    && rm -rf /var/lib/apt/lists/*

# Distribution registry: the sandbox-side pull-through cache. A real file at a
# stable path so the network policy can allowlist exactly one binary.
RUN curl -fsSL https://github.com/distribution/distribution/releases/download/v3.1.3/registry_3.1.3_linux_amd64.tar.gz \
        | tar -xz -C /usr/local/bin registry
# One config per registry is written at container start from the uploaded map.

# Published-port watcher, started by pre-entrypoint.sh; a real file at a
# stable path so the network policy can allowlist exactly one interpreter.
COPY --chown=1000:1000 portwatch.py /sandbox/portwatch.py
