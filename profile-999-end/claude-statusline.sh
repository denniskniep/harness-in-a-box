#!/bin/bash
input=$(cat)

SESSION_ID=$(echo "$input" | jq -r '.session_id // .sessionId // empty')
MODEL=$(echo "$input" | jq -r '.model.display_name')
DIR=$(echo "$input" | jq -r '.workspace.current_dir')
COST=$(echo "$input" | jq -r '.cost.total_cost_usd // 0')
PCT=$(echo "$input" | jq -r '.context_window.used_percentage // 0' | cut -d. -f1)
USED_TOKENS=$(echo "$input" | jq -r '.context_window.total_input_tokens // 0')
MAX_TOKENS=$(echo "$input" | jq -r '.context_window.context_window_size // 0')
USED_K="$((USED_TOKENS / 1000))k"
MAX_K="$((MAX_TOKENS / 1000))k"
DURATION_MS=$(echo "$input" | jq -r '.cost.total_duration_ms // 0')

CYAN='\033[36m'; GREEN='\033[32m'; YELLOW='\033[33m'; RED='\033[31m'; RESET='\033[0m'

# Pick bar color based on context usage
if [ "$PCT" -ge 90 ]; then BAR_COLOR="$RED"
elif [ "$PCT" -ge 70 ]; then BAR_COLOR="$YELLOW"
else BAR_COLOR="$GREEN"; fi

FILLED=$((PCT / 10)); EMPTY=$((10 - FILLED))
printf -v FILL "%${FILLED}s"; printf -v PAD "%${EMPTY}s"
BAR="${FILL// /█}${PAD// /░}"

MINS=$((DURATION_MS / 60000)); SECS=$(((DURATION_MS % 60000) / 1000))

# Terminal width for wrapping the quality-tool line. Claude Code passes COLUMNS
# from the TUI's stdout; fall back to tput/100 when run outside it.
COLS="${COLUMNS:-}"
[[ "$COLS" =~ ^[0-9]+$ ]] || COLS="$(tput cols 2>/dev/null)"
[[ "$COLS" =~ ^[0-9]+$ ]] || COLS=100

BRANCH=""
git rev-parse --git-dir > /dev/null 2>&1 && BRANCH=" | 🌿 $(git branch --show-current 2>/dev/null)"

# Quality-check tools (golangci-lint, gosec, crap4go, ... — see
# quality-defer-lib.sh): once a tool has run (or been skipped) this session
# it stays listed here for the rest of the session, even after it finishes.
# 🔄 running now | ✅ clean (0 issues) | ❌ issues found (count) | ⏭️ skipped (not applicable)
QUALITY=""
if [ -n "$SESSION_ID" ]; then
    declare -A tools=()
    for marker in /tmp/claude-running-hooks/"${SESSION_ID}"-*; do
        [ -e "$marker" ] || continue
        tools["${marker#/tmp/claude-running-hooks/${SESSION_ID}-}"]=1
    done
    for status_file in /tmp/claude-hook-status/"${SESSION_ID}"-*.json; do
        [ -e "$status_file" ] || continue
        tool="${status_file#/tmp/claude-hook-status/${SESSION_ID}-}"
        tools["${tool%.json}"]=1
    done
    if [ "${#tools[@]}" -gt 0 ]; then
        entries=()
        last_ts=0
        for tool in $(printf '%s\n' "${!tools[@]}" | sort); do
            if [ -e "/tmp/claude-running-hooks/${SESSION_ID}-${tool}" ]; then
                entries+=("🔄${tool}")
                continue
            fi
            status_file="/tmp/claude-hook-status/${SESSION_ID}-${tool}.json"
            status=$(jq -r '.status // "clean"' "$status_file" 2>/dev/null)
            count=$(jq -r '.count // 0' "$status_file" 2>/dev/null)
            ts=$(jq -r '.ts // 0' "$status_file" 2>/dev/null)
            [[ "$ts" =~ ^[0-9]+$ ]] && [ "$ts" -gt "$last_ts" ] && last_ts="$ts"
            case "$status" in
                block) entries+=("❌${tool}:${count}") ;;
                skipped) entries+=("⏭️${tool}") ;;
                *) entries+=("✅${tool}:${count}") ;;
            esac
        done
        LAST_RUN=""
        if [ "$last_ts" -gt 0 ]; then
            last_run_diff=$(( $(date +%s) - last_ts ))
            (( last_run_diff < 0 )) && last_run_diff=0
            LAST_RUN=" ⏱️$((last_run_diff / 60))m $((last_run_diff % 60))s"
        fi

        # One logical line, wrapped at the terminal width: the 🧪/⏱️ prefix
        # appears only once, on the first line. wc -L measures display width
        # (counts emoji as 2 columns), unlike ${#s}.
        prefix="🧪${LAST_RUN} "
        cont=""
        cur_prefix="$prefix"
        line=""
        for entry in "${entries[@]}"; do
            candidate="${line:+$line }$entry"
            if [ -n "$line" ] && [ "$(printf '%s\n' "$cur_prefix$candidate" | wc -L)" -gt "$COLS" ]; then
                QUALITY+="${cur_prefix}${line}"$'\n'
                line="$entry"
                cur_prefix="$cont"
            else
                line="$candidate"
            fi
        done
        QUALITY+="${cur_prefix}${line}"
    fi
fi

COST_FMT=$(printf '$%.2f' "$COST")
echo -e "${BAR_COLOR}${BAR}${RESET} ${PCT}% (${USED_K}/${MAX_K}) | ${YELLOW}${COST_FMT}${RESET} | ⏱️ ${MINS}m ${SECS}s | ${CYAN}[$MODEL]${RESET} 📁 ${DIR##*/}$BRANCH"
[ -n "$QUALITY" ] && echo -e "$QUALITY"
exit 0