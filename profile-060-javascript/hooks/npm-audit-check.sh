#!/usr/bin/env bash
set -euo pipefail

# Stop hook: runs `npm audit` against the lockfile of the npm package
# containing the session's cwd, so newly vulnerable dependencies (direct or
# transitive) are surfaced. Counts high + critical advisories only; low and
# moderate advisories are usually transitive noise not worth blocking on.
# Skipped (or replayed, if still blocking) when nothing under the package has
# changed since the last recorded run for it; see quality_gate/quality_report
# in quality-defer-lib.sh.

source /sandbox/.claude/hooks/quality-defer-lib.sh
source /sandbox/.claude/hooks/quality-defer-lib-js.sh

quality_init "npm-audit" quality_js_root "npm audit: skipped — not an npm package." \
    'package.json' 'package-lock.json' 'npm-shrinkwrap.json'

if [ ! -e "$mod_root/package-lock.json" ] && [ ! -e "$mod_root/npm-shrinkwrap.json" ]; then
    quality_record_status "npm-audit" "$input" "skipped"
    jq -n --arg msg "npm audit: skipped — no lockfile in $mod_root." '{systemMessage:$msg}'
    exit 0
fi

audit_json="$(cd "$mod_root" && timeout 180 npm audit --json 2>/dev/null || true)"

if [ "$(jq -r 'has("error")' <<<"$audit_json" 2>/dev/null)" = "true" ]; then
    quality_record_status "npm-audit" "$input" "skipped"
    jq -n --arg msg "npm audit: skipped — registry/audit unavailable ($(jq -r '.error.detail // .error.summary' <<<"$audit_json" 2>/dev/null))." '{systemMessage:$msg}'
    exit 0
fi

issue_count="$(jq -r '(.metadata.vulnerabilities.high // 0) + (.metadata.vulnerabilities.critical // 0)' <<<"$audit_json" 2>/dev/null || echo 0)"
findings="$(jq -r '.vulnerabilities // {} | to_entries[] | select(.value.severity == "high" or .value.severity == "critical") | "\(.key): \(.value.severity) — \(.value.via | map(if type == "string" then . else .title end) | join("; "))"' <<<"$audit_json" 2>/dev/null)"

reason="$(cat <<EOF
### npm audit (high + critical) — $mod_root
$findings

### Required action
Upgrade or replace the vulnerable dependencies above (e.g. \`npm audit fix\` or
a targeted version bump in package.json, then reinstall so the lockfile
updates) before continuing. If an advisory is a genuine false positive or an
accepted risk, document it in the PR rather than forcing an unsafe downgrade.
This check re-evaluates on the next run.
EOF
)"

quality_report "npm-audit" "$mod_root" "$state_hash" "$issue_count" \
    "npm audit: clean — no high/critical advisories in $mod_root. ($(elapsed)s)" "$reason" "$input"
