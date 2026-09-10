#!/usr/bin/env bash
# Full-codebase counterpart to this directory's per-file PostToolUse/Stop hooks.
# Same tools (crap4java, semgrep, spotbugs, pitest), but scoped to every Maven
# module found in the repo instead of one touched file/diff, so it can be run
# on demand via the /quality-check-java slash command.
set -uo pipefail

repo_root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
fail=0
section() { echo; echo "$1"; }

while IFS= read -r pom; do
    mod_root="$(dirname "$pom")"
    mod_root_real="$(realpath -m "$mod_root")"

    section "## $mod_root_real"

    section "### crap4java (whole module — no args analyzes all files under src/)"
    echo "Columns: Method, Class, CC (cyclomatic complexity), Cov% (test coverage), CRAP (combines the two). CRAP 1-5 = clean, 5-30 = moderate (consider refactoring or more tests), 30+ = crappy (complex and under-tested)."
    echo "Required action: keep refining tests (or code) until every method is clean (1-5). Moderate is acceptable only as an exception with a one-line reason; 30+ is never acceptable."
    (cd "$mod_root" && timeout 240 crap4java) 2>&1

    section "### semgrep (full rule pack, unfiltered)"
    echo "Required action: fix every finding reported below before continuing."
    semgrep_json="$(cd "$mod_root" && timeout 120 semgrep scan --config "$SEMGREP_RULES" --metrics=off --json --quiet . 2>/dev/null)"
    jq -r '.results[]? | "\(.path):\(.start.line): [\(.check_id)] \(.extra.message)"' <<<"$semgrep_json" 2>/dev/null
    [[ "$(jq -r '.results | length' <<<"$semgrep_json" 2>/dev/null || echo 0)" -gt 0 ]] && fail=1

    section "### spotbugs + find-sec-bugs"
    echo "Required action: fix every security issue reported below before continuing."
    sarif_file="$(mktemp /tmp/spotbugs-XXXXXX.sarif)"
    (cd "$mod_root" && timeout 180 mvn -q -DskipTests compile) >/dev/null 2>&1
    (cd "$mod_root" && timeout 120 spotbugs -textui \
        -pluginList "$SPOTBUGS_HOME/plugins/findsecbugs-plugin-${FINDSECBUGS_VERSION}.jar" \
        -sarif="$sarif_file" target/classes) 2>&1
    jq -r '.runs[0].results[]? | "\(.locations[0].physicalLocation.artifactLocation.uri):\(.locations[0].physicalLocation.region.startLine // "?"): [\(.ruleId)] \(.message.text)"' "$sarif_file" 2>/dev/null
    [[ "$(jq -r '[.runs[0].results[]?] | length' "$sarif_file" 2>/dev/null || echo 0)" -gt 0 ]] && fail=1
    rm -f "$sarif_file"

    section "### pitest mutationCoverage (whole module, no targetClasses scoping)"
    pit_out="$(cd "$mod_root" && timeout 280 mvn -q -DwithHistory -DoutputFormats=XML -DtimestampedReports=false \
        test-compile org.pitest:pitest-maven:mutationCoverage 2>&1)"
    echo "$pit_out"
    mutations_xml="$(find "$mod_root/target" -maxdepth 3 -name mutations.xml 2>/dev/null | head -1)"
    if [[ -n "$mutations_xml" ]]; then
        echo "Each line is STATUS class(sourceFile):line [mutator]. Only SURVIVED/NO_COVERAGE are shown here:"
        echo "- SURVIVED: a mutation survived — no test failed, meaning the test doesn't actually assert on this behavior. Fix by strengthening the test."
        echo "- NO_COVERAGE: no test even reaches this code — a plain coverage gap. Fix by adding coverage through tests."
        echo "(KILLED/NON_VIABLE mutants are suppressed since they need no action; TIMED_OUT/MEMORY_ERROR/RUN_ERROR are tooling noise and omitted here too.)"
        echo "Required action: every SURVIVED and NO_COVERAGE mutation below must be resolved — add or strengthen assertions until none remain."
        report="$(python3 - "$mutations_xml" <<'PY'
import sys
import xml.etree.ElementTree as ET

root = ET.parse(sys.argv[1]).getroot()
wanted = {"SURVIVED", "NO_COVERAGE"}
for m in root.findall("mutation"):
    status = m.get("status", "UNKNOWN")
    if status not in wanted:
        continue
    src = m.findtext("sourceFile") or "?"
    line = m.findtext("lineNumber") or "?"
    mclass = m.findtext("mutatedClass") or "?"
    mutator = (m.findtext("mutator") or "?").rsplit(".", 1)[-1]
    print(f"{status} {mclass}({src}):{line} [{mutator}]")
PY
)"
        echo "$report"
        [[ -n "$report" ]] && fail=1
    fi
done < <(find "$repo_root" -name pom.xml -not -path '*/target/*')

section "---"
if [[ "$fail" -eq 0 ]]; then
    echo "RESULT: clean"
else
    echo "RESULT: issues found — see above"
fi
exit "$fail"
