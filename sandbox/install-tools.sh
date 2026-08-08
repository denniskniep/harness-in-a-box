#!/usr/bin/env bash
set -euo pipefail

# -------------
# qmd 
# -------------
npm install -g @tobilu/qmd

# -------------
# firecrawl 
# -------------
npm install -g firecrawl-cli

# -------------
# open-codereview.ai
# -------------
npm install -g @alibaba-group/open-code-review


# -------------
# https://github.com/The-PR-Agent/pr-agent
# -------------
pip install "git+https://github.com/The-PR-Agent/pr-agent.git@v0.41.1"

# -------------
# playwright
# -------------

export PLAYWRIGHT_BROWSERS_PATH=/sandbox/browsers

pip install --no-cache-dir playwright 
playwright install chromium 
playwright install-deps chromium 
playwright install

npm install -g @playwright/cli@latest

playwright-cli install --skills