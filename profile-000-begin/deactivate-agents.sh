#!/usr/bin/env bash
set -euo pipefail

# Moves every agent under /sandbox/.claude/agents whose filename starts with
# the given prefix into /sandbox/.claude/agents-deactivated.
# Usable both as a Dockerfile RUN step (a profile layer is always baked in
# regardless of whether the profile is active this run) and from
# pre-entrypoint.d scripts.
prefix="${1:?Usage: DeactivateAgents <prefix>}"
agents_dir="/sandbox/.claude/agents"
deactivated_dir="/sandbox/.claude/agents-deactivated"

mkdir -p "$deactivated_dir"
shopt -s nullglob
for f in "$agents_dir"/"$prefix"*.md; do
    mv "$f" "$deactivated_dir/"
done
