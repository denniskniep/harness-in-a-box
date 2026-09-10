#!/usr/bin/env bash
set -euo pipefail

# runs crap4go (CRAP score) against the touched package and feeds the results back to
# Claude as additionalContext. Fires on any .go file (production or test) since editing
# either changes the package's complexity/coverage numbers.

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
crap_out="$(cd "$mod_root" && timeout 60 crap4go -- "$rel_pkg" 2>&1 || true)"
elapsed=$(( $(date +%s) - start_ts ))

context="$(cat <<EOF
### crap4go (CRAP score) — $rel_pkg
Columns: Function/method name, Package, CC (cyclomatic complexity), Cov% (test coverage), CRAP (combines the two). CRAP 1-5 = clean, 5-30 = moderate (consider refactoring or more tests), 30+ = crappy (complex and under-tested).
$crap_out

### Required action
Keep refining these tests (or the code) until crap4go reports every function in this
package as clean (1-5). Moderate (5-30) is acceptable only as an exception, with a
one-line reason (e.g. an intentionally thin wrapper, generated code). 30+ is never
acceptable.
EOF
)"

crap_flagged="$(awk 'NF>=4 { score=$NF; if (score ~ /^[0-9.]+$/ && score+0 >= 5) c++ } END{print c+0}' <<<"$crap_out")"

if [[ "$crap_flagged" -eq 0 ]]; then
    summary="crap4go ($rel_pkg): clean — no moderate/crappy functions. [root: $mod_root_rel] (${elapsed}s)"
else
    summary="crap4go ($rel_pkg): $crap_flagged function(s) ≥ moderate CRAP — see context. [root: $mod_root_rel] (${elapsed}s)"
fi

jq -n --arg ctx "$context" --arg msg "$summary" \
    '{systemMessage: $msg, hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext: $ctx}}'
