#!/usr/bin/env bash
# Runs on the HOST (not in the sandbox), near the start of claude.sh, before
# secrets/env/image-build/upload setup. Use for host-side prep, e.g. fetching
# a build artifact or warming a cache.
set -euo pipefail

# curl -fsSL https://example.com/data.json -o "$(dirname "${BASH_SOURCE[0]}")/data.json"
