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


RUN npx skills add https://github.com/cloudflare/security-audit-skill \
   --skill security-audit \
   --yes --global --agent claude-code

RUN /sandbox/deactivate-skills.sh "security-audit"

# -------------
# lizard (clean-code/complexity perspective) for the pr-review skill.
# Static/source-only, so it works across languages with no per-project runtime
# needed. semgrep (security perspective) comes from the semgrep profile —
# see this dir's config.yaml.
# -------------
RUN pip install lizard

USER 1000

# Code review skill (multi-perspective /review over the on-disk diff, findings attached to
# .pr/review.json; no Azure DevOps calls of its own)
COPY --chown=1000:1000 skills/pr-review /sandbox/.claude/skills/pr-review
RUN /sandbox/deactivate-skills.sh "pr-review"

COPY --chown=1000:1000 pr-agent-config.toml /sandbox/pr-agent-config.toml