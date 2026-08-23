#!/usr/bin/env bash
set -euo pipefail

# Sets skillOverrides[<skill>]="on" for every skill under
# /sandbox/.claude/skills whose name starts with the given prefix.
# Usable both as a Dockerfile RUN step and from pre-entrypoint.d scripts
# (e.g. a profile re-enabling its own skills when actually active this run).
prefix="${1:?Usage: ActivateSkills <prefix>}"
settings="/sandbox/.claude/settings.json"
skills_dir="/sandbox/.claude/skills"

names=()
for d in "$skills_dir"/"$prefix"*/; do
    [ -d "$d" ] && names+=("$(basename "$d")")
done
[ ${#names[@]} -eq 0 ] && exit 0

mkdir -p "$(dirname "$settings")"
[ -f "$settings" ] || echo '{}' > "$settings"
overrides="$(jq -n --args '$ARGS.positional | map({(.): "on"}) | add' "${names[@]}")"

tmp="$(mktemp)"
jq --argjson ov "$overrides" '.skillOverrides = ((.skillOverrides // {}) + $ov)' "$settings" > "$tmp"
mv "$tmp" "$settings"
