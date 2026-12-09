#!/usr/bin/env bash
set -euo pipefail

# Stop hook: runs semgrep (Rust rule pack) over the whole Cargo workspace
# containing the session's cwd -- not just the files touched by the
# uncommitted diff. Skipped (or replayed, if still blocking) when nothing
# under the workspace or the rule pack has changed since the last recorded
# run for it; see quality_gate/quality_report in quality-defer-lib.sh.

source /sandbox/.claude/hooks/quality-defer-lib.sh
source /sandbox/.claude/hooks/quality-defer-lib-rust.sh

quality_init "semgrep-rust" quality_rust_cargo_root "semgrep (rust): skipped — not a Cargo project." '*.rs' 'Cargo.toml' 'Cargo.lock'

semgrep_json="$(cd "$mod_root" && timeout 180 semgrep scan --config "$SEMGREP_RULES/rust" --metrics=off --json --quiet . 2>/dev/null || true)"

issue_count="$(jq -r '.results | length' <<<"$semgrep_json" 2>/dev/null || echo 0)"
findings="$(jq -r '.results[] | "\(.path):\(.start.line): [\(.check_id)] \(.extra.message)"' <<<"$semgrep_json" 2>/dev/null)"

reason="$(cat <<EOF
### semgrep ($SEMGREP_RULES/rust, whole workspace) — $mod_root
$findings

### Required action
Fix every finding reported above before continuing. If a finding is a
genuine false positive or an accepted exception, suppress it in place
instead: add \`// nosemgrep: <check-id>\` (the exact check_id shown above) on
the flagged line, with a trailing comment explaining why. That's a real,
reviewable code change, so this check re-evaluates it on the next run.
EOF
)"

quality_report "semgrep-rust" "$mod_root" "$state_hash" "$issue_count" \
    "semgrep (rust): clean — no findings in $mod_root. ($(elapsed)s)" "$reason" "$input"
