#!/usr/bin/env bash
set -euo pipefail

# Stop hook: runs crap4go (CRAP score) over the whole Go module containing
# the session's cwd -- not just the packages touched by the uncommitted
# diff, since coverage-derived scores can shift for untouched functions too.
# Skipped (or replayed, if still blocking) when nothing under the module has
# changed since the last recorded run for it; see quality_gate/quality_report
# in quality-defer-lib.sh.

source /sandbox/.claude/hooks/quality-defer-lib.sh
source /sandbox/.claude/hooks/quality-defer-lib-go.sh

quality_init "crap4go" quality_go_mod_root "crap4go: skipped — not a Go module." '*.go' 'go.mod' 'go.sum'

crap_out="$(cd "$mod_root" && timeout 180 crap4go 2>&1 || true)"

crap_flagged="$(awk 'NF>=4 { score=$NF; if (score ~ /^[0-9.]+$/ && score+0 >= 5) c++ } END{print c+0}' <<<"$crap_out")"

reason="$(cat <<EOF
### crap4go (CRAP score, whole module) — $mod_root
Columns: Function/method name, Package, CC (cyclomatic complexity), Cov% (test coverage), CRAP (combines the two). CRAP 1-5 = clean, 5-30 = moderate (consider refactoring or more tests), 30+ = crappy (complex and under-tested).
$crap_out

### Required action
Keep refining these tests (or the code) until crap4go reports every function in this
module as clean (1-5). crap4go has no suppression mechanism at all (it's a
metric, not a linter) — a moderate/crappy score can only be cleared by
actually lowering complexity or adding coverage, not by annotation or config.

EOF
)"

quality_report "crap4go" "$mod_root" "$state_hash" "$crap_flagged" \
    "crap4go: clean — no moderate/crappy functions in $mod_root. ($(elapsed)s)" "$reason" "$input"
