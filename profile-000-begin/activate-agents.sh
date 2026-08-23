#!/usr/bin/env bash
set -euo pipefail

# Moves every agent under /sandbox/.claude/agents-deactivated whose filename
# starts with the given prefix into /sandbox/.claude/agents.
# Usable both as a Dockerfile RUN step and from pre-entrypoint.d scripts
# (e.g. a profile re-enabling its own agents when actually active this run).
prefix="${1:?Usage: ActivateAgents <prefix>}"
agents_dir="/sandbox/.claude/agents"
deactivated_dir="/sandbox/.claude/agents-deactivated"

mkdir -p "$agents_dir"
shopt -s nullglob
for f in "$deactivated_dir"/"$prefix"*.md; do
    mv "$f" "$agents_dir/"
done
