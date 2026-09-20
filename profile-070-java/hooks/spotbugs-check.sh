#!/usr/bin/env bash
set -euo pipefail

# Stop hook: runs SpotBugs (with the FindSecBugs security-pattern plugin)
# against the whole Maven module containing the session's cwd. SpotBugs
# analyzes bytecode, not source, so this always compiles and scans the whole
# module -- editing any class in the module can surface a new bug pattern.
# Skipped (or replayed, if still blocking) when nothing under the module has
# changed since the last recorded run for it; see quality_gate/quality_report
# in quality-defer-lib.sh.

source /sandbox/.claude/hooks/quality-defer-lib.sh
source /sandbox/.claude/hooks/quality-defer-lib-java.sh

quality_init "spotbugs" quality_maven_root "spotbugs: skipped — not a Maven project." '*.java' 'pom.xml'

sarif_file="$(mktemp /tmp/spotbugs-XXXXXX.sarif)"
_quality_add_exit_trap "rm -f '$sarif_file'"

(cd "$mod_root" && timeout 180 mvn -q -DskipTests compile) >/dev/null 2>&1 || true
spotbugs_out="$(cd "$mod_root" && timeout 120 spotbugs -textui \
    -pluginList "$SPOTBUGS_HOME/plugins/findsecbugs-plugin-${FINDSECBUGS_VERSION}.jar" \
    -sarif="$sarif_file" target/classes 2>&1 || true)"

issue_count="$(jq -r '[.runs[0].results[]?] | length' "$sarif_file" 2>/dev/null || echo 0)"
findings="$(jq -r '.runs[0].results[]? | "\(.locations[0].physicalLocation.artifactLocation.uri):\(.locations[0].physicalLocation.region.startLine // "?"): [\(.ruleId)] \(.message.text)"' "$sarif_file" 2>/dev/null)"

reason="$(cat <<EOF
### spotbugs + find-sec-bugs (whole module) — $mod_root
$findings

### Required action
Fix every security issue reported above before continuing. If a finding is a
genuine false positive or an accepted risk, suppress it in place instead: add
\`@SuppressFBWarnings(value = "<BUG_ID>", justification = "...")\` (the exact
ruleId shown above) on the flagged method/field, or add a matching entry to
the module's SpotBugs excludeFilter.xml with a comment. Either is a real,
reviewable code/config change, so this check re-evaluates it on the next run.
EOF
)"

quality_report "spotbugs" "$mod_root" "$state_hash" "$issue_count" \
    "spotbugs: clean — no issues in $mod_root. ($(elapsed)s)" "$reason" "$input"
