#!/usr/bin/env bash
set -euo pipefail

# Stop hook: runs PIT (https://pitest.org) mutation testing over the whole
# Maven module containing the session's cwd, the Java analog of
# profile-050-go's gremlins-check.sh. Previously scoped via -DtargetClasses
# to the uncommitted diff's changed classes, but that resets the moment the
# model commits -- a mutant introduced right before a commit would then
# never get analyzed -- so this always considers every class in the module.
# -DwithHistory is kept as a pure speed optimization: it doesn't skip
# analyzing any mutant, it only reuses already-known-safe verdicts for
# mutants whose covering tests haven't changed.
#
# Skipped (or replayed, if still blocking) when nothing under the module has
# changed since the last recorded run for it; see quality_gate/quality_report
# in quality-defer-lib.sh.
#
# Still-SURVIVED/NO_COVERAGE mutants block the stop. TIMED_OUT/MEMORY_ERROR/
# RUN_ERROR mutants are only surfaced as a systemMessage -- they're usually
# tooling/timeout noise, not something the model can reliably fix by
# iterating.

source /sandbox/.claude/hooks/quality-defer-lib.sh
source /sandbox/.claude/hooks/quality-defer-lib-java.sh

quality_init "pitest" quality_maven_root "pitest: skipped — not a Maven project." '*.java' 'pom.xml'

pit_out="$(cd "$mod_root" && timeout 280 mvn -q -DwithHistory -DoutputFormats=XML -DtimestampedReports=false \
    test-compile org.pitest:pitest-maven:mutationCoverage 2>&1 || true)"

mutations_xml="$(find "$mod_root/target" -maxdepth 3 -name mutations.xml 2>/dev/null | head -1)"

if [[ -z "$mutations_xml" ]]; then
    quality_report_noise "pitest" "$input" \
        "pitest: no mutations.xml produced — mvn run may have failed. [$mod_root] ($(elapsed)s)" \
        "### pitest mvn output
$pit_out"
fi

report="$(python3 - "$mutations_xml" <<'PY'
import sys
import xml.etree.ElementTree as ET

path = sys.argv[1]
try:
    root = ET.parse(path).getroot()
except Exception:
    sys.exit(0)

wanted = {"SURVIVED", "NO_COVERAGE", "TIMED_OUT", "MEMORY_ERROR", "RUN_ERROR"}
for m in root.findall("mutation"):
    status = m.get("status", "UNKNOWN")
    if status not in wanted:
        continue
    src = m.findtext("sourceFile") or "?"
    line = m.findtext("lineNumber") or "?"
    mclass = m.findtext("mutatedClass") or "?"
    mutator = (m.findtext("mutator") or "?").rsplit(".", 1)[-1]
    desc = (m.findtext("description") or "").strip()
    print(f"{status} {mclass}({src}):{line} [{mutator}] {desc}")
PY
)"

flagged="$(grep -cE '^(SURVIVED|NO_COVERAGE) ' <<<"$report" || true)"
non_blocking="$(grep -cE '^(TIMED_OUT|MEMORY_ERROR|RUN_ERROR) ' <<<"$report" || true)"

if [[ "$flagged" -eq 0 && "$non_blocking" -gt 0 ]]; then
    quality_report_noise "pitest" "$input" \
        "pitest: $non_blocking mutant(s) TIMED_OUT/MEMORY_ERROR/RUN_ERROR (not blocking) — see: $report [$mod_root] ($(elapsed)s)"
fi

reason="$(cat <<EOF
### pitest mutationCoverage (mutation testing, whole module, SURVIVED/NO_COVERAGE/TIMED_OUT/MEMORY_ERROR/RUN_ERROR only)
Each line is STATUS class(sourceFile):line [mutator] description.
- SURVIVED: a mutation survived — no test failed, meaning the test doesn't actually assert on this behavior. Fix by strengthening the test.
- NO_COVERAGE: no test even reaches this code — a plain coverage gap. Fix by adding coverage through tests.
- TIMED_OUT/MEMORY_ERROR/RUN_ERROR: tooling issue running the mutant, usually caused by an infinite loop from the mutation. Not blocking, but investigate if it recurs.
(KILLED/NON_VIABLE mutants are suppressed since they need no action.)
$report

### Required action
Every SURVIVED and NO_COVERAGE mutation above must be resolved — add or strengthen
assertions until none remain. PIT has no per-mutation suppression comment;
the only exclusion is whole-class/whole-method, via \`<excludedClasses>\` /
\`<excludedMethods>\` in the pitest-maven plugin config in pom.xml — too coarse
for a single accepted mutant, and only appropriate for e.g. generated code.
An individual SURVIVED/NO_COVERAGE finding is otherwise only cleared by
actually covering it.
EOF
)"

quality_report "pitest" "$mod_root" "$state_hash" "$flagged" \
    "pitest: clean — no SURVIVED/NO_COVERAGE mutants in $mod_root. ($(elapsed)s)" "$reason" "$input"
