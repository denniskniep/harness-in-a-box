#!/usr/bin/env bash
set -euo pipefail

# Emits the clean-architecture skill's guidance as hook context, ponytail-style
# persistence (see profile-000-begin/skills/clean-architecture/SKILL.md for the
# source of truth -- this script just re-serves its body, never duplicate the
# text here). Wired via SessionStart + SubagentStart in profile-000-begin's own
# claude-settings.json (always-on, like ponytail) so it survives /clear,
# /compact, and subagent spawns in every profile combination, not just
# profile-050-go/profile-070-java.

SKILL_MD="/sandbox/.claude/skills/clean-architecture/SKILL.md"
BODY="$(awk '/^---$/{n++; next} n>=2' "$SKILL_MD")"

EVENT="${1:-SessionStart}"
if [ "$EVENT" = "SubagentStart" ]; then
    jq -n --arg ev "$EVENT" --arg ctx "$BODY" \
        '{hookSpecificOutput: {hookEventName: $ev, additionalContext: $ctx}}'
else
    printf '%s\n' "$BODY"
fi
