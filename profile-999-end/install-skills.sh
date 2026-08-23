#!/usr/bin/env bash
set -euo pipefail

#npx skills add https://github.com/supabase/agent-skills --skill supabase-postgres-best-practices --yes --global --agent claude-code

CLAUDE=/sandbox/.local/bin/claude
$CLAUDE plugin marketplace add anthropics/claude-plugins-official

# -------------
# security-guidance
# -------------
$CLAUDE plugin install security-guidance@claude-plugins-official

# -------------
# ponytail - think like the laziest senior dev (https://github.com/DietrichGebert/ponytail)
# -------------
$CLAUDE plugin marketplace add DietrichGebert/ponytail
$CLAUDE plugin install ponytail@ponytail


