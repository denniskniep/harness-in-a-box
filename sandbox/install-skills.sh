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
# firecrawl 
# -------------

$CLAUDE plugin install firecrawl@claude-plugins-official

# -------------
# superpowers (https://github.com/obra/superpowers) 
# -------------
#$CLAUDE plugin marketplace add obra/superpowers-marketplace
#$CLAUDE plugin install superpowers@superpowers-marketplace

# -------------
# GSD  (https://github.com/open-gsd/gsd-core)
# -------------
npx @opengsd/gsd-core@latest --claude --global


# -------------
# ponytail - think like the laziest senior dev (https://github.com/DietrichGebert/ponytail) 
# -------------
$CLAUDE plugin marketplace add DietrichGebert/ponytail
$CLAUDE plugin install ponytail@ponytail


# -------------
# qmd 
# -------------
$CLAUDE plugin marketplace add tobi/qmd
$CLAUDE plugin install qmd@qmd

# Pulling embedding models
qmd pull


