#!/usr/bin/env bash
set -euo pipefail

# Sets skillOverrides[<skill>]="on" for the skill under
# /sandbox/.claude/skills named exactly <prefix>, or -- when no directory has
# that exact name -- for every skill whose name starts with <prefix>.
# Usable both as a Dockerfile RUN step and from pre-entrypoint.d scripts
# (e.g. a profile re-enabling its own skills when actually active this run).
prefix="${1:?Usage: ActivateSkills <prefix>}"
settings="/sandbox/.claude/settings.json"
skills_dir="/sandbox/.claude/skills"

names=()
if [ -d "$skills_dir/$prefix" ]; then
    names=("$prefix")
else
    for d in "$skills_dir"/"$prefix"*/; do
        [ -d "$d" ] && names+=("$(basename "$d")")
    done
fi
[ ${#names[@]} -eq 0 ] && exit 0

mkdir -p "$(dirname "$settings")"
[ -f "$settings" ] || echo '{}' > "$settings"
overrides="$(jq -n --args '$ARGS.positional | map({(.): "on"}) | add' "${names[@]}")"

tmp="$(mktemp)"
jq --argjson ov "$overrides" '.skillOverrides = ((.skillOverrides // {}) + $ov)' "$settings" > "$tmp"
mv "$tmp" "$settings"
