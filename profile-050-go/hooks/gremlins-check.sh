#!/usr/bin/env bash
set -euo pipefail

# Stop hook: runs gremlins unleash (mutation testing) over the whole Go
# module containing the session's cwd. Previously scoped via --diff HEAD,
# but that resets the moment the model commits -- a mutant introduced right
# before a commit would then never get analyzed -- so this always analyzes
# every mutant in the module. Skipped (or replayed, if still blocking) when
# nothing under the module has changed since the last recorded run for it;
# see quality_gate/quality_report in quality-defer-lib.sh.
#
# TIMED OUT mutants are only surfaced as a systemMessage -- they usually mean
# an infinite loop from the mutation or too tight a --timeout-coefficient,
# not something the model can reliably fix by iterating.

source /sandbox/.claude/hooks/quality-defer-lib.sh
source /sandbox/.claude/hooks/quality-defer-lib-go.sh

quality_init "gremlins" quality_go_mod_root "gremlins: skipped — not a Go module." '*.go' 'go.mod' 'go.sum'

gremlins_out="$(cd "$mod_root" && timeout 280 gremlins unleash --timeout-coefficient=100 --output-statuses lct 2>&1 || true)"

flagged="$(grep -cE '^(LIVED|NOT COVERED) ' <<<"$gremlins_out" || true)"
timed_out="$(grep -cE '^TIMED OUT ' <<<"$gremlins_out" || true)"

if [[ "$flagged" -eq 0 && "$timed_out" -gt 0 ]]; then
    quality_report_noise "gremlins" "$input" \
        "gremlins: $timed_out mutant(s) TIMED OUT (not blocking) — see: $gremlins_out [$mod_root] ($(elapsed)s)"
fi

reason="$(cat <<EOF
### gremlins unleash (mutation testing, whole module, LIVED/NOT COVERED/TIMED OUT only)
Each line is [STATUS] [MUTATOR_TYPE] at file:line:column. Only these statuses are shown (via --output-statuses lct):
- LIVED: a mutation survived — no test failed, meaning the test doesn't actually assert on this behavior. Fix by strengthening the test.
- NOT COVERED: no test even reaches this code — a plain coverage gap. Fix by adding coverage through tests.
- TIMED OUT: the test run for this mutation timed out — usually an infinite loop caused by the mutation, or too tight a --timeout-coefficient. Not blocking, but investigate if it recurs.
(KILLED/NOT VIABLE mutants are suppressed since they need no action.)
$gremlins_out

### Required action
Every LIVED and NOT COVERED mutation above must be resolved — add or strengthen
assertions until none remain. gremlins has no per-mutation suppression
comment; the only config-level exclusion is whole-file/package (via
\`exclude-files\` in its config), which is too coarse for a single accepted
mutant — so an individual LIVED/NOT COVERED finding is only cleared by
actually covering it.
EOF
)"

quality_report "gremlins" "$mod_root" "$state_hash" "$flagged" \
    "gremlins: clean — no LIVED/NOT COVERED mutants in $mod_root. ($(elapsed)s)" "$reason" "$input"
