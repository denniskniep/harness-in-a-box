#!/usr/bin/env bash
set -euo pipefail

# Stop hook: runs the project's ESLint over the whole npm package containing
# the session's cwd -- not just the files touched by the uncommitted diff.
# Skipped (or replayed, if still blocking) when nothing under the package has
# changed since the last recorded run for it; see quality_gate/quality_report
# in quality-defer-lib.sh.

source /sandbox/.claude/hooks/quality-defer-lib.sh
source /sandbox/.claude/hooks/quality-defer-lib-js.sh

quality_init "eslint" quality_js_root "eslint: skipped — not an npm package." \
    '*.js' '*.jsx' '*.ts' '*.tsx' '*.mjs' '*.cjs' '.eslintrc*' 'eslint.config.*' \
    'package.json' 'package-lock.json'

have_config=0 have_flat=0
for cfg in "$mod_root"/eslint.config.{js,mjs,cjs,ts}; do
    [ -e "$cfg" ] && have_config=1 && have_flat=1
done
for cfg in "$mod_root"/.eslintrc "$mod_root"/.eslintrc.{js,cjs,json,yml,yaml}; do
    [ -e "$cfg" ] && have_config=1
done

if [ "$have_config" -eq 0 ]; then
    quality_record_status "eslint" "$input" "skipped"
    jq -n --arg msg "eslint: skipped — no ESLint config in $mod_root." '{systemMessage:$msg}'
    exit 0
fi

eslint_bin="$(quality_js_bin "$mod_root" eslint || true)"
[ -n "$eslint_bin" ] || eslint_bin="$(command -v eslint || true)"
if [ -z "$eslint_bin" ]; then
    quality_record_status "eslint" "$input" "skipped"
    jq -n '{systemMessage:"eslint: skipped — eslint not installed."}'
    exit 0
fi

# ESLint 9 defaults to flat config; legacy .eslintrc* needs the opt-out.
if [ "$have_flat" -eq 1 ]; then unset ESLINT_USE_FLAT_CONFIG; else export ESLINT_USE_FLAT_CONFIG=false; fi

rc=0
eslint_json="$(cd "$mod_root" && timeout 180 "$eslint_bin" --format json . 2>/dev/null)" || rc=$?
if [ "$rc" -ge 2 ]; then
    quality_record_status "eslint" "$input" "skipped"
    jq -n --arg msg "eslint: skipped — could not run (check config/deps), exit $rc." '{systemMessage:$msg}'
    exit 0
fi

issue_count="$(jq -r '[.[] | .errorCount + .warningCount] | add // 0' <<<"$eslint_json" 2>/dev/null || echo 0)"
findings="$(jq -r '.[] | .filePath as $f | .messages[] | "\($f):\(.line):\(.column): [\(.ruleId // "fatal")] \(.message)"' <<<"$eslint_json" 2>/dev/null)"

reason="$(cat <<EOF
### eslint (whole package) — $mod_root
$findings

### Required action
Fix every issue reported above before continuing. If a finding is a genuine
false positive or an accepted exception, suppress it in place instead of
fixing the code: add \`// eslint-disable-next-line <rule-id>\` on the line
before the flagged one, with a trailing comment explaining why. That's a
real, reviewable code change, so this check re-evaluates it on the next run.
EOF
)"

quality_report "eslint" "$mod_root" "$state_hash" "$issue_count" \
    "eslint: clean — no issues in $mod_root. ($(elapsed)s)" "$reason" "$input"
