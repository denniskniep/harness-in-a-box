#!/usr/bin/env bash
set -euo pipefail

# Stop hook: runs gremlins unleash --diff HEAD (mutation testing scoped to the
# uncommitted git diff). 
# --diff scopes mutants to changed lines, so this naturally covers any .go change (prod
# or test code), not just edited _test.go files — no manual tracking needed.
# Still-LIVED/NOT-COVERED mutants block the stop via {"decision":"block"} so the
# model keeps iterating. TIMED OUT mutants are only surfaced as a systemMessage —
# they usually mean an infinite loop from the mutation or too tight a
# --timeout-coefficient, not something the model can reliably fix by iterating.
#
# Blocking is capped at MAX_ITERATIONS per session (tracked in a /tmp counter file)
# so a mutant the model can't converge on doesn't block the stop forever.

MAX_ITERATIONS=5

start_ts=$(date +%s)
elapsed() { echo $(( $(date +%s) - start_ts )); }

input="$(cat)"
cwd="$(jq -r '.cwd // empty' <<<"$input")"
[[ -n "$cwd" ]] || cwd="$PWD"
session_id="$(jq -r '.session_id // "unknown"' <<<"$input")"
[[ "$session_id" =~ ^[a-zA-Z0-9_-]+$ ]] || session_id="unknown"
counter_file="/tmp/gremlins-iterations-${session_id}.txt"
cache_file="/tmp/gremlins-diffcache-${session_id}.txt"

gomod="$(cd "$cwd" && go env GOMOD 2>/dev/null || true)"
if [[ -z "$gomod" || "$gomod" == /dev/null ]]; then
    rm -f "$counter_file" "$cache_file"
    jq -n --arg msg "gremlins: skipped — not a Go module. [root: ./] ($(elapsed)s)" '{systemMessage: $msg}'
    exit 0
fi
mod_root="$(dirname "$gomod")"
mod_root_real="$(realpath -m "$mod_root")"
mod_root_rel="$(realpath -m --relative-to="$cwd" "$mod_root_real")"
[[ "$mod_root_rel" == "." ]] && mod_root_rel="./"

if [[ -z "$(git -C "$mod_root" status --porcelain -- '*.go' 2>/dev/null)" ]]; then
    rm -f "$counter_file" "$cache_file"
    jq -n --arg msg "gremlins: skipped — no uncommitted .go changes. [root: $mod_root_rel] ($(elapsed)s)" '{systemMessage: $msg}'
    exit 0
fi

# Hashed on the same diff scope gremlins itself uses (--diff HEAD), so a repeat
# hook firing (e.g. SubagentStop right before the session's own Stop) with no
# further edits skips the expensive mutation run instead of redoing it.
diff_hash="$(git -C "$mod_root" diff HEAD -- '*.go' | sha256sum | cut -d' ' -f1)"
if [[ -f "$cache_file" ]] && [[ "$(jq -r '.hash // empty' "$cache_file" 2>/dev/null)" == "$diff_hash" ]]; then
    cached_summary="$(jq -r '.summary // empty' "$cache_file")"
    jq -n --arg msg "gremlins: skipped — diff unchanged since last analyzed run (hash ${diff_hash:0:12}). [root: $mod_root_rel] Previous result: $cached_summary" \
        '{systemMessage: $msg}'
    exit 0
fi
cache_result() { jq -n --arg hash "$diff_hash" --arg summary "$1" '{hash: $hash, summary: $summary}' >"$cache_file"; }

gremlins_out="$(cd "$mod_root" && timeout 240 gremlins unleash --diff HEAD --timeout-coefficient=100 --output-statuses lct 2>&1 || true)"

flagged="$(grep -cE '^(LIVED|NOT COVERED) ' <<<"$gremlins_out" || true)"
timed_out="$(grep -cE '^TIMED OUT ' <<<"$gremlins_out" || true)"

if [[ "$flagged" -eq 0 && "$timed_out" -eq 0 ]]; then
    rm -f "$counter_file"
    msg="gremlins: clean — no LIVED/NOT COVERED/TIMED OUT mutants. [root: $mod_root_rel] ($(elapsed)s)"
    cache_result "$msg"
    jq -n --arg msg "$msg" '{systemMessage: $msg}'
    exit 0
fi

if [[ "$flagged" -eq 0 ]]; then
    rm -f "$counter_file"
    msg="gremlins: $timed_out mutant(s) TIMED OUT (not blocking) — see: $gremlins_out [root: $mod_root_rel] ($(elapsed)s)"
    cache_result "$msg"
    jq -n --arg msg "$msg" '{systemMessage: $msg}'
    exit 0
fi

iteration="$(( $(cat "$counter_file" 2>/dev/null || echo 0) + 1 ))"

if [[ "$iteration" -gt "$MAX_ITERATIONS" ]]; then
    rm -f "$counter_file"
    msg="gremlins: iteration cap ($MAX_ITERATIONS) hit with $flagged mutant(s) still LIVED/NOT COVERED — letting stop through unresolved. [root: $mod_root_rel] ($(elapsed)s)"
    cache_result "$msg"
    jq -n --arg msg "$msg" '{systemMessage: $msg}'
    exit 0
fi

echo "$iteration" >"$counter_file"

reason="$(cat <<EOF
### gremlins unleash --diff HEAD (mutation testing, LIVED/NOT COVERED/TIMED OUT only)
Each line is [STATUS] [MUTATOR_TYPE] at file:line:column. Only these statuses are shown (via --output-statuses lct):
- LIVED: a mutation survived — no test failed, meaning the test doesn't actually assert on this behavior. Fix by strengthening the test.
- NOT COVERED: no test even reaches this code — a plain coverage gap.  Fix by adding coverage through tests.
- TIMED OUT: the test run for this mutation timed out — usually an infinite loop caused by the mutation, or too tight a --timeout-coefficient. Not blocking, but investigate if it recurs.
(KILLED/NOT VIABLE mutants are suppressed since they need no action.)
$gremlins_out

### Required action
Every LIVED and NOT COVERED mutation above must be resolved — add or strengthen
assertions until none remain.
EOF
)"

summary="gremlins: $flagged mutant(s) LIVED/NOT COVERED, $timed_out timed out — blocking iteration $iteration/$MAX_ITERATIONS. [root: $mod_root_rel] ($(elapsed)s)"
cache_result "$summary"

jq -n --arg reason "$reason" --arg msg "$summary" '{decision: "block", reason: $reason, systemMessage: $msg}'