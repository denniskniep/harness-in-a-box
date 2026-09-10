#!/usr/bin/env bash
set -euo pipefail

# runs semgrep (full rule pack, unfiltered) against the touched file and feeds the
# results back to Claude as additionalContext. Fires on any .java file (production
# or test).

input="$(cat)"
file="$(jq -r '.tool_input.file_path // empty' <<<"$input")"

[[ "$file" == *.java ]] || exit 0
[[ "$file" == -* ]] && exit 0
[[ -f "$file" ]] || exit 0

file_real="$(realpath -m -- "$file")"
file_rel="$(realpath -m --relative-to="$PWD" -- "$file_real")"

start_ts=$(date +%s)
semgrep_json="$(timeout 60 semgrep scan --config "$SEMGREP_RULES" --metrics=off --json --quiet -- "$file" 2>/dev/null || true)"
elapsed=$(( $(date +%s) - start_ts ))

issue_count="$(jq -r '.results | length' <<<"$semgrep_json" 2>/dev/null || echo 0)"
findings="$(jq -r '.results[] | "\(.path):\(.start.line): [\(.check_id)] \(.extra.message)"' <<<"$semgrep_json" 2>/dev/null)"

context="$(cat <<EOF
### semgrep ($SEMGREP_RULES, full rule pack) — $file_rel
$findings

### Required action
Fix every finding reported above before continuing.
EOF
)"

if [[ "$issue_count" -eq 0 ]]; then
    summary="semgrep ($file_rel): clean — no findings. (${elapsed}s)"
else
    summary="semgrep ($file_rel): $issue_count finding(s) — see context. (${elapsed}s)"
fi

jq -n --arg ctx "$context" --arg msg "$summary" \
    '{systemMessage: $msg, hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext: $ctx}}'
