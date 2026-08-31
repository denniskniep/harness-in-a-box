#!/usr/bin/env bash
# Sets up a short-lived ServiceAccount token for Holmes and writes a
# minimal kubeconfig + env file consumed by docker-compose / holmes.sh.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AUTH_DIR="$SCRIPT_DIR/.tmp"
SA_NAMESPACE="default"

[ -f "$SCRIPT_DIR/.env" ] && set -a && source "$SCRIPT_DIR/.env" && set +a
: "${K8S_ASSUMED_CLUSTERROLE:?Set K8S_ASSUMED_CLUSTERROLE in profile-082-k8s/.env}"

mkdir -p -m 0700 "$AUTH_DIR"

# ── 1. context selection ───────────────────────────────────────────────────

pick_context() {
    local provided="${1:-}"

    if [[ -n "$provided" ]]; then
        printf '%s' "$provided"
        return
    fi

    local current_ctx
    current_ctx="$(kubectl config current-context 2>/dev/null || true)"

    local -a contexts
    mapfile -t contexts < <(kubectl config get-contexts -o name 2>/dev/null || true)

    if [[ ${#contexts[@]} -eq 0 ]]; then
        echo "Error: no kubectl contexts found." >&2
        exit 1
    fi

    echo >&2
    echo "Available Kubernetes contexts:" >&2

    local default_num=1
    local i
    for i in "${!contexts[@]}"; do
        local num=$(( i + 1 ))
        if [[ "${contexts[$i]}" == "$current_ctx" ]]; then
            printf '  %d) %s  [current, default]\n' "$num" "${contexts[$i]}" >&2
            default_num=$num
        else
            printf '  %d) %s\n' "$num" "${contexts[$i]}" >&2
        fi
    done
    echo >&2

    local sel
    read -rp "Select cluster [${default_num}]: " sel
    sel="${sel:-$default_num}"

    local idx=$(( sel - 1 ))
    if (( idx < 0 || idx >= ${#contexts[@]} )); then
        echo "Error: invalid selection '${sel}'." >&2
        exit 1
    fi

    printf '%s' "${contexts[$idx]}"
}

CONTEXT="$(pick_context "${1:-}")"
TOKEN_DURATION="${2:-8h}"

echo "Using context: $CONTEXT"
kubectl config use-context "$CONTEXT"

# ── 2. derive temp username from the actual authenticated k8s identity ─────

K8S_USER="$(kubectl auth whoami -o jsonpath='{.status.userInfo.username}')"
TEMP_USER="$(printf 'holmes-%s' "$K8S_USER" | tr '[:upper:]' '[:lower:]' | tr -cs '[:alnum:]-' '-' | sed 's/-$//')"
CRB_NAME="${K8S_ASSUMED_CLUSTERROLE}-${TEMP_USER}"
KUBECONFIG_FILE="$AUTH_DIR/kubeconfig"

# ── 3. ServiceAccount ──────────────────────────────────────────────────────

if kubectl get serviceaccount "$TEMP_USER" -n "$SA_NAMESPACE" &>/dev/null; then
    echo "ServiceAccount '${TEMP_USER}' already exists."
else
    echo "Creating ServiceAccount '${TEMP_USER}'..."
    kubectl create serviceaccount "$TEMP_USER" -n "$SA_NAMESPACE"
fi

# ── 4. ClusterRoleBinding for read-only-no-secrets ────────────────────────

if kubectl get clusterrolebinding "$CRB_NAME" &>/dev/null; then
    echo "ClusterRoleBinding '${CRB_NAME}' already exists."
else
    echo "Creating ClusterRoleBinding '${CRB_NAME}'..."
    kubectl create clusterrolebinding "$CRB_NAME" \
        --clusterrole="$K8S_ASSUMED_CLUSTERROLE" \
        --serviceaccount="${SA_NAMESPACE}:${TEMP_USER}"
fi

# ── 5. Generate 24h token ──────────────────────────────────────────────────

echo "Generating token (duration: ${TOKEN_DURATION})..."
TOKEN="$(kubectl create token "$TEMP_USER" -n "$SA_NAMESPACE" --duration="${TOKEN_DURATION}")"

# ── 6. Single-cluster kubeconfig with embedded token ──────────────────────

CLUSTER_SERVER="$(kubectl config view --context="$CONTEXT" --minify \
    -o jsonpath='{.clusters[0].cluster.server}')"
CLUSTER_NAME="$(kubectl config view --context="$CONTEXT" --minify \
    -o jsonpath='{.clusters[0].name}')"
CLUSTER_CA_DATA="$(kubectl config view --context="$CONTEXT" --minify --raw \
    -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' 2>/dev/null || true)"

if [[ -z "$CLUSTER_CA_DATA" ]]; then
    CA_PATH="$(kubectl config view --context="$CONTEXT" --minify \
        -o jsonpath='{.clusters[0].cluster.certificate-authority}' 2>/dev/null || true)"
    if [[ -n "$CA_PATH" && -f "$CA_PATH" ]]; then
        CLUSTER_CA_DATA="$(base64 -w 0 < "$CA_PATH")"
    fi
fi

if [[ -n "$CLUSTER_CA_DATA" ]]; then
    CA_YAML="    certificate-authority-data: ${CLUSTER_CA_DATA}"
else
    # No CA pinned in the source kubeconfig -- leave TLS verification on the
    # system CA trust store rather than pinning nothing or disabling
    # verification. If the server cert isn't trusted, kubectl/Holmes will
    # fail closed with an x509 error when actually used.
    CA_YAML=""
fi

(umask 0177; cat > "$KUBECONFIG_FILE" <<EOF
apiVersion: v1
kind: Config
preferences: {}
clusters:
- name: ${CLUSTER_NAME}
  cluster:
    server: ${CLUSTER_SERVER}
${CA_YAML}
users:
- name: ${TEMP_USER}
  user:
    token: ${TOKEN}
contexts:
- name: ${CONTEXT}
  context:
    cluster: ${CLUSTER_NAME}
    user: ${TEMP_USER}
current-context: ${CONTEXT}
EOF
)

echo
echo "k8s temp-user setup complete."
printf '  %-14s %s\n' "Temp user:"    "$TEMP_USER"
printf '  %-14s %s\n' "Namespace:"    "$SA_NAMESPACE"
printf '  %-14s %s\n' "Context:"      "$CONTEXT"
printf '  %-14s %s\n' "Kubeconfig:"   "$KUBECONFIG_FILE"
printf '  %-14s %s\n' "Token valid:"  "$TOKEN_DURATION from now"
