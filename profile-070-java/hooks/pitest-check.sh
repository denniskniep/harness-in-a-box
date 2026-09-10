#!/usr/bin/env bash
set -euo pipefail

# Stop hook: runs PIT (https://pitest.org) mutation testing scoped to the
# uncommitted .java diff, the Java analog of profile-050-go's gremlins-check.sh.
#
# Unlike gremlins, PIT has no native git-diff scoping flag, so changed
# src/main/java files are converted to fully-qualified class name globs and
# passed via -DtargetClasses; targetTests is left unset so PIT considers the
# whole test classpath (its own coverage analysis picks the tests that matter).
# -DwithHistory caches prior mutant results in the temp dir so a repeat run
# with no further edits (this hook is wired to both Stop and SubagentStop)
# only re-analyzes what actually changed.
#
# Still-SURVIVED/NO_COVERAGE mutants block the stop via {"decision":"block"}
# so the model keeps iterating. TIMED_OUT/MEMORY_ERROR/RUN_ERROR mutants are
# only surfaced as a systemMessage -- they're usually tooling/timeout noise,
# not something the model can reliably fix by iterating.
#
# Blocking is capped at MAX_ITERATIONS per session (tracked in a /tmp counter
# file) so a mutant the model can't converge on doesn't block the stop forever.

MAX_ITERATIONS=5

start_ts=$(date +%s)
elapsed() { echo $(( $(date +%s) - start_ts )); }

input="$(cat)"
cwd="$(jq -r '.cwd // empty' <<<"$input")"
[[ -n "$cwd" ]] || cwd="$PWD"
session_id="$(jq -r '.session_id // "unknown"' <<<"$input")"
[[ "$session_id" =~ ^[a-zA-Z0-9_-]+$ ]] || session_id="unknown"
counter_file="/tmp/pitest-iterations-${session_id}.txt"
cache_file="/tmp/pitest-diffcache-${session_id}.txt"

pom_dir="$cwd"
while [[ "$pom_dir" != "/" && ! -f "$pom_dir/pom.xml" ]]; do
    pom_dir="$(dirname "$pom_dir")"
done
if [[ ! -f "$pom_dir/pom.xml" ]]; then
    rm -f "$counter_file" "$cache_file"
    jq -n --arg msg "pitest: skipped — not a Maven project. [root: ./] ($(elapsed)s)" '{systemMessage: $msg}'
    exit 0
fi
mod_root="$pom_dir"
mod_root_real="$(realpath -m "$mod_root")"
mod_root_rel="$(realpath -m --relative-to="$cwd" "$mod_root_real")"
[[ "$mod_root_rel" == "." ]] && mod_root_rel="./"

if [[ -z "$(git -C "$mod_root" status --porcelain -- '*.java' 2>/dev/null)" ]]; then
    rm -f "$counter_file" "$cache_file"
    jq -n --arg msg "pitest: skipped — no uncommitted .java changes. [root: $mod_root_rel] ($(elapsed)s)" '{systemMessage: $msg}'
    exit 0
fi

diff_hash="$(git -C "$mod_root" diff HEAD -- '*.java' | sha256sum | cut -d' ' -f1)"
if [[ -f "$cache_file" ]] && [[ "$(jq -r '.hash // empty' "$cache_file" 2>/dev/null)" == "$diff_hash" ]]; then
    cached_summary="$(jq -r '.summary // empty' "$cache_file")"
    jq -n --arg msg "pitest: skipped — diff unchanged since last analyzed run (hash ${diff_hash:0:12}). [root: $mod_root_rel] Previous result: $cached_summary" \
        '{systemMessage: $msg}'
    exit 0
fi
cache_result() { jq -n --arg hash "$diff_hash" --arg summary "$1" '{hash: $hash, summary: $summary}' >"$cache_file"; }

# Changed production classes -> -DtargetClasses globs (e.g. src/main/java/com/foo/Bar.java
# -> com.foo.Bar*, the trailing * per PIT's glob docs so inner classes are included too).
# Changed test-only files don't map to a target class -- left unscoped, PIT auto-detects.
target_classes=()
while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    case "$f" in
        */src/main/java/*) rel="${f#*/src/main/java/}" ;;
        src/main/java/*) rel="${f#src/main/java/}" ;;
        *) continue ;;
    esac
    target_classes+=("$(sed 's/\.java$//; s#/#.#g' <<<"$rel")*")
done < <(git -C "$mod_root" diff --name-only HEAD -- '*.java' 2>/dev/null)

target_classes_arg=()
if [[ "${#target_classes[@]}" -gt 0 ]]; then
    joined="$(IFS=,; echo "${target_classes[*]}")"
    target_classes_arg=("-DtargetClasses=$joined")
fi

pit_out="$(cd "$mod_root" && timeout 240 mvn -q -DwithHistory -DoutputFormats=XML -DtimestampedReports=false \
    "${target_classes_arg[@]}" test-compile org.pitest:pitest-maven:mutationCoverage 2>&1 || true)"

mutations_xml="$(find "$mod_root/target" -maxdepth 3 -name mutations.xml 2>/dev/null | head -1)"

if [[ -z "$mutations_xml" ]]; then
    rm -f "$counter_file"
    msg="pitest: no mutations.xml produced — mvn run may have failed. [root: $mod_root_rel] ($(elapsed)s)"
    cache_result "$msg"
    jq -n --arg msg "$msg" --arg ctx "### pitest mvn output
$pit_out" \
        '{systemMessage: $msg, hookSpecificOutput: {hookEventName: "Stop", additionalContext: $ctx}}'
    exit 0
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

if [[ "$flagged" -eq 0 && "$non_blocking" -eq 0 ]]; then
    rm -f "$counter_file"
    msg="pitest: clean — no SURVIVED/NO_COVERAGE/TIMED_OUT mutants. [root: $mod_root_rel] ($(elapsed)s)"
    cache_result "$msg"
    jq -n --arg msg "$msg" '{systemMessage: $msg}'
    exit 0
fi

if [[ "$flagged" -eq 0 ]]; then
    rm -f "$counter_file"
    msg="pitest: $non_blocking mutant(s) TIMED_OUT/MEMORY_ERROR/RUN_ERROR (not blocking) — see: $report [root: $mod_root_rel] ($(elapsed)s)"
    cache_result "$msg"
    jq -n --arg msg "$msg" '{systemMessage: $msg}'
    exit 0
fi

iteration="$(( $(cat "$counter_file" 2>/dev/null || echo 0) + 1 ))"

if [[ "$iteration" -gt "$MAX_ITERATIONS" ]]; then
    rm -f "$counter_file"
    msg="pitest: iteration cap ($MAX_ITERATIONS) hit with $flagged mutant(s) still SURVIVED/NO_COVERAGE — letting stop through unresolved. [root: $mod_root_rel] ($(elapsed)s)"
    cache_result "$msg"
    jq -n --arg msg "$msg" '{systemMessage: $msg}'
    exit 0
fi

echo "$iteration" >"$counter_file"

reason="$(cat <<EOF
### pitest mutationCoverage (mutation testing, SURVIVED/NO_COVERAGE/TIMED_OUT/MEMORY_ERROR/RUN_ERROR only)
Each line is STATUS class(sourceFile):line [mutator] description.
- SURVIVED: a mutation survived — no test failed, meaning the test doesn't actually assert on this behavior. Fix by strengthening the test.
- NO_COVERAGE: no test even reaches this code — a plain coverage gap. Fix by adding coverage through tests.
- TIMED_OUT/MEMORY_ERROR/RUN_ERROR: tooling issue running the mutant, usually caused by an infinite loop from the mutation. Not blocking, but investigate if it recurs.
(KILLED/NON_VIABLE mutants are suppressed since they need no action.)
$report

### Required action
Every SURVIVED and NO_COVERAGE mutation above must be resolved — add or strengthen
assertions until none remain.
EOF
)"

summary="pitest: $flagged mutant(s) SURVIVED/NO_COVERAGE, $non_blocking tooling-flagged — blocking iteration $iteration/$MAX_ITERATIONS. [root: $mod_root_rel] ($(elapsed)s)"
cache_result "$summary"

jq -n --arg reason "$reason" --arg msg "$summary" '{decision: "block", reason: $reason, systemMessage: $msg}'
