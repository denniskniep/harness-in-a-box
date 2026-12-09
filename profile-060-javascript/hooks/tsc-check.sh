#!/usr/bin/env bash
set -euo pipefail

# Stop hook: runs `tsc --noEmit` over the whole npm package containing the
# session's cwd, so type errors outside the uncommitted diff are caught too.
# Skipped (or replayed, if still blocking) when nothing under the package has
# changed since the last recorded run for it; see quality_gate/quality_report
# in quality-defer-lib.sh.

source /sandbox/.claude/hooks/quality-defer-lib.sh
source /sandbox/.claude/hooks/quality-defer-lib-js.sh

quality_init "tsc" quality_js_root "tsc: skipped — not an npm package." \
    '*.ts' '*.tsx' '*.mts' '*.cts' 'tsconfig*.json' 'package.json' 'package-lock.json'

if [ ! -e "$mod_root/tsconfig.json" ]; then
    quality_record_status "tsc" "$input" "skipped"
    jq -n --arg msg "tsc: skipped — no tsconfig.json in $mod_root." '{systemMessage:$msg}'
    exit 0
fi

tsc_bin="$(quality_js_bin "$mod_root" tsc || true)"
[ -n "$tsc_bin" ] || tsc_bin="$(command -v tsc || true)"
if [ -z "$tsc_bin" ]; then
    quality_record_status "tsc" "$input" "skipped"
    jq -n '{systemMessage:"tsc: skipped — TypeScript not installed."}'
    exit 0
fi

tsc_out="$(cd "$mod_root" && timeout 180 "$tsc_bin" --noEmit --pretty false 2>&1 || true)"
issue_count="$(grep -cE 'error TS[0-9]+' <<<"$tsc_out" || true)"

reason="$(cat <<EOF
### tsc --noEmit (whole package) — $mod_root
$tsc_out

### Required action
Fix every type error reported above before continuing. If a diagnostic is a
genuine false positive or an accepted exception, suppress it in place
instead: add \`// @ts-expect-error <reason>\` on the line before the flagged
one. That's a real, reviewable code change, so this check re-evaluates it on
the next run.
EOF
)"

quality_report "tsc" "$mod_root" "$state_hash" "$issue_count" \
    "tsc: clean — no type errors in $mod_root. ($(elapsed)s)" "$reason" "$input"
