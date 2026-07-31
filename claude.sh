#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
FIRECRAWL_COMPOSE="$SCRIPT_DIR/applications/firecrawl/docker-compose.firecrawl.yaml"
LITEFUSE_COMPOSE="$SCRIPT_DIR/applications/litefuse/docker-compose.litefuse.yaml"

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

    mapfile -t PROVIDERS < <(openshell provider list -o json 2>/dev/null | jq -r --arg prefix "$SBX_PREFIX" '.[].name | select(startswith($prefix))')
    for p in "${PROVIDERS[@]}"; do
        echo "Deleting provider '$p'..."
        openshell provider delete "$p"
    done

    mapfile -t SANDBOXES < <(openshell sandbox list -o json 2>/dev/null | jq -r --arg prefix "$SBX_PREFIX" '.[].name | select(startswith($prefix))')
    for s in "${SANDBOXES[@]}"; do
        echo "Deleting sandbox '$s'..."
        openshell sandbox delete "$s"
    done

    echo "Stopping firecrawl..."
    docker compose -f "$FIRECRAWL_COMPOSE" down -v
    echo "Stopping litefuse..."
    docker compose -f "$LITEFUSE_COMPOSE" down -v
    exit 0
fi

if ! docker ps &>/dev/null; then
    echo "Error: docker daemon is not accessible (docker ps failed)" >&2
    exit 1
fi

# The workdir is bind-mounted directly into the sandbox, so the sandbox user
# (UID/GID 998) needs to be able to read and write it as-is on the host.
WORKDIR="$(pwd)"
BAD_PERMS=$(find "$WORKDIR" \( -type d ! -perm -o+rwx \) -o \( -type f ! -perm -o+rw \) 2>/dev/null || true)
if [ -n "$BAD_PERMS" ]; then
    echo "Error: the following paths under $WORKDIR are not world readable/writable:" >&2
    echo "$BAD_PERMS" >&2
    echo "Fix with: chmod -R a+rwX \"$WORKDIR\" (X only sets execute on dirs/existing executables, not plain files)" >&2
    exit 1
fi

# New files/dirs created under WORKDIR later (by the host or by the sandbox
# user inside the container) need the same world-rw(x) bits as above,
# regardless of whichever process's umask creates them. A default ACL on
# WORKDIR makes the kernel apply those bits at creation time automatically.
if command -v setfacl &>/dev/null && command -v getfacl &>/dev/null; then
    if ! getfacl -p "$WORKDIR" 2>/dev/null | grep -q '^default:other::rwx$'; then
        echo "Error: $WORKDIR has no default ACL granting 'other' rwx on new files/dirs." >&2
        echo "New files created here later may not be readable/writable by the sandbox user (UID/GID 998), or vice versa." >&2
        echo "Fix with: setfacl -R -d -m o::rwX \"$WORKDIR\" && setfacl -R -m o::rwX \"$WORKDIR\"" >&2
        exit 1
    fi
elif [[ "$(uname)" != "Darwin" ]]; then
    echo "Error: 'setfacl'/'getfacl' not found (apt install acl) -- required to verify default ACLs for new files under $WORKDIR." >&2
    exit 1
fi
# On macOS, default ACLs are unsupported regardless of container runtime (Docker/Podman).
# The VM + virtiofs layer handles host<->container file sharing; the world-rw check above suffices.

SECRETS_FILE="$SCRIPT_DIR/.secrets.env"
ENV_FILE="$SCRIPT_DIR/.env"
INSTANCE_HASH="$(date +%s%N | sha256sum | cut -c1-6)"
SANDBOX_NAME="${SBX_PREFIX}${WORKDIR_HASH}-${INSTANCE_HASH}"
PROVIDER_NAME="$SANDBOX_NAME"

# This instance's sandbox is created with --no-keep so it's deleted when the
# session ends; the provider has no such flag, so clean it up here instead.
# Also attempt sandbox delete as a fallback in case --no-keep didn't fire
# (e.g. the script is killed before the session starts).
cleanup() {
    [ -n "${TMP_POLICY:-}" ] && rm -f "$TMP_POLICY"
    #openshell sandbox delete "$SANDBOX_NAME" 2>/dev/null || true
    openshell provider delete "$PROVIDER_NAME" 2>/dev/null || true
}
trap cleanup EXIT

if [ ! -f "$SECRETS_FILE" ]; then
    echo "Error: secrets file not found: $SECRETS_FILE" >&2
    exit 1
fi

CREDENTIAL_ARGS=()
while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ -z "${line// }" ]] && continue
    CREDENTIAL_ARGS+=(--credential "$line")
done < "$SECRETS_FILE"

if [ ${#CREDENTIAL_ARGS[@]} -eq 0 ]; then
    echo "Error: no credentials found in $SECRETS_FILE" >&2
    exit 1
fi

if [ ! -f "$ENV_FILE" ]; then
    echo "Error: env file not found: $ENV_FILE" >&2
    exit 1
fi

ENV_ARGS=()
while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ -z "${line// }" ]] && continue
    ENV_ARGS+=(--env "$line")
done < "$ENV_FILE"

echo "Configuring provider '$PROVIDER_NAME'..."
openshell provider create --name "$PROVIDER_NAME" --type generic "${CREDENTIAL_ARGS[@]}"

# Create (or reuse) a named volume for persisting .claude/projects across runs.
if ! docker volume inspect "$VOLUME_NAME" &>/dev/null; then
    echo "Creating volume '$VOLUME_NAME'..."
    docker volume create "$VOLUME_NAME"
fi
# Ensure the volume root is owned by the sandbox user (UID/GID 998).
# Docker volumes default to root:root ownership, which the sandbox user cannot write to.
docker run --rm -v "$VOLUME_NAME:/mnt" alpine:3.24.1 chown 998:998 /mnt


# Render policy.yaml with $VAR placeholders resolved from .env, into a tmp
# file passed to `openshell sandbox create --policy`. Cleaned up via trap.
TMP_POLICY="$(mktemp)"
cp "$SCRIPT_DIR/sandbox/policy.yaml" "$TMP_POLICY"
while IFS='=' read -r key val || [ -n "$key" ]; do
    case "$key" in ''|'#'*) continue ;; esac
    tmp_sed="$(mktemp)" && sed "s|\$$key|$val|g" "$TMP_POLICY" > "$tmp_sed" && mv "$tmp_sed" "$TMP_POLICY"
done < "$ENV_FILE"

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


# Scrape docs listed in .wiki/wiki.json into .wiki/
"$SCRIPT_DIR/wiki/wiki.sh"


# Parse .sandbox/config.yaml's `upload` list ({source, target} pairs) into --upload args.
# URL sources are downloaded into .sandbox/.cache (gitignored) and reused on later runs;
# local sources are uploaded as-is, resolved relative to WORKDIR if not absolute.
# --no-git-ignore is passed on sandbox create so git-tracked local sources upload verbatim
# instead of going through openshell's gitignore-aware archive transfer.
UPLOAD_ARGS=()
UPLOAD_YAML="$WORKDIR/.sandbox/config.yaml"
if [ -f "$UPLOAD_YAML" ]; then
    UPLOAD_CACHE_DIR="$WORKDIR/.sandbox/.cache"
    UPLOAD_TSV="$(yq -o=tsv '(.upload // [])[] | [.source, .target]' "$UPLOAD_YAML")"

    while IFS=$'\t' read -r src tgt; do
        [ -z "$src" ] && continue
        if [[ "$src" =~ ^https?:// ]]; then
            mkdir -p "$UPLOAD_CACHE_DIR"
            cached="$UPLOAD_CACHE_DIR/$(echo -n "$src" | sha256sum | cut -c1-16)"
            if [ ! -f "$cached" ]; then
                echo "Downloading '$src'..."
                curl -fsSL "$src" -o "$cached"
            fi
            UPLOAD_ARGS+=(--upload "$cached:$tgt")
        else
            [[ "$src" = /* ]] || src="$WORKDIR/$src"
            if [ ! -e "$src" ]; then
                echo "Error: upload source not found: $src" >&2
                exit 1
            fi
            UPLOAD_ARGS+=(--upload "$src:$tgt")
        fi
    done <<< "$UPLOAD_TSV"
fi

# Build driver config: bind-mount the workdir as a named subdirectory under /sandbox/development/claude
# so multiple repos can sit side-by-side. Additional mounts from .sandbox/config.yaml are appended.
WORKDIR_BASENAME="$(basename "$WORKDIR")"
EXTRA_MOUNTS=""
if [ -f "$UPLOAD_YAML" ]; then
    MOUNT_TSV="$(yq -o=tsv '(.mounts // [])[] | [.source, .target]' "$UPLOAD_YAML" 2>/dev/null || true)"
    while IFS=$'\t' read -r src tgt; do
        [ -z "$src" ] && continue
        [[ "$src" = /* ]] || src="$WORKDIR/$src"
        EXTRA_MOUNTS+=",{\"type\":\"bind\",\"source\":\"$src\",\"target\":\"$tgt\",\"read_only\":false}"
    done <<< "$MOUNT_TSV"
fi
_MOUNTS="[{\"type\":\"bind\",\"source\":\"$WORKDIR\",\"target\":\"/sandbox/development/claude/$WORKDIR_BASENAME\",\"read_only\":false},{\"type\":\"volume\",\"source\":\"$VOLUME_NAME\",\"target\":\"/sandbox/.claude/projects\",\"read_only\":false}$EXTRA_MOUNTS]"
DRIVER_CONFIG_JSON="{\"docker\":{\"mounts\":$_MOUNTS},\"podman\":{\"mounts\":$_MOUNTS}}"

# Create sandbox
echo "Starting sandbox '$SANDBOX_NAME'..."
openshell sandbox create \
    --name "$SANDBOX_NAME" \
    --from "$SCRIPT_DIR/sandbox" \
    --no-keep \
    --tty \
    $( [[ "$(uname)" != "Darwin" ]] && echo --gpu ) \
    --env FIRECRAWL_API_URL=http://host.docker.internal:3002 \
    --env FIRECRAWL_API_KEY=notnecessary \
    --env NODE_USE_ENV_PROXY=0 \
    --env CLAUDE_CODE_LITEFUSE_DEBUG=true \
    "${ENV_ARGS[@]}" \
    "${UPLOAD_ARGS[@]}" \
    --no-git-ignore \
    --provider "$PROVIDER_NAME" \
    --policy "$TMP_POLICY" \
    --driver-config-json "$DRIVER_CONFIG_JSON" \
    -- /sandbox/entrypoint.sh "bash"