FROM openshell-sandbox-base

USER root

# -------------
# firecrawl-cli (https://github.com/firecrawl/firecrawl)
# -------------
# 1.19.18 pairs with server v2.11.0; >=1.24 sends cloud-only search fields
# (toolDetail, alexandria) that the self-hosted API rejects with 400/403.
RUN npm install -g firecrawl-cli@1.19.18 \
    && ! grep -qE "toolDetail|alexandria" "$(npm root -g)/firecrawl-cli/dist/commands/search.js"

USER 1000

RUN /sandbox/.local/bin/claude plugin install firecrawl@claude-plugins-official

# knowledge-search-web agent depends on the firecrawl skills, so it only ships with this profile
COPY --chown=1000:1000 agents/knowledge-search-web.md /sandbox/.claude/agents/knowledge-search-web.md
RUN /sandbox/deactivate-agents.sh "knowledge-search-web"
