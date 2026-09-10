#!/usr/bin/env bash
# Full-codebase counterpart to this directory's per-file PostToolUse/Stop hooks.
# Same tools (crap4go, golangci-lint, gosec, semgrep, gremlins), but scoped to
# every Go module found in the repo instead of one touched file/diff, so it can
# be run on demand via the /quality-check-go slash command.
set -uo pipefail

repo_root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
fail=0
section() { echo; echo "$1"; }

while IFS= read -r gomod; do
    mod_root="$(dirname "$gomod")"
    mod_root_real="$(realpath -m "$mod_root")"

    section "## $mod_root_real"

    section "### crap4go (whole module)"
    echo "Columns: Function/method name, Package, CC (cyclomatic complexity), Cov% (test coverage), CRAP (combines the two). CRAP 1-5 = clean, 5-30 = moderate (consider refactoring or more tests), 30+ = crappy (complex and under-tested)."
    echo "Required action: keep refining tests (or code) until every function is clean (1-5). Moderate is acceptable only as an exception with a one-line reason; 30+ is never acceptable."
    (cd "$mod_root" && timeout 120 crap4go) 2>&1

    section "### golangci-lint"
    echo "Required action: fix every issue reported below before continuing."
    lint_out="$(cd "$mod_root" && timeout 120 golangci-lint run ./... 2>&1)"
    echo "$lint_out"
    grep -qE '^\S+\.go:[0-9]+:[0-9]+:' <<<"$lint_out" && fail=1

    section "### gosec"
    echo "Required action: fix every security issue reported below before continuing."
    gosec_json="$(cd "$mod_root" && timeout 120 gosec -fmt=json -quiet ./... 2>/dev/null)"
    jq -r '.Issues[]? | "\(.file):\(.line): [\(.rule_id) \(.severity)] \(.details)"' <<<"$gosec_json" 2>/dev/null
    [[ "$(jq -r '.Issues | length' <<<"$gosec_json" 2>/dev/null || echo 0)" -gt 0 ]] && fail=1

    section "### semgrep"
    echo "Required action: fix every finding reported below before continuing."
    semgrep_json="$(cd "$mod_root" && timeout 120 semgrep scan --config "$SEMGREP_RULES/go" --metrics=off --json --quiet . 2>/dev/null)"
    jq -r '.results[]? | "\(.path):\(.start.line): [\(.check_id)] \(.extra.message)"' <<<"$semgrep_json" 2>/dev/null
    [[ "$(jq -r '.results | length' <<<"$semgrep_json" 2>/dev/null || echo 0)" -gt 0 ]] && fail=1

    section "### gremlins unleash (whole module, no --diff)"
    echo "Each line is [STATUS] [MUTATOR_TYPE] at file:line:column. Only these statuses are shown (via --output-statuses lct):"
    echo "- LIVED: a mutation survived — no test failed, meaning the test doesn't actually assert on this behavior. Fix by strengthening the test."
    echo "- NOT COVERED: no test even reaches this code — a plain coverage gap. Fix by adding coverage through tests."
    echo "- TIMED OUT: the test run for this mutation timed out — usually an infinite loop caused by the mutation, or too tight a --timeout-coefficient. Not blocking, but investigate if it recurs."
    echo "(KILLED/NOT VIABLE mutants are suppressed since they need no action.)"
    echo "Required action: every LIVED and NOT COVERED mutation below must be resolved — add or strengthen assertions until none remain."
    gremlins_out="$(cd "$mod_root" && timeout 280 gremlins unleash --timeout-coefficient=100 --output-statuses lct 2>&1)"
    echo "$gremlins_out"
    grep -qE '^(LIVED|NOT COVERED) ' <<<"$gremlins_out" && fail=1
done < <(find "$repo_root" -name go.mod -not -path '*/vendor/*')

section "---"
if [[ "$fail" -eq 0 ]]; then
    echo "RESULT: clean"
else
    echo "RESULT: issues found — see above"
fi
exit "$fail"
