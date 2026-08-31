#!/usr/bin/env bash
# Runs on the HOST before secrets/env/upload setup. Interactively lets the
# user pick a kube context and mints a short-lived read-only ServiceAccount
# token for Holmes (see setup-k8s-temp-user.sh), writing .tmp/kubeconfig for
# config.yaml to upload. Also records the cluster's hostname into .env as
# K8S_HOSTNAME, so policy.yaml's holmes_to_k8s network policy can allow
# egress to the right host.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
"$DIR/setup-k8s-temp-user.sh"

SERVER="$(yq '.clusters[0].cluster.server' "$DIR/.tmp/kubeconfig")"
HOST="${SERVER#*://}"
HOST="${HOST%%/*}"
HOST="${HOST%%:*}"

ENV_FILE="$DIR/.env"
touch "$ENV_FILE"
grep -v '^K8S_HOSTNAME=' "$ENV_FILE" > "$ENV_FILE.tmp" || true
printf '%s\n' "K8S_HOSTNAME=${HOST}" >> "$ENV_FILE.tmp"
mv "$ENV_FILE.tmp" "$ENV_FILE"
