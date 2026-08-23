#!/usr/bin/env bash
# Scrape docs listed in .wiki/wiki.json into .wiki/ (host-side, before the
# sandbox starts). Only runs when the wiki profile is active.
set -euo pipefail

exec "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/wiki/wiki.sh"
