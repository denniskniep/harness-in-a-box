FROM openshell-sandbox-base

USER 1000

WORKDIR /sandbox

# -------------
# matt pocock skills (https://github.com/mattpocock/skills)
# -------------
# Baked in but deactivated: every profile layer is built regardless of whether
# its profile is active this run, so pre-entrypoint.sh re-enables them only
# when "matt" is actually selected. The skills share no common prefix (unlike
# gsd's), so record the names this install added and deactivate those instead.
RUN before="$(ls -1 /sandbox/.claude/skills)" && \
    npx skills@latest add mattpocock/skills --yes --global --agent claude-code && \
    : > /sandbox/.matt-skills && \
    for d in /sandbox/.claude/skills/*/; do \
        n="$(basename "$d")"; \
        printf '%s\n' "$before" | grep -qxF "$n" || echo "$n" >> /sandbox/.matt-skills; \
    done && \
    while IFS= read -r s; do /sandbox/deactivate-skills.sh "$s"; done < /sandbox/.matt-skills
