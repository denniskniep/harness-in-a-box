#!/usr/bin/env bash
# Runs on the HOST before the sandbox exists: start this workdir's Docker
# microVM and generate the per-run profile overlay (dynamic API/registry ports,
# the registry map, and that workdir's client certs as uploads).
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Mirror claude.sh's resolved config.yaml `mounts:` (TSV source<TAB>target)
# into the microVM, so compose files bind-mounting them work there too.
MOUNT_ARGS=()
while IFS=$'\t' read -r src tgt; do
    [ -n "$src" ] || continue
    MOUNT_ARGS+=(--mount "$src" "$tgt")
done <<< "${CLAUDE_BIND_MOUNTS:-}"

exec "$DIR/../docker-vm.sh" up --share "$PWD" "${MOUNT_ARGS[@]}" \
    --registries "$DIR/registries.yaml" --run-profile-dir "${CLAUDE_RUN_TMP:?}/profile"
