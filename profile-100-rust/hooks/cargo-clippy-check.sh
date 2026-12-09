#!/usr/bin/env bash
set -euo pipefail

# Stop hook: runs cargo clippy over the whole Cargo workspace containing the
# session's cwd -- not just the crates touched by the uncommitted diff, so a
# cross-crate finding can't be missed. Skipped (or replayed, if still
# blocking) when nothing under the workspace has changed since the last
# recorded run for it; see quality_gate/quality_report in quality-defer-lib.sh.

source /sandbox/.claude/hooks/quality-defer-lib.sh
source /sandbox/.claude/hooks/quality-defer-lib-rust.sh

quality_init "cargo-clippy" quality_rust_cargo_root "cargo clippy: skipped — not a Cargo project." '*.rs' 'Cargo.toml' 'Cargo.lock'

lint_out="$(cd "$mod_root" && timeout 240 cargo clippy --workspace --all-targets --message-format=short 2>&1 || true)"
issue_count="$(grep -cE ':[0-9]+:[0-9]+: (warning|error)(\[[^]]+\])?: ' <<<"$lint_out" || true)"

reason="$(cat <<EOF
### cargo clippy (whole workspace) — $mod_root
$lint_out

### Required action
Fix every issue reported above before continuing. If a finding is a genuine
false positive or an accepted exception, suppress it in place instead of
fixing the code: add \`#[allow(clippy::<lint-name>)]\` (e.g.
\`#[allow(clippy::too_many_arguments)]\`) on the flagged item or statement,
with a trailing comment explaining why. That's a real, reviewable code
change, so this check re-evaluates it on the next run.
EOF
)"

quality_report "cargo-clippy" "$mod_root" "$state_hash" "$issue_count" \
    "cargo clippy: clean — no warnings in $mod_root. ($(elapsed)s)" "$reason" "$input"
