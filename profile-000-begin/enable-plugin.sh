#!/usr/bin/env bash
set -euo pipefail

# Idempotent `claude plugin enable <name>`: succeeds silently if the plugin
# is already enabled (so pre-entrypoint.d scripts, which run under `set -e`,
# don't abort on a rerun), but still surfaces and propagates every other
# failure instead of masking it with a blanket `|| true`.
name="${1:?Usage: EnablePlugin <name>}"

if out="$(/sandbox/.local/bin/claude plugin enable "$name" 2>&1)"; then
    exit 0
fi
status=$?
if [[ "$out" == *"is already enabled"* ]]; then
    exit 0
fi
echo "$out" >&2
exit "$status"
