#!/usr/bin/env bash
# Host-side PR review command dispatcher (run from the checkout, like claude.sh -- NOT inside the sandbox).
#
# Usage:
#   review.sh init <azure-devops-pr-url>  -> review_init.sh: fetch PR, merge source branch
#   review.sh save                        -> review_save.sh: post new findings back to the PR
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"

case "${1:-}" in
    init) shift; exec "$SCRIPT_DIR/review_init.sh" "$@" ;;
    save) shift; exec "$SCRIPT_DIR/review_save.sh" "$@" ;;
    *) echo "Usage: review.sh init <azure-devops-pr-url> | review.sh save" >&2; exit 1 ;;
esac
