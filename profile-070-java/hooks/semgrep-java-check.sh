#!/usr/bin/env bash
set -euo pipefail

# Stop hook: runs semgrep (full rule pack, unfiltered) over the whole Maven
# module containing the session's cwd -- not just the files touched by the
# uncommitted diff. Skipped (or replayed, if still blocking) when nothing
# under the module or the rule pack has changed since the last recorded run
# for it; see quality_gate/quality_report in quality-defer-lib.sh.

source /sandbox/.claude/hooks/quality-defer-lib.sh
source /sandbox/.claude/hooks/quality-defer-lib-java.sh

quality_init "semgrep-java" quality_maven_root "semgrep (java): skipped — not a Maven project." '*.java' 'pom.xml'

semgrep_json="$(cd "$mod_root" && timeout 180 semgrep scan --config "$SEMGREP_RULES" --metrics=off --json --quiet . 2>/dev/null || true)"

issue_count="$(jq -r '.results | length' <<<"$semgrep_json" 2>/dev/null || echo 0)"
findings="$(jq -r '.results[] | "\(.path):\(.start.line): [\(.check_id)] \(.extra.message)"' <<<"$semgrep_json" 2>/dev/null)"

reason="$(cat <<EOF
### semgrep ($SEMGREP_RULES, full rule pack, whole module) — $mod_root
$findings

### Required action
Fix every finding reported above before continuing. If a finding is a
genuine false positive or an accepted exception, suppress it in place
instead: add \`// nosemgrep: <check-id>\` (the exact check_id shown above) on
the flagged line, with a trailing comment explaining why. That's a real,
reviewable code change, so this check re-evaluates it on the next run.
EOF
)"

quality_report "semgrep-java" "$mod_root" "$state_hash" "$issue_count" \
    "semgrep (java): clean — no findings in $mod_root. ($(elapsed)s)" "$reason" "$input"
