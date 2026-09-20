#!/usr/bin/env bash
# Self-check for the quality_state_hash/quality_gate/quality_report cache
# logic in quality-defer-lib.sh. Run directly: bash quality-defer-lib.test.sh
set -euo pipefail

lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$lib_dir/quality-defer-lib.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export TMPDIR_ORIG="${TMPDIR:-/tmp}"

repo="$work/repo"
mkdir -p "$repo"
git -C "$repo" init -q
echo 'package main' >"$repo/main.go"
git -C "$repo" add -A
git -C "$repo" -c user.email=t@t -c user.name=t commit -q -m init

fail=0
assert_eq() {
    local desc="$1" got="$2" want="$3"
    if [[ "$got" != "$want" ]]; then
        echo "FAIL: $desc (got [$got], want [$want])"
        fail=1
    else
        echo "ok: $desc"
    fi
}

# --- quality_state_hash changes with content, stable when unchanged ---
h1="$(quality_state_hash "$repo" '*.go')"
h1_again="$(quality_state_hash "$repo" '*.go')"
assert_eq "state hash stable across calls" "$h1_again" "$h1"

echo 'package main // changed' >"$repo/main.go"
h2="$(quality_state_hash "$repo" '*.go')"
[[ "$h2" != "$h1" ]] && echo "ok: state hash changes on uncommitted edit" || { echo "FAIL: state hash didn't change on uncommitted edit"; fail=1; }

# untracked file also affects the hash
echo 'package main' >"$repo/extra.go"
h3="$(quality_state_hash "$repo" '*.go')"
[[ "$h3" != "$h2" ]] && echo "ok: state hash changes on untracked add" || { echo "FAIL: state hash didn't change on untracked add"; fail=1; }

# committing the dirty state leaves a clean tree; hash must be stable there too
git -C "$repo" add -A
git -C "$repo" -c user.email=t@t -c user.name=t commit -q -m "wip"
h4="$(quality_state_hash "$repo" '*.go')"
h4_again="$(quality_state_hash "$repo" '*.go')"
assert_eq "state hash stable on a clean committed tree" "$h4_again" "$h4"

# a further commit with new content must change the hash even though the
# working tree is clean (the case --diff HEAD / -DtargetClasses would miss)
echo 'package main // more' >"$repo/extra.go"
git -C "$repo" -c user.email=t@t -c user.name=t commit -qam "more"
h5="$(quality_state_hash "$repo" '*.go')"
[[ "$h5" != "$h4" ]] && echo "ok: state hash changes across a clean-tree commit" || { echo "FAIL: state hash missed a change hidden behind a commit"; fail=1; }

# --- quality_gate / quality_report round trip, using real /tmp (module-scoped cache, no session/iteration state) ---
tool="selftest-$$"
mod_root="$repo"
root_key="$(sha256sum <<<"$mod_root" | cut -d' ' -f1 | head -c16)"
cleanup_cache() { rm -f "/tmp/quality-cache-${tool}-${root_key}.json"; }
cleanup_cache
trap 'cleanup_cache; rm -rf "$work"' EXIT

state_hash="$h5"

# 1) No cache yet -> gate must return (not exit) so caller proceeds.
out="$(quality_gate "$tool" "$mod_root" "$state_hash" && echo GATE_CONTINUED)"
assert_eq "gate continues on cold cache" "$out" "GATE_CONTINUED"

# 2) Report with issues -> should print a block decision and cache decision=block.
report_out="$(quality_report "$tool" "$mod_root" "$state_hash" 2 "clean msg" "some reason")" || true
assert_eq "report blocks when issue_count>0" "$(jq -r '.decision' <<<"$report_out")" "block"
assert_eq "cache stores block decision" "$(jq -r '.decision' "/tmp/quality-cache-${tool}-${root_key}.json")" "block"

# 3) Gate on the SAME state_hash (cache HIT) must stay silent even though the
#    cached decision is "block" -- this is deliberate (see quality_gate's
#    docstring): re-blocking indefinitely on state the agent can't further
#    change would trap it in a loop, so a hit only forwards the cached
#    decision to quality_record_status for the statusline and exits 0 with
#    no stdout. Confirmed across two consecutive hits (no iteration cap
#    makes it start blocking again on its own).
session_id="selftest-sess-$$"
hook_input="$(jq -n --arg sid "$session_id" '{session_id: $sid}')"
status_file="/tmp/claude-hook-status/${session_id}-${tool}.json"
rm -f "$status_file"

replay_out="$(quality_gate "$tool" "$mod_root" "$state_hash" "$hook_input")"
assert_eq "gate stays silent on cached block (no re-block)" "$replay_out" ""
assert_eq "gate forwards cached block to statusline status" "$(jq -r '.status' "$status_file")" "block"

replay_out2="$(quality_gate "$tool" "$mod_root" "$state_hash" "$hook_input")"
assert_eq "gate keeps staying silent on repeated hits" "$replay_out2" ""
rm -f "$status_file"

# 4) Report with zero issues -> clean, and a cache HIT on that state must
#    also stay silent (same silent-hit behavior as the block case above),
#    while still forwarding "clean" to the statusline.
state_hash2="fake-clean-hash-$$"
(quality_report "$tool" "$mod_root" "$state_hash2" 0 "all clean" "") >/dev/null || true
clean_replay="$(quality_gate "$tool" "$mod_root" "$state_hash2" "$hook_input")"
assert_eq "gate stays silent on cached clean" "$clean_replay" ""
assert_eq "gate forwards cached clean to statusline status" "$(jq -r '.status' "$status_file")" "clean"
rm -f "$status_file"

# --- quality_init: skip path and continue path ---
missing_root() { return 1; }
found_root() { echo "$repo"; }

init_skip_out="$(echo '{}' | quality_init "selftest-init-$$" missing_root "skipped msg" '*.go' 2>&1 || true)"
assert_eq "quality_init skip emits systemMessage" "$(jq -r '.systemMessage' <<<"$init_skip_out")" "skipped msg"

(echo '{}' | quality_init "selftest-init2-$$" found_root "skipped msg" '*.go'
 echo "mod_root=$mod_root state_hash=${state_hash:+set}" >"$work/init_globals")
assert_eq "quality_init sets mod_root/state_hash globals" "$(cat "$work/init_globals")" "mod_root=$repo state_hash=set"
rm -f "/tmp/quality-cache-selftest-init2-$$-"*.json

if [[ "$fail" -eq 0 ]]; then
    echo "ALL OK"
else
    echo "FAILURES DETECTED"
    exit 1
fi
