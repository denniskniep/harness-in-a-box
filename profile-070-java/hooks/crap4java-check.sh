#!/usr/bin/env bash
set -euo pipefail

# runs crap4java (CRAP score) against the touched file and feeds the results back to
# Claude as additionalContext. Fires on any .java file (production or test) since
# editing either changes the class's complexity/coverage numbers. Unlike crap4go,
# crap4java drives its own `mvn test` + jacoco run internally, so a run can take as
# long as the module's test suite -- hence the longer timeouts vs. the Go hooks.

input="$(cat)"
file="$(jq -r '.tool_input.file_path // empty' <<<"$input")"

[[ "$file" == *.java ]] || exit 0
[[ -f "$file" ]] || exit 0

pom_dir="$(cd "$(dirname "$file")" && pwd)"
while [[ "$pom_dir" != "/" && ! -f "$pom_dir/pom.xml" ]]; do
    pom_dir="$(dirname "$pom_dir")"
done
[[ -f "$pom_dir/pom.xml" ]] || exit 0

mod_root="$pom_dir"
mod_root_real="$(realpath -m "$mod_root")"
rel_file="${file#"$mod_root"/}"
mod_root_rel="$(realpath -m --relative-to="$PWD" "$mod_root_real")"
[[ "$mod_root_rel" == "." ]] && mod_root_rel="./"

start_ts=$(date +%s)
crap_out="$(cd "$mod_root" && timeout 240 crap4java "$rel_file" 2>&1 || true)"
elapsed=$(( $(date +%s) - start_ts ))

context="$(cat <<EOF
### crap4java (CRAP score) — $rel_file
Columns: Method, Class, CC (cyclomatic complexity), Cov% (test coverage), CRAP (combines the two). CRAP 1-5 = clean, 5-30 = moderate (consider refactoring or more tests), 30+ = crappy (complex and under-tested).
$crap_out

### Required action
Keep refining these tests (or the code) until crap4java reports every method in this
class as clean (1-5). Moderate (5-30) is acceptable only as an exception, with a
one-line reason (e.g. an intentionally thin wrapper, generated code). 30+ is never
acceptable.
EOF
)"

crap_flagged="$(awk 'NF>=4 { score=$NF; if (score ~ /^[0-9.]+$/ && score+0 >= 5) c++ } END{print c+0}' <<<"$crap_out")"

if [[ "$crap_flagged" -eq 0 ]]; then
    summary="crap4java ($rel_file): clean — no moderate/crappy methods. [root: $mod_root_rel] (${elapsed}s)"
else
    summary="crap4java ($rel_file): $crap_flagged method(s) ≥ moderate CRAP — see context. [root: $mod_root_rel] (${elapsed}s)"
fi

jq -n --arg ctx "$context" --arg msg "$summary" \
    '{systemMessage: $msg, hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext: $ctx}}'
