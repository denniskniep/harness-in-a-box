#!/usr/bin/env bash
set -euo pipefail

# Stop hook: runs cargo audit (RustSec) over the whole Cargo workspace
# containing the session's cwd, using the advisory DB baked into the image at
# build time (--no-fetch), so the check needs no network. Skipped (or
# replayed, if still blocking) when nothing under the workspace has changed
# since the last recorded run for it; see quality_gate/quality_report in
# quality-defer-lib.sh.

source /sandbox/.claude/hooks/quality-defer-lib.sh
source /sandbox/.claude/hooks/quality-defer-lib-rust.sh

quality_init "cargo-audit" quality_rust_cargo_root "cargo audit: skipped — not a Cargo project." '*.rs' 'Cargo.toml' 'Cargo.lock'

audit_json="$(cd "$mod_root" && timeout 180 cargo audit --no-fetch --db /sandbox/.cargo/advisory-db --json 2>/dev/null || true)"

# No JSON means cargo audit couldn't run (most often a missing Cargo.lock or
# advisory DB): surface it as non-blocking noise instead of falsely reporting
# "clean".
if [[ -z "$audit_json" ]]; then
    quality_report_noise "cargo-audit" "$input" \
        "cargo audit: produced no report (needs Cargo.lock?) — skipped. [$mod_root] ($(elapsed)s)"
fi

issue_count="$(jq -r '.vulnerabilities.count // (.vulnerabilities.list | length) // 0' <<<"$audit_json" 2>/dev/null || echo 0)"
findings="$(jq -r '.vulnerabilities.list[]? | "\(.advisory.id) [\(.package.name) \(.package.version)] \(.advisory.title)"' <<<"$audit_json" 2>/dev/null)"

reason="$(cat <<EOF
### cargo audit (whole workspace) — $mod_root
$findings

### Required action
Fix every vulnerable dependency reported above before continuing (upgrade
it, or replace it). If an advisory is a genuine false positive or an
accepted risk, suppress it in place instead: add its id to
\`[advisories] ignore = ["RUSTSEC-YYYY-NNNN"]\` in \`.cargo/audit.toml\`,
with a comment explaining why.
EOF
)"

quality_report "cargo-audit" "$mod_root" "$state_hash" "$issue_count" \
    "cargo audit: clean — no vulnerable dependencies in $mod_root. ($(elapsed)s)" "$reason" "$input"
