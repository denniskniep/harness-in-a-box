FROM openshell-sandbox-base

USER root

# -------------
# firecrawl-cli (https://github.com/firecrawl/firecrawl)
# -------------
RUN npm install -g firecrawl-cli

USER 1000

RUN /sandbox/.local/bin/claude plugin install firecrawl@claude-plugins-official

# knowledge-search-web agent depends on the firecrawl skills, so it only ships with this profile
COPY --chown=1000:1000 agents/knowledge-search-web.md /sandbox/.claude/agents/knowledge-search-web.md
RUN /sandbox/deactivate-agents.sh "knowledge-search-web"
