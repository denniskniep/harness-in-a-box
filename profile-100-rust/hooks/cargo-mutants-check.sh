#!/usr/bin/env bash
set -euo pipefail

# Stop hook: runs cargo mutants (mutation testing) over the whole Cargo
# workspace containing the session's cwd. Skipped (or replayed, if still
# blocking) when nothing under the workspace has changed since the last
# recorded run for it; see quality_gate/quality_report in quality-defer-lib.sh.
#
# TIMEOUT mutants are only surfaced as a systemMessage -- they usually mean an
# infinite loop from the mutation, not something the model can reliably fix by
# iterating. A run that produced no result at all (build/test failure) is
# likewise non-blocking noise rather than a false "clean".

source /sandbox/.claude/hooks/quality-defer-lib.sh
source /sandbox/.claude/hooks/quality-defer-lib-rust.sh

quality_init "cargo-mutants" quality_rust_cargo_root "cargo mutants: skipped — not a Cargo project." '*.rs' 'Cargo.toml' 'Cargo.lock'

mutants_out="$(cd "$mod_root" && timeout 280 cargo mutants 2>&1 || true)"

missed="$(grep -cE '^MISSED ' <<<"$mutants_out" || true)"
timed_out="$(grep -cE '^TIMEOUT ' <<<"$mutants_out" || true)"

if [[ "$missed" -eq 0 && "$timed_out" -gt 0 ]]; then
    quality_report_noise "cargo-mutants" "$input" \
        "cargo mutants: $timed_out mutant(s) TIMED OUT (not blocking) — see: $mutants_out [$mod_root] ($(elapsed)s)"
fi

if [[ "$missed" -eq 0 && "$timed_out" -eq 0 ]] && ! grep -q 'mutants tested' <<<"$mutants_out"; then
    quality_report_noise "cargo-mutants" "$input" \
        "cargo mutants: run produced no result (build/test failure?) — not blocking. [$mod_root] ($(elapsed)s)" "$mutants_out"
fi

flagged="$(grep -E '^(MISSED|TIMEOUT) ' <<<"$mutants_out" || true)"

reason="$(cat <<EOF
### cargo mutants (mutation testing, whole workspace)
Each line is [STATUS] file:line:col: mutation.
- MISSED: a mutation survived — no test failed, meaning the test doesn't actually assert on this behavior. Fix by strengthening the test.
- TIMEOUT: the test run for this mutation timed out — usually an infinite loop caused by the mutation. Not blocking, but investigate if it recurs.
(CAUGHT/UNVIABLE mutants are suppressed since they need no action.)
$flagged

### Required action
Every MISSED mutation above must be resolved — add or strengthen assertions
until none remain. For an individually accepted mutant, annotate the function
with \`#[cfg_attr(test, mutants::skip)]\` (requires the \`mutants\` crate) or
exclude it via \`exclude_globs\`/\`exclude_re\` in \`.cargo/mutants.toml\`.
EOF
)"

quality_report "cargo-mutants" "$mod_root" "$state_hash" "$missed" \
    "cargo mutants: clean — no MISSED mutants in $mod_root. ($(elapsed)s)" "$reason" "$input"
