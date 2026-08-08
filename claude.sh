#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
FIRECRAWL_COMPOSE="$SCRIPT_DIR/applications/firecrawl/docker-compose.firecrawl.yaml"
LITEFUSE_COMPOSE="$SCRIPT_DIR/applications/litefuse/docker-compose.litefuse.yaml"
NOTIFICATION_BRIDGE_COMPOSE="$SCRIPT_DIR/applications/notification-bridge/docker-compose.yaml"

for cmd in openshell docker jq curl yq; do
    if ! command -v "$cmd" &>/dev/null; then
        echo "Error: required command not found: $cmd" >&2
        exit 1
    fi
done

# Sandboxes/providers are named "sbx-<workdir-hash>-<instance-hash>" so
# every run spawns a fresh instance without touching ones from earlier runs,
# and so --down can identify (and only delete) ones belonging to this
# launcher rather than every sandbox on the host. The workdir hash is the
# stable part (shared with the volume name below); the instance hash is a
# short hash of the current time, just to disambiguate concurrent runs
# against the same workdir. OpenShell caps names at 19 chars, so both hashes
# are kept short and the provider reuses the sandbox name as-is (no
# "-secrets" suffix).
# The volume is named after the workdir only (no instance hash) so
# .claude/projects persists across instances.
SBX_PREFIX="sbx-"
WORKDIR_HASH="$(pwd | sha256sum | cut -c1-8)"
WORKDIR_NAME="$(basename "$(pwd)")-$WORKDIR_HASH"
VOLUME_NAME="claude-projects-$WORKDIR_NAME"

if [ "${1:-}" = "--down" ]; then
    if ! docker ps &>/dev/null; then
        echo "Error: docker daemon is not accessible (docker ps failed)" >&2
        exit 1
    fi

    mapfile -t SANDBOXES < <(openshell sandbox list -o json 2>/dev/null | jq -r --arg prefix "$SBX_PREFIX" '.[].name | select(startswith($prefix))')
    for s in "${SANDBOXES[@]}"; do
        echo "Deleting sandbox '$s'..."
        openshell sandbox delete "$s"
    done

    mapfile -t PROVIDERS < <(openshell provider list -o json 2>/dev/null | jq -r --arg prefix "$SBX_PREFIX" '.[].name | select(startswith($prefix))')
    for p in "${PROVIDERS[@]}"; do
        echo "Deleting provider '$p'..."
        openshell provider delete "$p"
    done

    echo "Stopping firecrawl..."
    docker compose -f "$FIRECRAWL_COMPOSE" down -v
    echo "Stopping litefuse..."
    docker compose -f "$LITEFUSE_COMPOSE" down -v
    echo "Stopping notification-bridge..."
    docker compose -f "$NOTIFICATION_BRIDGE_COMPOSE" down -v
    exit 0
fi

if ! docker ps &>/dev/null; then
    echo "Error: docker daemon is not accessible (docker ps failed)" >&2
    exit 1
fi

# Profile flags (e.g. --review) activate profile-<name>/ dirs, which extend
# the base .secrets.env, .env, and policy.yaml (network_policies) via union.
PROFILES=()
for arg in "$@"; do
    [ "$arg" = "--down" ] && continue
    name="${arg#--}"
    if [[ "$name" == *[/.]* ]]; then
        echo "Error: invalid profile name '$name'" >&2
        exit 1
    fi
    if [ ! -d "$SCRIPT_DIR/profile-$name" ]; then
        echo "Error: unknown profile '$name' (expected directory profile-$name)" >&2
        exit 1
    fi
    PROFILES+=("$name")
done

WORKDIR="$(pwd)"

SECRETS_FILE="$SCRIPT_DIR/sandbox/.secrets.env"
WORKDIR_SECRETS_FILE="$WORKDIR/.sandbox/.secrets.env"
ENV_FILE="$SCRIPT_DIR/sandbox/.env"
WORKDIR_ENV_FILE="$WORKDIR/.sandbox/.env"
INSTANCE_HASH="$(date +%s%N | sha256sum | cut -c1-6)"
SANDBOX_NAME="${SBX_PREFIX}${WORKDIR_HASH}-${INSTANCE_HASH}"
PROVIDER_NAME="$SANDBOX_NAME"

# This instance's sandbox is created with --no-keep so it's deleted when the
# session ends; the provider has no such flag, so clean it up here instead.
# Also attempt sandbox delete as a fallback in case --no-keep didn't fire
# (e.g. the script is killed before the session starts).
PROCESSED_UPLOADS=()
cleanup() {
    [ -n "${TMP_POLICY:-}" ] && rm -f "$TMP_POLICY"
    [ -n "${PRE_ENTRYPOINT_CTX:-}" ] && rm -rf "$PRE_ENTRYPOINT_CTX"
    for f in "${PROCESSED_UPLOADS[@]}"; do rm -f "$f"; done
    #openshell sandbox delete "$SANDBOX_NAME" 2>/dev/null || true
    openshell provider delete "$PROVIDER_NAME" 2>/dev/null || true
}
trap cleanup EXIT

if [ ! -f "$SECRETS_FILE" ]; then
    echo "Error: secrets file not found: $SECRETS_FILE" >&2
    exit 1
fi

SECRETS_FILES=("$SECRETS_FILE")
for name in "${PROFILES[@]}"; do
    SECRETS_FILES+=("$SCRIPT_DIR/profile-$name/.secrets.env")
done
SECRETS_FILES+=("$WORKDIR_SECRETS_FILE")

CREDENTIAL_ARGS=()
for f in "${SECRETS_FILES[@]}"; do
    [ -f "$f" ] || continue
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line// }" ]] && continue
        CREDENTIAL_ARGS+=(--credential "$line")
    done < "$f"
done

if [ ${#CREDENTIAL_ARGS[@]} -eq 0 ]; then
    echo "Error: no credentials found in $SECRETS_FILE" >&2
    exit 1
fi

if [ ! -f "$ENV_FILE" ]; then
    echo "Error: env file not found: $ENV_FILE" >&2
    exit 1
fi

ENV_FILES=("$ENV_FILE")
for name in "${PROFILES[@]}"; do
    ENV_FILES+=("$SCRIPT_DIR/profile-$name/.env")
done
ENV_FILES+=("$WORKDIR_ENV_FILE")

ENV_ARGS=()
for f in "${ENV_FILES[@]}"; do
    [ -f "$f" ] || continue
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line// }" ]] && continue
        ENV_ARGS+=(--env "$line")
    done < "$f"
done

echo "Configuring provider '$PROVIDER_NAME'..."
openshell provider create --name "$PROVIDER_NAME" --type generic "${CREDENTIAL_ARGS[@]}"

# Create (or reuse) a named volume for persisting .claude/projects across runs.
if ! docker volume inspect "$VOLUME_NAME" &>/dev/null; then
    echo "Creating volume '$VOLUME_NAME'..."
    docker volume create "$VOLUME_NAME"
fi

# Docker volumes default to root:root ownership, which the sandbox user cannot write to.
docker run --rm -v "$VOLUME_NAME:/mnt" alpine:3.24.1 chown -R 1000:1000 /mnt

# Replace $VAR placeholders in a file with values from ENV_FILES. Values are
# sed-escaped (backslash, ampersand, and the `|` delimiter) so file content
# is inserted literally rather than interpreted as sed syntax.
replace_env_vars() {
    local file="$1"
    for f in "${ENV_FILES[@]}"; do
        [ -f "$f" ] || continue
        while IFS='=' read -r key val || [ -n "$key" ]; do
            case "$key" in ''|'#'*) continue ;; esac
            local escaped_val
            escaped_val="$(printf '%s' "$val" | sed -e 's/[\\&]/\\&/g' -e 's/|/\\|/g')"
            sed -i "s|\$$key|$escaped_val|g" "$file"
        done < "$f"
    done
}

# Build the final policy: base sandbox/policy.yaml, optionally merged with a
# workdir-supplied .sandbox/policy.yaml's `network_policies` (only that
# property is read; workdir keys win over base keys with the same name), then
# $VAR placeholders resolved from .env in a single pass over the merged
# result. Written to a tmp file passed to `openshell sandbox create --policy`,
# cleaned up via trap.
TMP_POLICY="$(mktemp)"
cp "$SCRIPT_DIR/sandbox/policy.yaml" "$TMP_POLICY"

merge_network_policies() {
    local overlay_file="$1"
    [ -f "$overlay_file" ] || return 0
    [ "$(yq '.network_policies != null' "$overlay_file")" = "true" ] || return 0
    local merged; merged="$(mktemp)"
    yq eval-all '
      select(fileIndex==0) as $base |
      select(fileIndex==1).network_policies as $overlay |
      $base | .network_policies = ($base.network_policies + $overlay)
    ' "$TMP_POLICY" "$overlay_file" > "$merged"
    mv "$merged" "$TMP_POLICY"
}

for name in "${PROFILES[@]}"; do
    merge_network_policies "$SCRIPT_DIR/profile-$name/policy.yaml"
done

WORKDIR_POLICY_YAML="$WORKDIR/.sandbox/policy.yaml"
merge_network_policies "$WORKDIR_POLICY_YAML"

replace_env_vars "$TMP_POLICY"

if [ -n "$(docker compose -f "$FIRECRAWL_COMPOSE" ps -q --status running)" ]; then
    echo "Firecrawl already running, skipping..."
else
    echo "Starting firecrawl..."
    docker compose -f "$FIRECRAWL_COMPOSE" up -d
fi

if [ -n "$(docker compose -f "$LITEFUSE_COMPOSE" ps -q --status running)" ]; then
    echo "Litefuse already running, skipping..."
else
    echo "Starting litefuse..."
    docker compose -f "$LITEFUSE_COMPOSE" up -d
fi

if [ -n "$(docker compose -f "$NOTIFICATION_BRIDGE_COMPOSE" ps -q --status running)" ]; then
    echo "notification-bridge already running, skipping..."
else
    echo "Starting notification-bridge..."
    docker compose -f "$NOTIFICATION_BRIDGE_COMPOSE" up -d
fi


# Scrape docs listed in .wiki/wiki.json into .wiki/
"$SCRIPT_DIR/wiki/wiki.sh"


# Parse `upload` lists ({source, target} pairs) from the workdir's
# .sandbox/config.yaml and each active profile's profile-<name>/config.yaml
# into --upload args. URL sources are downloaded into .sandbox/.cache
# (gitignored) and reused on later runs; local sources are uploaded as-is,
# resolved relative to the directory containing their config.yaml (the
# profile dir for profile configs, WORKDIR for the workdir config) if not
# absolute. An upload item may set `replaceEnvVars: true` to substitute
# $VAR placeholders in its content from the gathered ENV_FILES before
# upload (same substitution used for the policy file below).
# --no-git-ignore is passed on sandbox create so git-tracked local sources upload verbatim
# instead of going through openshell's gitignore-aware archive transfer.
UPLOAD_ARGS=()
UPLOAD_CACHE_DIR="$WORKDIR/.sandbox/.cache"

collect_uploads() {
    local yaml_file="$1" base_dir="$2"
    [ -f "$yaml_file" ] || return 0
    local tsv; tsv="$(yq -o=tsv '(.upload // [])[] | [.source, .target, (.replaceEnvVars // false)]' "$yaml_file")"

    while IFS=$'\t' read -r src tgt replace_vars; do
        [ -z "$src" ] && continue
        if [[ "$src" =~ ^https?:// ]]; then
            mkdir -p "$UPLOAD_CACHE_DIR"
            cached="$UPLOAD_CACHE_DIR/$(echo -n "$src" | sha256sum | cut -c1-16)"
            if [ ! -f "$cached" ]; then
                echo "Downloading '$src'..."
                curl -fsSL "$src" -o "$cached"
            fi
            src="$cached"
        else
            [[ "$src" = /* ]] || src="$base_dir/$src"
            if [ ! -e "$src" ]; then
                echo "Error: upload source not found: $src" >&2
                exit 1
            fi
        fi

        if [ "$replace_vars" = "true" ]; then
            local processed; processed="$(mktemp)"
            cp "$src" "$processed"
            replace_env_vars "$processed"
            PROCESSED_UPLOADS+=("$processed")
            src="$processed"
        fi

        UPLOAD_ARGS+=(--upload "$src:$tgt")
    done <<< "$tsv"
}

for name in "${PROFILES[@]}"; do
    collect_uploads "$SCRIPT_DIR/profile-$name/config.yaml" "$SCRIPT_DIR/profile-$name"
done
collect_uploads "$WORKDIR/.sandbox/config.yaml" "$WORKDIR"

NO_GIT_IGNORE_ARGS=()
[ ${#UPLOAD_ARGS[@]} -gt 0 ] && NO_GIT_IGNORE_ARGS+=(--no-git-ignore)

# Build driver config: bind-mount the workdir + named volume for .claude/projects
DRIVER_CONFIG_JSON="{\"docker\":{\"mounts\":[{\"type\":\"bind\",\"source\":\"$(pwd)\",\"target\":\"/sandbox/development/claude\",\"read_only\":false},{\"type\":\"volume\",\"source\":\"$VOLUME_NAME\",\"target\":\"/sandbox/.claude/projects\",\"read_only\":false}]}}"

# Build the base sandbox image ourselves (rather than handing --from a raw
# Dockerfile dir) so a workdir-supplied .sandbox/Dockerfile can FROM it and
# layer on customizations. WORKDIR_HASH keeps the overlay tag stable across
# runs against the same workdir, same as SANDBOX_NAME/VOLUME_NAME above.
BASE_IMAGE="openshell-sandbox-base"
DOCKERFILE="$SCRIPT_DIR/sandbox/Dockerfile"
echo "Building base sandbox image '$BASE_IMAGE'..."
docker build -t "$BASE_IMAGE" -f "$DOCKERFILE" "$SCRIPT_DIR/sandbox"

FROM_IMAGE="$BASE_IMAGE"
WORKDIR_DOCKERFILE="$WORKDIR/.sandbox/Dockerfile"
if [ -f "$WORKDIR_DOCKERFILE" ]; then
    FROM_IMAGE="openshell-sandbox-$WORKDIR_HASH"
    echo "Building workdir sandbox image '$FROM_IMAGE'..."
    docker build -t "$FROM_IMAGE" -f "$WORKDIR_DOCKERFILE" "$WORKDIR/.sandbox/"
    DOCKERFILE=$WORKDIR_DOCKERFILE
fi

# If the workdir provides a pre-entrypoint.sh, layer one more image on top
# that copies it in; entrypoint.sh runs it first if present.
WORKDIR_PRE_ENTRYPOINT="$WORKDIR/.sandbox/pre-entrypoint.sh"
if [ -f "$WORKDIR_PRE_ENTRYPOINT" ]; then
    PRE_ENTRYPOINT_CTX="$(mktemp -d)"
    cp "$WORKDIR_PRE_ENTRYPOINT" "$PRE_ENTRYPOINT_CTX/pre-entrypoint.sh"
    printf 'FROM %s\nCOPY pre-entrypoint.sh /sandbox/pre-entrypoint.sh\n' "$FROM_IMAGE" > "$PRE_ENTRYPOINT_CTX/Dockerfile"
    FROM_IMAGE="openshell-sandbox-$WORKDIR_HASH-customized"
    echo "Building customized workdir sandbox image '$FROM_IMAGE'..."
    docker build -t "$FROM_IMAGE" -f "$PRE_ENTRYPOINT_CTX/Dockerfile" "$PRE_ENTRYPOINT_CTX"
    DOCKERFILE="$PRE_ENTRYPOINT_CTX/Dockerfile"
fi

# Create sandbox
echo "Starting sandbox '$SANDBOX_NAME'..."
echo "with policy '$TMP_POLICY'"
openshell sandbox create \
    --name "$SANDBOX_NAME" \
    --from "$DOCKERFILE" \
    --no-keep \
    --tty \
    --gpu \
    --env FIRECRAWL_API_URL=http://host.docker.internal:3002 \
    --env FIRECRAWL_API_KEY=notnecessary \
    --env NODE_USE_ENV_PROXY=0 \
    --env CLAUDE_CODE_LITEFUSE_DEBUG=true \
    --env GOPATH=/sandbox/go \
    --env DISPLAY=:99 \
    --env PLAYWRIGHT_BROWSERS_PATH=/sandbox/browsers \
    "${ENV_ARGS[@]}" \
    "${UPLOAD_ARGS[@]}" \
    "${NO_GIT_IGNORE_ARGS[@]}" \
    --provider "$PROVIDER_NAME" \
    --policy "$TMP_POLICY" \
    --driver-config-json "$DRIVER_CONFIG_JSON" \
    --no-auto-providers \
    -- /sandbox/entrypoint.sh "bash"