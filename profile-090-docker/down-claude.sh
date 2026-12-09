#!/usr/bin/env bash
# Runs on the HOST on `claude.sh --down --all` for every profile on disk. claude.sh
# deletes every sbx- sandbox at that point, so no VM is usable any more: stop
# them all. Must stay idempotent.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
"$DIR/../docker-vm.sh" down --all ||
    echo "[docker-vm] warning: could not stop the VMs" >&2
