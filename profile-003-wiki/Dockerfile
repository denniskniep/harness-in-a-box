FROM openshell-sandbox-base

USER root

# -------------
# qmd (https://github.com/tobi/qmd)
# -------------
RUN npm install -g @tobilu/qmd

USER 1000

RUN /sandbox/.local/bin/claude plugin marketplace add tobi/qmd && \
    /sandbox/.local/bin/claude plugin install qmd@qmd && \
    qmd pull

# knowledge-search-local agent depends on qmd, so it only ships with this profile
COPY --chown=1000:1000 agents/knowledge-search-local.md /sandbox/.claude/agents/knowledge-search-local.md
RUN /sandbox/deactivate-agents.sh "knowledge-search-local"
