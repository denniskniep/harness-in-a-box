#!/usr/bin/env bash
set -euo pipefail

# runs SpotBugs (with the FindSecBugs security-pattern plugin) against the
# touched module and feeds the results back to Claude as additionalContext.
# Fires on any .java file (production or test) since editing either can
# introduce a new bug pattern in the module's compiled classes. SpotBugs
# analyzes bytecode, not source, so this compiles the module first.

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

sarif_file="$(mktemp /tmp/spotbugs-XXXXXX.sarif)"
trap 'rm -f "$sarif_file"' EXIT

start_ts=$(date +%s)
(cd "$mod_root" && timeout 120 mvn -q -DskipTests compile) >/dev/null 2>&1 || true
spotbugs_out="$(cd "$mod_root" && timeout 60 spotbugs -textui \
    -pluginList "$SPOTBUGS_HOME/plugins/findsecbugs-plugin-${FINDSECBUGS_VERSION}.jar" \
    -sarif="$sarif_file" target/classes 2>&1 || true)"
elapsed=$(( $(date +%s) - start_ts ))

issue_count="$(jq -r '[.runs[0].results[]?] | length' "$sarif_file" 2>/dev/null || echo 0)"
findings="$(jq -r '.runs[0].results[]? | "\(.locations[0].physicalLocation.artifactLocation.uri):\(.locations[0].physicalLocation.region.startLine // "?"): [\(.ruleId)] \(.message.text)"' "$sarif_file" 2>/dev/null)"

context="$(cat <<EOF
### spotbugs + find-sec-bugs — $mod_root_real
$findings

### Required action
Fix every security issue reported above before continuing.
EOF
)"

if [[ "$issue_count" -eq 0 ]]; then
    summary="spotbugs ($mod_root_real): clean — no issues. (${elapsed}s)"
else
    summary="spotbugs ($mod_root_real): $issue_count issue(s) — see context. (${elapsed}s)"
fi

jq -n --arg ctx "$context" --arg msg "$summary" \
    '{systemMessage: $msg, hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext: $ctx}}'
