FROM openshell-sandbox-base

USER root

# semgrep, with the public rule pack cloned at build time so scans need zero
# network at runtime. Shared by any profile that depends on it (review, go, ...)
# via config.yaml's `profiles:` key.
RUN pip install semgrep && \
    git clone --depth 1 https://github.com/semgrep/semgrep-rules /sandbox/.semgrep-rules && \
    rm -rf /sandbox/.semgrep-rules/.github /sandbox/.semgrep-rules/stats /sandbox/.semgrep-rules/.pre-commit-config.yaml

# semgrep --config <dir> recursively parses every .yml/.yaml file as a rule config and
# hard-fails (exit 7) on the first one missing a top-level `rules:` key -- .semgrepignore
# does NOT prevent this, it only filters scan targets. .github/, stats/, and
# .pre-commit-config.yaml are the only non-rule yaml in this repo; *.test.yaml fixtures
# are already skipped by semgrep's own naming convention.
# --metrics=off alone only skips metrics reporting; semgrep separately calls home for a
# version check unless this is also disabled -- both must be off for a fully offline run.
ENV SEMGREP_SEND_METRICS=off
ENV SEMGREP_ENABLE_VERSION_CHECK=false

USER 1000
