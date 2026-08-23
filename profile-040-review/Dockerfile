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

USER 1000

# Azure DevOps PR review skill (fetch PR comments, run /review, post findings back)
COPY --chown=1000:1000 skills/azdo-pr-review /sandbox/.claude/skills/azdo-pr-review
RUN /sandbox/deactivate-skills.sh "azdo-pr-review"

COPY --chown=1000:1000 pr-agent-config.toml /sandbox/pr-agent-config.toml