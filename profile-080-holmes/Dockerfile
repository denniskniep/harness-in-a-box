FROM openshell-sandbox-base

USER root

# -------------
# HolmesGPT CLI (https://holmesgpt.dev/latest/installation/cli-installation/?tab=pipx)
# pipx pulls in system Python 3.12 as a dependency; holmesgpt requires
# Python <3.14, so pin it explicitly instead of letting PATH resolve to
# the uv-managed 3.14 interpreter.
# -------------
RUN apt-get update && apt-get install -y --no-install-recommends pipx \
    && rm -rf /var/lib/apt/lists/*

USER 1000

RUN pipx install holmesgpt --python /usr/bin/python3

COPY --chown=1000:1000 holmes-config.yaml /sandbox/.holmes/config.yaml
COPY --chown=1000:1000 holmes-model-list.yaml /sandbox/.holmes/model_list.yaml
