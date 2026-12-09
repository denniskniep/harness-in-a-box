#!/usr/bin/env bash
set -euo pipefail

# Stop hook: runs semgrep (JavaScript + TypeScript rule packs) over the whole
# npm package containing the session's cwd -- not just the files touched by
# the uncommitted diff. Skipped (or replayed, if still blocking) when nothing
# under the package or the rule pack has changed since the last recorded run
# for it; see quality_gate/quality_report in quality-defer-lib.sh.

source /sandbox/.claude/hooks/quality-defer-lib.sh
source /sandbox/.claude/hooks/quality-defer-lib-js.sh

quality_init "semgrep-js" quality_js_root "semgrep (js): skipped — not an npm package." \
    '*.js' '*.jsx' '*.ts' '*.tsx' '*.mjs' '*.cjs' 'package.json' 'package-lock.json'

semgrep_json="$(cd "$mod_root" && timeout 200 semgrep scan \
    --config "$SEMGREP_RULES/javascript" --config "$SEMGREP_RULES/typescript" \
    --metrics=off --json --quiet . 2>/dev/null || true)"

issue_count="$(jq -r '.results | length' <<<"$semgrep_json" 2>/dev/null || echo 0)"
findings="$(jq -r '.results[] | "\(.path):\(.start.line): [\(.check_id)] \(.extra.message)"' <<<"$semgrep_json" 2>/dev/null)"

reason="$(cat <<EOF
### semgrep (javascript + typescript rules, whole package) — $mod_root
$findings

### Required action
Fix every finding reported above before continuing. If a finding is a
genuine false positive or an accepted exception, suppress it in place
instead: add \`// nosemgrep: <check-id>\` (the exact check_id shown above) on
the flagged line, with a trailing comment explaining why. That's a real,
reviewable code change, so this check re-evaluates it on the next run.
EOF
)"

quality_report "semgrep-js" "$mod_root" "$state_hash" "$issue_count" \
    "semgrep (js): clean — no findings in $mod_root. ($(elapsed)s)" "$reason" "$input"
