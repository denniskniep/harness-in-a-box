#!/usr/bin/env bash
set -euo pipefail

# runs golangci-lint against the touched package and feeds the results back to
# Claude as additionalContext. Fires on any .go file (production or test) since
# editing either can introduce new lint issues in the package.

input="$(cat)"
file="$(jq -r '.tool_input.file_path // empty' <<<"$input")"

[[ "$file" == *.go ]] || exit 0
[[ -f "$file" ]] || exit 0

pkg_dir="$(cd "$(dirname "$file")" && pwd)"
gomod="$(cd "$pkg_dir" && go env GOMOD 2>/dev/null || true)"
[[ -n "$gomod" && "$gomod" != /dev/null ]] || exit 0

mod_root="$(dirname "$gomod")"
mod_root_real="$(realpath -m "$mod_root")"
rel_pkg="${pkg_dir#"$mod_root"/}"
mod_root_rel="$(realpath -m --relative-to="$PWD" "$mod_root_real")"
[[ "$mod_root_rel" == "." ]] && mod_root_rel="./"

start_ts=$(date +%s)
lint_out="$(cd "$mod_root" && timeout 60 golangci-lint run "./$rel_pkg" 2>&1 || true)"
elapsed=$(( $(date +%s) - start_ts ))

issue_count="$(grep -cE '^\S+\.go:[0-9]+:[0-9]+:' <<<"$lint_out" || true)"

context="$(cat <<EOF
### golangci-lint — $rel_pkg
$lint_out

### Required action
Fix every issue reported above before continuing.
EOF
)"

if [[ "$issue_count" -eq 0 ]]; then
    summary="golangci-lint ($rel_pkg): clean — no issues. [root: $mod_root_rel] (${elapsed}s)"
else
    summary="golangci-lint ($rel_pkg): $issue_count issue(s) — see context. [root: $mod_root_rel] (${elapsed}s)"
fi

jq -n --arg ctx "$context" --arg msg "$summary" \
    '{systemMessage: $msg, hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext: $ctx}}'
