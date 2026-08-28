FROM openshell-sandbox-base

USER root

# -------------
# open-codereview.ai
# -------------
RUN npm install -g @alibaba-group/open-code-review

# -------------
# https://github.com/The-PR-Agent/pr-agent
# -------------
RUN pip install "git+https://github.com/The-PR-Agent/pr-agent.git@v0.41.1"

# -------------
# semgrep (security perspective) + lizard (clean-code/complexity perspective)
# for the azdo-pr-review skill. Both are static/source-only, so they work across
# languages with no per-project runtime needed. The semgrep rule pack is cloned
# at build time and metrics are disabled so `semgrep` needs zero network at
# review time (the sandbox's runtime network policy only allowlists Azure DevOps
# and Anthropic — see policy.yaml).
# -------------
RUN pip install semgrep lizard && \
    git clone --depth 1 https://github.com/semgrep/semgrep-rules /sandbox/.semgrep-rules && \
    rm -rf /sandbox/.semgrep-rules/.github /sandbox/.semgrep-rules/stats /sandbox/.semgrep-rules/.pre-commit-config.yaml
# semgrep --config <dir> recursively parses every .yml/.yaml file as a rule config and
# hard-fails (exit 7) on the first one missing a top-level `rules:` key — .semgrepignore
# does NOT prevent this, it only filters scan targets. .github/, stats/, and
# .pre-commit-config.yaml are the only non-rule yaml in this repo; *.test.yaml fixtures
# are already skipped by semgrep's own naming convention.
# --metrics=off alone only skips metrics reporting; semgrep separately calls home for a
# version check unless this is also disabled — both must be off for a fully offline run.
ENV SEMGREP_SEND_METRICS=off
ENV SEMGREP_ENABLE_VERSION_CHECK=false

USER 1000

# Azure DevOps PR review skill (fetch PR comments, run /review, post findings back)
COPY --chown=1000:1000 skills/azdo-pr-review /sandbox/.claude/skills/azdo-pr-review
RUN /sandbox/deactivate-skills.sh "azdo-pr-review"

COPY --chown=1000:1000 pr-agent-config.toml /sandbox/pr-agent-config.toml