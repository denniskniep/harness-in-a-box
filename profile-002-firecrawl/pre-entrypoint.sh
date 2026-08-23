#!/usr/bin/env bash
set -euo pipefail

/sandbox/.local/bin/claude plugin enable firecrawl
/sandbox/activate-agents.sh "knowledge-search-web"
