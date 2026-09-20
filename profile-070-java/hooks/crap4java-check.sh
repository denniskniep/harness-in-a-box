#!/usr/bin/env bash
set -euo pipefail

# Stop hook: runs crap4java (CRAP score) over the whole Maven module
# containing the session's cwd -- not just the files touched by the
# uncommitted diff, since coverage-derived scores can shift for untouched
# methods too. crap4java drives its own `mvn test` + jacoco run internally,
# so a run can take as long as the module's test suite. Skipped (or
# replayed, if still blocking) when nothing under the module has changed
# since the last recorded run for it; see quality_gate/quality_report in
# quality-defer-lib.sh.

source /sandbox/.claude/hooks/quality-defer-lib.sh
source /sandbox/.claude/hooks/quality-defer-lib-java.sh

quality_init "crap4java" quality_maven_root "crap4java: skipped — not a Maven project." '*.java' 'pom.xml'

crap_out="$(cd "$mod_root" && timeout 280 crap4java 2>&1 || true)"

crap_flagged="$(awk 'NF>=4 { score=$NF; if (score ~ /^[0-9.]+$/ && score+0 >= 5) c++ } END{print c+0}' <<<"$crap_out")"

reason="$(cat <<EOF
### crap4java (CRAP score, whole module) — $mod_root
Columns: Method, Class, CC (cyclomatic complexity), Cov% (test coverage), CRAP (combines the two). CRAP 1-5 = clean, 5-30 = moderate (consider refactoring or more tests), 30+ = crappy (complex and under-tested).
$crap_out

### Required action
Keep refining these tests (or the code) until crap4java reports every method in this
module as clean (1-5). crap4java has no suppression mechanism at all (it's a
metric, not a linter) — a moderate/crappy score can only be cleared by
actually lowering complexity or adding coverage, not by annotation or config.

EOF
)"

quality_report "crap4java" "$mod_root" "$state_hash" "$crap_flagged" \
    "crap4java: clean — no moderate/crappy methods in $mod_root. ($(elapsed)s)" "$reason" "$input"
