#!/usr/bin/env bash
# Shared by the Go/Java quality-check Stop/SubagentStop hooks: whole-module
# state hashing + cache/replay (quality_state_hash, quality_gate,
# quality_report) so each tool only re-runs when its module actually changed,
# plus session-scoped status recording (quality_record_status, quality_skip)
# that the statusline reads to show each tool's last known outcome.
# Language-specific project-root lookup (quality_go_mod_root,
# quality_maven_root) lives in each profile's own quality-defer-lib-go.sh /
# quality-defer-lib-java.sh, sourced by that profile's hooks after this file.

# quality_start
# Common per-hook boilerplate: reads the hook JSON from stdin into the global
# $input, extracts the global $cwd (falling back to $PWD), and starts the
# timer used by elapsed(). Deliberately sets globals (no `local`) since every
# caller is a top-level hook script, not a subshell.
quality_start() {
    _quality_start_ts=$(date +%s)
    input="$(cat)"
    cwd="$(jq -r '.cwd // empty' <<<"$input")"
    [[ -n "$cwd" ]] || cwd="$PWD"
}
elapsed() { echo $(( $(date +%s) - _quality_start_ts )); }

# _quality_find_pathspec <pathspec...>
# Finds files under . matching any of the given glob pathspecs (e.g. '*.go',
# 'go.mod'), pruning common non-source directories. Used as the no-git
# fallback for quality_state_hash, where there's no git status to tell us
# which files are worth hashing.
_quality_find_pathspec() {
    local args=() spec
    for spec in "$@"; do
        [[ ${#args[@]} -gt 0 ]] && args+=(-o)
        args+=(-name "$spec")
    done
    find . \( -path './.git' -o -path './vendor' -o -path './node_modules' \
        -o -path './target' -o -path './build' \) -prune \
        -o -type f \( "${args[@]}" \) -print
}

# quality_state_hash <root> <pathspec...>
# Cheap "did anything relevant change" signal for <root>, restricted to the
# given git pathspecs (e.g. '*.go' 'go.mod'): the committed tree hash at HEAD
# (a single `git rev-parse`, no file reads -- git already computed this when
# the commit was made) combined with a hash of the *current* content of
# whatever git reports as modified/untracked. This avoids re-reading every
# unchanged committed file on every run -- only files git already flags as
# dirty get hashed.
# When <root> isn't inside a git working tree at all, git status can't tell
# us what changed (it fails silently), which previously made this return the
# same constant hash forever -- so falls back to hashing every matching file
# directly instead.
quality_state_hash() {
    local root="$1"; shift
    local head_tree dirty
    if git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        head_tree="$(cd "$root" && git rev-parse 'HEAD:./' 2>/dev/null || echo no-head)"
        dirty="$(cd "$root" && git status --porcelain=v1 -- "$@" 2>/dev/null | while IFS= read -r line; do
            path="${line:3}"
            if [[ -f "$path" ]]; then sha256sum "$path" 2>/dev/null; else echo "$line"; fi
        done | LC_ALL=C sort)"
    else
        head_tree="NO_GIT_COMMIT"
        dirty="$(cd "$root" && _quality_find_pathspec "$@" | xargs -r sha256sum 2>/dev/null | LC_ALL=C sort)"
    fi
    sha256sum <<<"${head_tree}
${dirty}" | cut -d' ' -f1
}

# _quality_add_exit_trap <command> / _quality_marker_files (array)
# Registers cleanup to run on script exit without clobbering other cleanup
# registered the same way -- callers (e.g. spotbugs-check.sh) also need an
# EXIT trap for their own scratch-file cleanup. Marker files are stored as
# plain data and rm'd directly (never eval'd, since session_id -- part of
# the marker path -- comes from external hook JSON); _quality_add_exit_trap
# remains eval-based but only ever receives literal strings built by this
# library's own callers, never external data.
# _quality_lock_dirs (array) holds the same role for quality_gate's run-lock
# directories (see below) -- rmdir'd on exit alongside the marker files.
_quality_exit_cmds=()
_quality_marker_files=()
_quality_lock_dirs=()
_quality_run_exit_cmds() {
    local cmd f
    for cmd in "${_quality_exit_cmds[@]}"; do eval "$cmd"; done
    for f in "${_quality_marker_files[@]}"; do rm -f "$f"; done
    for f in "${_quality_lock_dirs[@]}"; do rmdir "$f" 2>/dev/null; done
}
_quality_add_exit_trap() {
    _quality_exit_cmds+=("$1")
    trap _quality_run_exit_cmds EXIT
}

# _quality_session_id <hook_input>
# Sanitized session id shared by the running-marker and status-file paths.
_quality_session_id() {
    local session_id
    session_id="$(jq -r '.session_id // .sessionId // empty' <<<"$1" 2>/dev/null)"
    session_id="${session_id//[^a-zA-Z0-9_-]/}"
    echo "${session_id:-unknown}"
}

# _quality_mark_running <tool_key> <hook_input>
# Drops a marker file the statusline reads to show "this hook is running
# right now". Removed automatically on script exit (any path) via an EXIT
# trap, so it can never linger past the hook's actual runtime.
_quality_mark_running() {
    local tool_key="$1" hook_input="$2" marker_dir marker
    marker_dir="/tmp/claude-running-hooks"
    mkdir -p "$marker_dir"
    marker="${marker_dir}/$(_quality_session_id "$hook_input")-${tool_key}"
    : >"$marker"
    _quality_marker_files+=("$marker")
    trap _quality_run_exit_cmds EXIT
}

# quality_record_status <tool_key> <hook_input> <status> [<count>]
# Persists this tool's latest known outcome (status: clean|block|skipped,
# plus the epoch second it happened) for the statusline, at
# /tmp/claude-hook-status/<session>-<tool_key>.json. Written on every
# invocation regardless of outcome, so once a tool has run once this session
# it stays visible in the statusline even after it finishes running (or was
# skipped); the timestamp lets the statusline show "time since these last ran".
quality_record_status() {
    local tool_key="$1" hook_input="$2" status="$3" count="${4:-0}" status_dir session_id
    [[ "$count" =~ ^[0-9]+$ ]] || count=0
    status_dir="/tmp/claude-hook-status"
    mkdir -p "$status_dir"
    session_id="$(_quality_session_id "$hook_input")"
    jq -n --arg status "$status" --argjson count "$count" --argjson ts "$(date +%s)" \
        '{status: $status, count: $count, ts: $ts}' >"${status_dir}/${session_id}-${tool_key}.json"
}

# quality_skip <tool_key> <hook_input> <msg>
# Shared "this tool doesn't apply here" tail (e.g. not a Go module/Maven
# project): records the skipped status, emits the systemMessage, and exits.
quality_skip() {
    local tool_key="$1" hook_input="$2" msg="$3"
    quality_record_status "$tool_key" "$hook_input" "skipped"
    jq -n --arg msg "$msg" '{systemMessage: $msg}'
    exit 0
}

# quality_report_noise <tool_key> <hook_input> <msg> [<context>]
# Shared "flaky tooling noise, not a real finding" tail for mutation-testing
# hooks (gremlins/pitest): some mutants can time out or error out for
# environmental reasons (e.g. an infinite loop from the mutation), or the
# whole run can fail to produce a report at all (e.g. mvn itself erroring
# out) -- neither is an actual LIVED/SURVIVED finding the model can fix by
# iterating, so it's surfaced as a non-blocking systemMessage instead of a
# block. Deliberately skips quality_report's cache write -- caching this
# state_hash as "clean" would suppress a retry on the next run even though a
# flaky failure isn't guaranteed to recur on the same code. <context>, if
# given (e.g. raw mvn output), rides along as additionalContext rather than
# being stuffed into the (statusline-visible) systemMessage itself.
quality_report_noise() {
    local tool_key="$1" hook_input="$2" msg="$3" context="${4:-}"
    quality_record_status "$tool_key" "$hook_input" "clean" 0
    if [[ -n "$context" ]]; then
        jq -n --arg msg "$msg" --arg ctx "$context" \
            '{systemMessage: $msg, hookSpecificOutput: {hookEventName: "Stop", additionalContext: $ctx}}'
    else
        jq -n --arg msg "$msg" '{systemMessage: $msg}'
    fi
    exit 0
}

# quality_init <tool_key> <root_fn> <skip_msg> <pathspec...>
# Shared per-hook setup: quality_start, then resolve the project root via
# <root_fn> (e.g. quality_go_mod_root/quality_maven_root -- called as
# `"$root_fn" "$cwd"`), quality_skip if not found, hash state over
# <pathspec...>, then quality_gate. Sets globals $mod_root and $state_hash
# for the caller. Every per-tool hook starts with this identical sequence.
quality_init() {
    local tool_key="$1" root_fn="$2" skip_msg="$3"; shift 3
    quality_start
    mod_root="$("$root_fn" "$cwd")" || quality_skip "$tool_key" "$input" "$skip_msg"
    state_hash="$(quality_state_hash "$mod_root" "$@")"
    quality_gate "$tool_key" "$mod_root" "$state_hash" "$input"
}

# quality_gate <tool_key> <mod_root> <state_hash> [hook_input]
# The shared "should this tool actually run" gate. On a HIT (state_hash
# matches the last recorded run for this tool+module), nothing changed since
# last time, so it silently exits 0 -- even if the last recorded decision was
# "block". Re-blocking on unchanged state would trap the agent in a loop it
# explicitly chose not to fix right now; a fresh block only happens on a
# MISS, when the tool actually re-runs. On a MISS, takes an exclusive
# per tool+module+state_hash run-lock (a plain mkdir -- atomic, so there's no
# separate check-then-write race like a cache field would have) before
# dropping a running-hook marker (if hook_input was given) and returning 0.
# If the lock is already held, a prior invocation for this exact state is
# still running (e.g. a slow scan still mid-run when the next Stop event
# fires) -- exits 0 rather than re-running and double-reporting a result
# for state that hasn't changed. A lock older than 10 minutes is assumed to
# be left over from a crashed/killed hook and is reclaimed instead of
# blocking the tool forever.
quality_gate() {
    local tool_key="$1" mod_root="$2" state_hash="$3" hook_input="${4:-}"
    local root_key cache_file
    root_key="$(sha256sum <<<"$mod_root" | cut -d' ' -f1 | head -c16)"
    cache_file="/tmp/quality-cache-${tool_key}-${root_key}.json"

    if [[ ! -f "$cache_file" ]] || [[ "$(jq -r '.hash // empty' "$cache_file" 2>/dev/null)" != "$state_hash" ]]; then
        local lock_dir="/tmp/quality-lock-${tool_key}-${root_key}-${state_hash:0:16}"
        if ! mkdir "$lock_dir" 2>/dev/null; then
            if [[ -n "$(find "$lock_dir" -maxdepth 0 -mmin +10 2>/dev/null)" ]]; then
                rmdir "$lock_dir" 2>/dev/null
                mkdir "$lock_dir" 2>/dev/null || exit 0
            else
                exit 0
            fi
        fi
        _quality_lock_dirs+=("$lock_dir")
        trap _quality_run_exit_cmds EXIT
        [[ -n "$hook_input" ]] && _quality_mark_running "$tool_key" "$hook_input"
        return 0
    fi

    local decision count
    decision="$(jq -r '.decision // "clean"' "$cache_file" 2>/dev/null)"
    count="$(jq -r '.count // 0' "$cache_file" 2>/dev/null)"
    [[ -n "$hook_input" ]] && quality_record_status "$tool_key" "$hook_input" "$decision" "$count"

    exit 0
}

# quality_report <tool_key> <mod_root> <state_hash> <issue_count> <clean_msg> <reason> <hook_input>
# Shared "record the result and emit the hook's stdout" tail: caches the
# outcome (keyed by module + state hash), records the status for the
# statusline, then exits.
quality_report() {
    local tool_key="$1" mod_root="$2" state_hash="$3" issue_count="$4" clean_msg="$5" reason="$6" hook_input="${7:-}"
    local root_key cache_file
    root_key="$(sha256sum <<<"$mod_root" | cut -d' ' -f1 | head -c16)"
    cache_file="/tmp/quality-cache-${tool_key}-${root_key}.json"

    if [[ "$issue_count" -eq 0 ]]; then
        jq -n --arg hash "$state_hash" --arg summary "$clean_msg" --argjson count 0 \
            '{hash: $hash, decision: "clean", summary: $summary, count: $count}' >"$cache_file"
        quality_record_status "$tool_key" "$hook_input" "clean" 0
        jq -n --arg msg "$clean_msg" '{systemMessage: $msg}'
        exit 0
    fi

    local summary="$tool_key: $issue_count issue(s) — blocking."
    jq -n --arg hash "$state_hash" --arg reason "$reason" --arg summary "$summary" --argjson count "$issue_count" \
        '{hash: $hash, decision: "block", reason: $reason, summary: $summary, count: $count}' >"$cache_file"
    quality_record_status "$tool_key" "$hook_input" "block" "$issue_count"
    jq -n --arg reason "$reason" --arg msg "$summary" '{decision: "block", reason: $reason, systemMessage: $msg}'
    exit 2
}
