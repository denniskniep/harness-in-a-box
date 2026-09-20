#!/usr/bin/env bash
set -euo pipefail

# Stop hook: runs golangci-lint over the whole Go module containing the
# session's cwd -- not just the packages touched by the uncommitted diff, so
# a cross-package finding can't be missed. Skipped (or replayed, if still
# blocking) when nothing under the module has changed since the last
# recorded run for it; see quality_gate/quality_report in quality-defer-lib.sh.

source /sandbox/.claude/hooks/quality-defer-lib.sh
source /sandbox/.claude/hooks/quality-defer-lib-go.sh

quality_init "golangci-lint" quality_go_mod_root "golangci-lint: skipped — not a Go module." '*.go' 'go.mod' 'go.sum' '.golangci.yml' '.golangci.yaml'

lint_out="$(cd "$mod_root" && timeout 180 golangci-lint run ./... 2>&1 || true)"
issue_count="$(grep -cE '^\S+\.go:[0-9]+:[0-9]+:' <<<"$lint_out" || true)"

reason="$(cat <<EOF
### golangci-lint (whole module) — $mod_root
$lint_out

### Required action
Fix every issue reported above before continuing. If a finding is a genuine
false positive or an accepted exception, suppress it in place instead of
fixing the code: add \`//nolint:<linter-name>\` (e.g. \`//nolint:errcheck\`)
on the flagged line, with a trailing comment explaining why. That's a real,
reviewable code change, so this check re-evaluates it on the next run.
EOF
)"

quality_report "golangci-lint" "$mod_root" "$state_hash" "$issue_count" \
    "golangci-lint: clean — no issues in $mod_root. ($(elapsed)s)" "$reason" "$input"
