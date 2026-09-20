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

# init-review: global command to validate the cwd checkout, pull PR review
# comments into .pr/review.json, and merge (--no-commit) the PR's source
# branch, ready for the pr-review skill to take over.
COPY init-review.sh /sandbox/init-review.sh
RUN chmod 755 /sandbox/init-review.sh && \
    ln -s /sandbox/init-review.sh /usr/local/bin/init-review

# save-review: global command to post NEW findings from .pr/review.json back to the PR,
# skipping any finding whose text already matches an existing PR comment.
COPY save-review.sh /sandbox/save-review.sh
RUN chmod 755 /sandbox/save-review.sh && \
    ln -s /sandbox/save-review.sh /usr/local/bin/save-review

USER 1000

# Code review skill (multi-perspective /review over the on-disk diff, findings attached to
# .pr/review.json; no Azure DevOps calls of its own)
COPY --chown=1000:1000 skills/pr-review /sandbox/.claude/skills/pr-review
RUN /sandbox/deactivate-skills.sh "pr-review"

COPY --chown=1000:1000 pr-agent-config.toml /sandbox/pr-agent-config.toml