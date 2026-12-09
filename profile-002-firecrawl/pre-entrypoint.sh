#!/usr/bin/env bash
set -euo pipefail

/sandbox/enable-plugin.sh firecrawl
/sandbox/activate-agents.sh "knowledge-search-web"
