#!/usr/bin/env bash
set -euo pipefail

# Stop hook: runs gosec (Go security checker) over the whole Go module
# containing the session's cwd -- not just the packages touched by the
# uncommitted diff. Skipped (or replayed, if still blocking) when nothing
# under the module has changed since the last recorded run for it; see
# quality_gate/quality_report in quality-defer-lib.sh.

source /sandbox/.claude/hooks/quality-defer-lib.sh
source /sandbox/.claude/hooks/quality-defer-lib-go.sh

quality_init "gosec" quality_go_mod_root "gosec: skipped — not a Go module." '*.go' 'go.mod' 'go.sum'

gosec_json="$(cd "$mod_root" && timeout 180 gosec -fmt=json -quiet ./... 2>/dev/null || true)"

issue_count="$(jq -r '.Issues | length' <<<"$gosec_json" 2>/dev/null || echo 0)"
findings="$(jq -r '.Issues[] | "\(.file):\(.line): [\(.rule_id) \(.severity)] \(.details)"' <<<"$gosec_json" 2>/dev/null)"

reason="$(cat <<EOF
### gosec (whole module) — $mod_root
$findings

### Required action
Fix every security issue reported above before continuing. If a finding is a
genuine false positive or an accepted risk, suppress it in place instead:
add \`#nosec G<rule-number>\` (e.g. \`#nosec G304\`) on the flagged line, with
a trailing \`--\` comment explaining why. That's a real, reviewable code
change, so this check re-evaluates it on the next run.
EOF
)"

quality_report "gosec" "$mod_root" "$state_hash" "$issue_count" \
    "gosec: clean — no issues in $mod_root. ($(elapsed)s)" "$reason" "$input"
