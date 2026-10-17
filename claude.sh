#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"

# claude-local.sh is gitignored and optional, for env-specific setup (e.g. machine-local env vars).
# Forwarded the same args claude.sh got (e.g. "--down") so it can tell a normal run from a teardown.
if [ -f "$SCRIPT_DIR/claude-local.sh" ]; then
    bash "$SCRIPT_DIR/claude-local.sh" "$@"
fi

# Any profile-<NNN>-<name>/applications/<app>/docker-compose*.y*ml is a
# compose app bundled with that profile (e.g. profile-010-firecrawl's
# firecrawl stack, profile-070-litefuse's observability stack,
# profile-060-ntfy's notification-bridge stack): started automatically when
# the profile is active, and always stopped by --down regardless of which
# profiles are active for that invocation. No profile-specific wiring needed
# beyond dropping the compose file in place.
find_all_profile_compose_files() {
    find "$SCRIPT_DIR"/profile-*/applications -mindepth 2 -maxdepth 2 -type f \( -name 'docker-compose*.yaml' -o -name 'docker-compose*.yml' \) 2>/dev/null
}
find_profile_compose_files() {
    find "$1/applications" -mindepth 2 -maxdepth 2 -type f \( -name 'docker-compose*.yaml' -o -name 'docker-compose*.yml' \) 2>/dev/null
}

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
PROJECT_NAME="$(basename "$(pwd)")"
WORKDIR_HASH="$(pwd | sha256sum | cut -c1-8)"
WORKDIR_NAME="$PROJECT_NAME-$WORKDIR_HASH"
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

    while IFS= read -r compose_file; do
        [ -z "$compose_file" ] && continue
        echo "Stopping $(basename "$(dirname "$compose_file")")..."
        docker compose -f "$compose_file" down -v
    done < <(find_all_profile_compose_files)

    exit 0
fi

WORKDIR="$(pwd)"

# --init scaffolds a workdir's own .sandbox/ (see "`.sandbox` folder" in
# Readme.md) with one example of every file a profile can supply (except
# applications/, which needs a real compose app to be meaningful), plus a
# README.md briefing an agent working in that workdir on what each file does.
# Each file
# is inert -- comments/no-op content showing the syntax, nothing that changes
# sandbox behavior -- and only written if missing, so re-running --init never
# clobbers customizations. Also creates a starter .gitignore if missing.
if [ "${1:-}" = "--init" ]; then
    SANDBOX_DIR="$WORKDIR/.sandbox"
    mkdir -p "$SANDBOX_DIR"

    create_if_missing() {
        local path="$1"
        if [ -e "$path" ]; then
            echo "  exists, skipping: ${path#"$WORKDIR"/}"
            return 1
        fi
        cat > "$path"
        echo "  created: ${path#"$WORKDIR"/}"
        return 0
    }

    create_if_missing "$SANDBOX_DIR/.secrets.env" <<'EOF' || true
# Personal credentials for this workdir (gitignored). Each line becomes a
# `--credential` for `openshell provider create`.
#
# MY_API_TOKEN=sk-...
EOF

    create_if_missing "$SANDBOX_DIR/.env" <<'EOF' || true
# Sandbox environment variables for this workdir (gitignored). Each line
# becomes a `--env KEY=VALUE` for the sandbox, and can fill $VAR placeholders
# in this dir's policy.yaml/config.yaml uploads.
#
# MY_SERVICE_URL=https://example.internal
EOF

    create_if_missing "$SANDBOX_DIR/env" <<'EOF' || true
# Same effect as .env, but NOT gitignored -- for general-purpose values safe
# to commit and share publicly.
#
# MY_SHARED_SETTING=value
EOF

    create_if_missing "$SANDBOX_DIR/policy.yaml" <<'EOF' || true
# This file's `network_policies` key is merged into the base
# profile-000-begin/policy.yaml's (this file wins on name collision). No
# other key is read.
#
# network_policies:
#   my_service:
#     name: my-service
#     endpoints:
#       - host: $MY_SERVICE_HOST
#         port: 443
#         protocol: rest
#         enforcement: enforce
#         access: full
#     binaries:
#       - path: /usr/bin/my-cli
EOF

    create_if_missing "$SANDBOX_DIR/config.yaml" <<'EOF' || true
# Files to upload into the sandbox before it starts. `source` is a local path
# (relative to this .sandbox/ dir unless absolute) or an http(s) URL
# (downloaded once, cached under .sandbox/.cache/). `replaceEnvVars: true`
# substitutes $VAR placeholders (from this dir's .env) in the uploaded file.
#
# upload:
#   - source: ./my-config.toml
#     target: /sandbox/my-config.toml
#
# Extra host directories/files to bind-mount into the sandbox. `source` is
# absolute or relative to this .sandbox/ dir (same convention as `upload`
# above). `target` is absolute, relative to /sandbox/development/, or omitted
# (defaults to /sandbox/development/<source-folder-name>).
#
# mounts:
#   - source: ../other-project
#     target: other-project
#
# Other profiles this workdir depends on (activated automatically):
#
# profiles:
#   - wiki
#
# Set requireGPU: true if this profile needs GPU access; --gpu is passed to
# `openshell sandbox create` if any active profile sets it.
#
# requireGPU: true
#
# Ports to forward from the sandbox; each becomes a `--forward <port>` on
# `openshell sandbox create`.
#
# ports:
#   - 8000
EOF

    create_if_missing "$SANDBOX_DIR/claude-settings.json" <<'EOF' || true
{
    "$schema": "https://json.schemastore.org/claude-code-settings.json"
}
EOF

    if create_if_missing "$SANDBOX_DIR/pre-claude.sh" <<'EOF'
#!/usr/bin/env bash
# Runs on the HOST (not in the sandbox), near the start of claude.sh, before
# secrets/env/image-build/upload setup. Use for host-side prep, e.g. fetching
# a build artifact or warming a cache.
set -euo pipefail

# curl -fsSL https://example.com/data.json -o "$(dirname "${BASH_SOURCE[0]}")/data.json"
EOF
    then chmod +x "$SANDBOX_DIR/pre-claude.sh"; fi

    if create_if_missing "$SANDBOX_DIR/pre-entrypoint.sh" <<'EOF'
#!/usr/bin/env bash
# Layered onto the image and run inside the sandbox before the main shell.
# Use to re-enable a plugin profile-999-end disabled, or other one-time
# container-start setup.
set -euo pipefail

# /sandbox/.local/bin/claude plugin enable my-plugin
# /sandbox/activate-skills.sh "my-skill"
EOF
    then chmod +x "$SANDBOX_DIR/pre-entrypoint.sh"; fi

    create_if_missing "$SANDBOX_DIR/Dockerfile" <<'EOF' || true
# Always built and layered onto the image when present (regardless of active
# profiles), right before profile-999-end. The FROM line is rewritten to
# chain onto the prior layer automatically -- its value here is unused.
FROM scratch

# RUN apt-get update && apt-get install -y --no-install-recommends my-package \
#     && rm -rf /var/lib/apt/lists/*
EOF

    create_if_missing "$SANDBOX_DIR/README.md" <<'EOF' || true
# `.sandbox/`

Per-workdir customization for the `claude.sh` sandbox launcher (run from the
workdir *containing* this dir, not from here). All files below are optional —
edit what you need, delete the rest; each was created inert (comments only,
no effect on the sandbox) by `claude.sh --init`. Re-run `--init` any time —
it only writes files that don't already exist, so it never clobbers edits.

### `.secrets.env` (gitignored)
Personal credentials. Each line becomes a `--credential` for
`openshell provider create`.
```
MY_API_TOKEN=sk-...
```

### `.env` (gitignored)
Sandbox environment variables. Each line becomes a `--env KEY=VALUE` for the
sandbox, and can fill `$VAR` placeholders in this dir's `policy.yaml`/`config.yaml`.
```
MY_SERVICE_URL=https://example.internal
```

### `env` (committed)
Same effect as `.env`, but safe to commit and share publicly.
```
MY_SHARED_SETTING=value
```

### `policy.yaml`
Its `network_policies` key is merged into the base `profile-000-begin/policy.yaml`'s
(this file wins on name collision). No other key is read.
```yaml
network_policies:
  my_service:
    name: my-service
    endpoints:
      - host: $MY_SERVICE_HOST
        port: 443
        protocol: rest
        enforcement: enforce
        access: full
    binaries:
      - path: /usr/bin/my-cli
```

### `config.yaml`
`upload:` — files to upload into the sandbox before it starts. `source` is a
local path (relative to this `.sandbox/` dir unless absolute) or an http(s)
URL (downloaded once, cached under `.sandbox/.cache/`). `replaceEnvVars: true`
substitutes `$VAR` placeholders (from this dir's `.env`) in the uploaded file.
```yaml
upload:
  - source: ./my-config.toml
    target: /sandbox/my-config.toml
```
`mounts:` — extra host directories/files to bind-mount into the sandbox.
`source` is absolute or relative to this `.sandbox/` dir (same convention as
`upload`). `target` is absolute, relative to `/sandbox/development/`, or
omitted (defaults to `/sandbox/development/<source-folder-name>`).
```yaml
mounts:
  - source: ../other-project
    target: other-project
```
`profiles:` — other profiles this workdir depends on (activated automatically).
```yaml
profiles:
  - wiki
```
`requireGPU: true` — passes `--gpu` to `openshell sandbox create` if any active
profile sets it.

`ports:` — ports to forward from the sandbox; each becomes a `--forward <port>`
on `openshell sandbox create`. Unioned with any `--forward <port>` passed to
`claude.sh` itself.
```yaml
ports:
  - 8000
```

### `claude-settings.json`
Deep-merged into `~/.claude/settings.json` inside the sandbox (objects merged,
arrays concatenated — e.g. add hooks without replacing the base set).
```json
{
    "$schema": "https://json.schemastore.org/claude-code-settings.json"
}
```

### `pre-claude.sh` (executable)
Runs on the HOST (not in the sandbox), near the start of `claude.sh`, before
secrets/env/image-build/upload setup. Use for host-side prep, e.g. fetching a
build artifact or warming a cache.
```bash
curl -fsSL https://example.com/data.json -o "$(dirname "${BASH_SOURCE[0]}")/data.json"
```

### `pre-entrypoint.sh` (executable)
Layered onto the image and run inside the sandbox before the main shell. Use
to re-enable a plugin `profile-999-end` disabled, or other one-time
container-start setup.
```bash
/sandbox/.local/bin/claude plugin enable my-plugin
/sandbox/activate-skills.sh "my-skill"
```

### `Dockerfile`
Always built and layered onto the image when present (regardless of active
profiles), right before `profile-999-end`. The `FROM` line is rewritten to
chain onto the prior layer automatically — its value here is unused.
```dockerfile
FROM scratch
RUN apt-get update && apt-get install -y --no-install-recommends my-package \
    && rm -rf /var/lib/apt/lists/*
```

### `applications/<app>/docker-compose*.yaml` (not scaffolded — needs real content)
An extra compose stack, auto-started before the sandbox and auto-stopped by
`claude.sh --down`, e.g. a database or mock service this workdir's tests need.
EOF

    GITIGNORE="$WORKDIR/.gitignore"
    touch "$GITIGNORE"
    for line in '.wiki/.cache/' '.firecrawl' '.sandbox/.cache' '.pr'; do
        grep -qxF "$line" "$GITIGNORE" || { echo "$line" >> "$GITIGNORE"; echo "  added to .gitignore: $line"; }
    done

    echo "Initialized $SANDBOX_DIR"
    exit 0
fi

if ! docker ps &>/dev/null; then
    echo "Error: docker daemon is not accessible (docker ps failed)" >&2
    exit 1
fi


# Profile flags (e.g. --review) activate profile-<NNN>-<name>/ dirs (the
# number is just for ordering the dirs on disk; flags/config still refer to
# the plain <name>), which extend the base .secrets.env, .env, and
# policy.yaml (network_policies) via union. Any profile's config.yaml (the
# workdir's own .sandbox/config.yaml included) may also list dependency
# profiles under a `profiles:` key -- add_profile resolves these recursively,
# adding each dependency before the profile that declared it (so the
# declaring profile's own files still win on overlay/collision).
#
# "begin" and "end" are always-on: added first and last respectively (below),
# regardless of CLI flags. profile-000-begin/ supplies every base file
# (.secrets.env, .env, policy.yaml, claude-settings.json) that other profiles
# only overlay -- nothing else is hardcoded to a base path; code below just
# treats ${PROFILES[0]} (always "begin") as the seed and merges everything
# after it. profile-999-end/ finalizes the image (disables all baked-in
# plugins). The workdir's own .sandbox/ dir (see below) is treated the same
# way as "profile-998-workdir" -- always on, sorted right before end. No
# other profile may use number 998 or higher.
validate_port() {
    local port="$1" ctx="${2:-}"
    if ! [[ "$port" =~ ^[0-9]{1,5}$ ]] || (( port < 1 || port > 65535 )); then
        echo "Error: invalid port '$port'${ctx:+ ($ctx)}" >&2
        exit 1
    fi
}

PROFILES=()
declare -A PROFILE_DIR_OF
declare -A PROFILE_VISITING
add_profile() {
    local name="$1" dir="${2:-}"
    if [[ "$name" == *[/.]* ]]; then
        echo "Error: invalid profile name '$name'" >&2
        exit 1
    fi
    local existing
    for existing in "${PROFILES[@]}"; do
        [ "$existing" = "$name" ] && return 0
    done
    if [ -n "${PROFILE_VISITING[$name]:-}" ]; then
        echo "Error: circular profile dependency involving '$name'" >&2
        exit 1
    fi
    PROFILE_VISITING["$name"]=1
    if [ -z "$dir" ]; then
        local matches=("$SCRIPT_DIR"/profile-[0-9]*-"$name")
        if [ ! -d "${matches[0]}" ]; then
            echo "Error: unknown profile '$name' (expected directory profile-<NNN>-$name)" >&2
            exit 1
        fi
        if [ "${#matches[@]}" -gt 1 ]; then
            echo "Error: multiple directories match profile '$name': ${matches[*]}" >&2
            exit 1
        fi
        dir="${matches[0]}"
    fi
    if [ -f "$dir/config.yaml" ]; then
        local dep
        while IFS= read -r dep; do
            [ -z "$dep" ] && continue
            add_profile "$dep"
        done < <(yq -o=tsv '.profiles // [] | .[]' "$dir/config.yaml")
    fi
    PROFILES+=("$name")
    PROFILE_DIR_OF["$name"]="$dir"
}

add_profile "begin"

# --forward <port> forwards an extra port from the sandbox, unioned below with
# any ports listed in config.yaml `ports:` arrays. Every other flag is treated
# as a profile name (--<name>).
CLI_PORTS=()
ARGV=("$@")
i=0
while [ $i -lt ${#ARGV[@]} ]; do
    arg="${ARGV[$i]}"
    case "$arg" in
        --down) ;;
        --forward)
            i=$((i + 1))
            port="${ARGV[$i]:-}"
            validate_port "$port" "--forward"
            CLI_PORTS+=("$port")
            ;;
        *)
            add_profile "${arg#--}"
            ;;
    esac
    i=$((i + 1))
done

# The workdir's own .sandbox/ dir is treated as an implicit final profile
# named "workdir": it supplies the same file set (pre-claude.sh, .secrets.env,
# env/.env, policy.yaml, config.yaml uploads, claude-settings.json,
# pre-entrypoint.sh, bundled compose apps, Dockerfile) as a
# profile-<NNN>-<name>/ dir, added right before "end" so it overrides every
# CLI/config profile but is still subject to end's plugin-disable finalize
# step, exactly like any other profile.
[ -d "$WORKDIR/.sandbox" ] && add_profile "workdir" "$WORKDIR/.sandbox"

add_profile "end"

echo "Resolved profiles: ${PROFILES[*]}"

# Start each active profile's bundled compose apps (see find_all_profile_compose_files
# above) before any pre-claude.sh scripts run, so a pre-claude.sh (e.g. the
# wiki profile's scrape, which needs firecrawl reachable) can rely on them
# already being up.
for name in "${PROFILES[@]}"; do
    while IFS= read -r compose_file; do
        [ -z "$compose_file" ] && continue
        app_name="$(basename "$(dirname "$compose_file")")"
        if [ -n "$(docker compose -f "$compose_file" ps -q --status running)" ]; then
            echo "$app_name already running, skipping..."
        else
            echo "Starting $app_name..."
            docker compose -f "$compose_file" up -d
        fi
    done < <(find_profile_compose_files "${PROFILE_DIR_OF[$name]}")
done

# Optional pre-claude.sh scripts, run on the host (not in the sandbox) before
# any other setup: each active profile may provide one
# (profile-<NNN>-<name>/pre-claude.sh, run in profile order), and the workdir
# may provide its own (.sandbox/pre-claude.sh, run last so it can override
# anything a profile set up). Mirrors pre-entrypoint.sh's convention, but for
# host-side setup (e.g. scraping docs into .wiki/) instead of in-container.
for name in "${PROFILES[@]}"; do
    script="${PROFILE_DIR_OF[$name]}/pre-claude.sh"
    [ -f "$script" ] && bash "$script"
done

# ${PROFILES[0]} is always "begin" (added first, above) -- its .secrets.env
# and .env are the base files, purely by position, checked here for a
# friendly pre-flight error before anything else is built.
SECRETS_FILE="${PROFILE_DIR_OF[${PROFILES[0]}]}/.secrets.env"
ENV_FILE="${PROFILE_DIR_OF[${PROFILES[0]}]}/.env"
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
    [ -n "${TMP_SETTINGS:-}" ] && rm -f "$TMP_SETTINGS"
    [ -n "${TMP_BASE_DOCKERFILE_DIR:-}" ] && rm -rf "$TMP_BASE_DOCKERFILE_DIR"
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

SECRETS_FILES=()
for name in "${PROFILES[@]}"; do
    SECRETS_FILES+=("${PROFILE_DIR_OF[$name]}/.secrets.env")
done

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

ENV_FILES=()
for name in "${PROFILES[@]}"; do
    ENV_FILES+=("${PROFILE_DIR_OF[$name]}/.env" "${PROFILE_DIR_OF[$name]}/env")
done

ENV_ARGS=()
for f in "${ENV_FILES[@]}"; do
    [ -f "$f" ] || continue
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line// }" ]] && continue
        line="${line//\$\{PROJECT_NAME\}/$PROJECT_NAME}"
        line="${line//\$PROJECT_NAME/$PROJECT_NAME}"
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
            local tmp_sed
            tmp_sed="$(mktemp)"
            sed "s|\$$key|$escaped_val|g" "$file" > "$tmp_sed" && mv "$tmp_sed" "$file"
        done < "$f"
    done
}

# Build the final policy: ${PROFILES[0]} ("begin") supplies the full base
# policy.yaml (filesystem_policy, landlock, and its own network_policies);
# every other active profile's policy.yaml (workdir's .sandbox/policy.yaml
# included) then merges its `network_policies` on top (only that property is
# read; later profiles win over earlier ones on name collision), then $VAR
# placeholders are resolved from .env in a single pass over the merged
# result. Written to a tmp file passed to `openshell sandbox create --policy`,
# cleaned up via trap.
TMP_POLICY="$(mktemp)"
cp "${PROFILE_DIR_OF[${PROFILES[0]}]}/policy.yaml" "$TMP_POLICY"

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

for name in "${PROFILES[@]:1}"; do
    merge_network_policies "${PROFILE_DIR_OF[$name]}/policy.yaml"
done

replace_env_vars "$TMP_POLICY"

# Parse `upload` lists ({source, target} pairs) from each active profile's
# profile-<NNN>-<name>/config.yaml (the workdir's own .sandbox/ counts as a
# profile here too) into --upload args. URL sources are downloaded into
# .sandbox/.cache (gitignored) and reused on later runs; local sources are
# uploaded as-is, resolved relative to the directory containing their
# config.yaml if not absolute. An upload item may set `replaceEnvVars: true`
# to substitute $VAR placeholders in its content from the gathered ENV_FILES
# before upload (same substitution used for the policy file below).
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
    collect_uploads "${PROFILE_DIR_OF[$name]}/config.yaml" "${PROFILE_DIR_OF[$name]}"
done

# A profile requests a GPU-enabled sandbox by setting `requireGPU: true` in
# its config.yaml (workdir's .sandbox/config.yaml included); --gpu is passed
# to `openshell sandbox create` if any active profile sets it.
GPU_ARGS=()
for name in "${PROFILES[@]}"; do
    cfg="${PROFILE_DIR_OF[$name]}/config.yaml"
    [ -f "$cfg" ] || continue
    if [ "$(yq '.requireGPU // false' "$cfg")" = "true" ]; then
        GPU_ARGS=(--gpu)
        break
    fi
done

# Ports to forward from the sandbox: the union of each active profile's
# config.yaml `ports:` array (workdir's .sandbox/config.yaml included) and any
# --forward <port> CLI args; each becomes a `--forward <port>` on
# `openshell sandbox create`.
declare -A PORTS_SEEN=()
PORT_ARGS=()
add_port() {
    local port="$1"
    [ -n "${PORTS_SEEN[$port]:-}" ] && return
    PORTS_SEEN["$port"]=1
    PORT_ARGS+=(--forward "$port")
}
for name in "${PROFILES[@]}"; do
    cfg="${PROFILE_DIR_OF[$name]}/config.yaml"
    [ -f "$cfg" ] || continue
    while IFS= read -r port; do
        [ -z "$port" ] && continue
        validate_port "$port" "$cfg"
        add_port "$port"
    done < <(yq '.ports // [] | .[]' "$cfg")
done
for port in "${CLI_PORTS[@]}"; do
    add_port "$port"
done

# Build the final claude-settings.json: ${PROFILES[0]} ("begin") supplies the
# base claude-settings.json, deep-merged with every other active profile's
# claude-settings.json (e.g. profile-060-ntfy's notification hooks; the
# workdir's own .sandbox/claude-settings.json counts as a profile here too,
# applied where it falls in PROFILES order -- just before "end").
# Objects are merged key-by-key; arrays (e.g. hooks lists) are concatenated
# rather than overwritten, so a profile's hooks add to the base set instead of
# replacing it. Uploaded over the image-baked claude-settings-extra.json;
# entrypoint.sh merges that into the final ~/.claude/settings.json.
TMP_SETTINGS="$(mktemp)"
cp "${PROFILE_DIR_OF[${PROFILES[0]}]}/claude-settings.json" "$TMP_SETTINGS"

merge_claude_settings() {
    local overlay_file="$1"
    [ -f "$overlay_file" ] || return 0
    local merged; merged="$(mktemp)"
    jq -s '
      def deepmerge($a; $b):
        if ($a|type) == "object" and ($b|type) == "object" then
          reduce ($b|keys_unsorted[]) as $k ($a; .[$k] = (if $a[$k] == null then $b[$k] else deepmerge($a[$k]; $b[$k]) end))
        elif ($a|type) == "array" and ($b|type) == "array" then $a + $b
        else $b
        end;
      deepmerge(.[0]; .[1])
    ' "$TMP_SETTINGS" "$overlay_file" > "$merged"
    mv "$merged" "$TMP_SETTINGS"
}

for name in "${PROFILES[@]:1}"; do
    merge_claude_settings "${PROFILE_DIR_OF[$name]}/claude-settings.json"
done

UPLOAD_ARGS+=(--upload "$TMP_SETTINGS:/sandbox/claude-settings-extra.json")

NO_GIT_IGNORE_ARGS=()
[ ${#UPLOAD_ARGS[@]} -gt 0 ] && NO_GIT_IGNORE_ARGS+=(--no-git-ignore)

# Parse `mounts` lists ({source, target} pairs) from each active profile's
# config.yaml (the workdir's own .sandbox/config.yaml counts as a profile
# here too) into extra host bind mounts alongside the workdir bind mount
# below. A relative `source` resolves against the directory containing that
# config.yaml (same convention as `upload`) -- for the workdir's own
# config.yaml, that's $WORKDIR/.sandbox, since .sandbox/ is that profile's
# dir. `target` may be absolute (used as-is), relative (resolved under
# /sandbox/development/), or omitted (defaults to
# /sandbox/development/<source-folder-name>).
EXTRA_MOUNTS_JSON=()
collect_mounts() {
    local yaml_file="$1" base_dir="$2"
    [ -f "$yaml_file" ] || return 0
    local tsv; tsv="$(yq -o=tsv '(.mounts // [])[] | [.source, (.target // "")]' "$yaml_file")"

    while IFS=$'\t' read -r src tgt; do
        [ -z "$src" ] && continue
        [[ "$src" = /* ]] || src="$base_dir/$src"
        if [ ! -e "$src" ]; then
            echo "Error: mount source not found: $src" >&2
            exit 1
        fi
        src="$(realpath -m "$src")"
        if [ -z "$tgt" ]; then
            tgt="/sandbox/development/$(basename "$src")"
        elif [[ "$tgt" != /* ]]; then
            tgt="/sandbox/development/$tgt"
        fi
        EXTRA_MOUNTS_JSON+=("$(jq -nc --arg src "$src" --arg tgt "$tgt" '{type:"bind",source:$src,target:$tgt,read_only:false}')")
    done <<< "$tsv"
}

for name in "${PROFILES[@]}"; do
    collect_mounts "${PROFILE_DIR_OF[$name]}/config.yaml" "${PROFILE_DIR_OF[$name]}"
done

# Build driver config: bind-mount the workdir + named volume for .claude/projects,
# plus any extra mounts collected above. Same mounts under both keys so podman
# works as a drop-in docker replacement.
DRIVER_MOUNTS_ARR=(
    "{\"type\":\"bind\",\"source\":\"$(pwd)\",\"target\":\"/sandbox/development/$PROJECT_NAME\",\"read_only\":false}"
    "{\"type\":\"volume\",\"source\":\"$VOLUME_NAME\",\"target\":\"/sandbox/.claude/projects\",\"read_only\":false}"
    "${EXTRA_MOUNTS_JSON[@]}"
)
DRIVER_MOUNTS="[$(IFS=,; echo "${DRIVER_MOUNTS_ARR[*]}")]"
DRIVER_CONFIG_JSON="{\"docker\":{\"mounts\":$DRIVER_MOUNTS},\"podman\":{\"mounts\":$DRIVER_MOUNTS}}"

# Build every profile-*/Dockerfile in ascending profile-number order
# (profile-<NNN>-<name>), always, regardless of which profiles (if any) were
# activated via CLI flags for this run -- this keeps the image deterministic
# and independent of invocation args. profile-000-begin/ always sorts first
# (the true base OS image); the workdir's own .sandbox/Dockerfile, if
# present, is folded in as "profile-998-workdir" so it always sorts right
# before profile-999-end/, which always sorts last and finalizes the image by
# disabling every plugin baked in above -- so a profile's plugin (including
# one the workdir's own Dockerfile installs) is inert unless its
# pre-entrypoint.sh explicitly re-enables it at container start. Every
# Dockerfile after the first has its own FROM line discarded and rewritten to
# chain off the previous image in the sequence; the first builds straight
# from its own FROM line since there's no prior image yet. Each entry is
# "<sort-key>\t<build-context-dir>\t<image-tag>"; the workdir's tag is keyed
# by WORKDIR_HASH (not a plain name) so concurrent runs against different
# workdirs never race on the same image tag the way shared repo-profile tags
# safely can.
declare -a DOCKER_LAYERS=()
while IFS= read -r profile_dir; do
    [[ "$profile_dir" =~ ^profile-[0-9]+-(.+)$ ]] || { echo "Error: profile dir '$profile_dir' doesn't match profile-<NNN>-<name>" >&2; exit 1; }
    DOCKER_LAYERS+=("$profile_dir"$'\t'"$SCRIPT_DIR/$profile_dir"$'\t'"openshell-sandbox-${BASH_REMATCH[1]}")
done < <(find "$SCRIPT_DIR" -maxdepth 1 -type d -name 'profile-*' -printf '%f\n')
[ -d "$WORKDIR/.sandbox" ] && DOCKER_LAYERS+=("profile-998-workdir"$'\t'"$WORKDIR/.sandbox"$'\t'"openshell-sandbox-$WORKDIR_HASH")
mapfile -t DOCKER_LAYERS < <(printf '%s\n' "${DOCKER_LAYERS[@]}" | sort)

CURRENT_IMAGE=""
for entry in "${DOCKER_LAYERS[@]}"; do
    IFS=$'\t' read -r _ profile_ctx layer_image <<< "$entry"
    profile_dockerfile="$profile_ctx/Dockerfile"
    [ -f "$profile_dockerfile" ] || continue
    if [ -n "$CURRENT_IMAGE" ]; then
        tmp_dockerfile="$(mktemp)"
        sed "0,/^FROM /s|^FROM .*|FROM $CURRENT_IMAGE|" "$profile_dockerfile" > "$tmp_dockerfile"
        echo "Building profile sandbox image '$layer_image' (from '$CURRENT_IMAGE')..."
        docker build -t "$layer_image" -f "$tmp_dockerfile" "$profile_ctx"
        rm -f "$tmp_dockerfile"
    else
        echo "Building base sandbox image '$layer_image'..."
        docker build -t "$layer_image" -f "$profile_dockerfile" "$profile_ctx"
    fi
    CURRENT_IMAGE="$layer_image"
done

# $CURRENT_IMAGE is now the fully-layered image (every profile, including the
# workdir's own Dockerfile and profile-999-end's finalize step, already
# applied above). DOCKERFILE defaults to a pass-through Dockerfile pointing
# at it, since `openshell sandbox create --from` takes a Dockerfile path, not
# a bare image tag.
FROM_IMAGE="$CURRENT_IMAGE"
TMP_BASE_DOCKERFILE_DIR="$(mktemp -d)"
printf 'FROM %s\n' "$FROM_IMAGE" > "$TMP_BASE_DOCKERFILE_DIR/Dockerfile"
DOCKERFILE="$TMP_BASE_DOCKERFILE_DIR/Dockerfile"

# Optional pre-entrypoint.sh scripts: each active profile may provide one
# (profile-<NNN>-<name>/pre-entrypoint.sh, run in profile order; the workdir's
# own .sandbox/pre-entrypoint.sh counts as a profile here too, applied last so
# it can override anything a profile set up). All are layered onto the image
# under /sandbox/pre-entrypoint.d/ in a single build, and entrypoint.sh runs
# them in order before the main command.
PRE_ENTRYPOINT_SCRIPTS=()
for name in "${PROFILES[@]}"; do
    script="${PROFILE_DIR_OF[$name]}/pre-entrypoint.sh"
    [ -f "$script" ] && PRE_ENTRYPOINT_SCRIPTS+=("$script")
done

if [ ${#PRE_ENTRYPOINT_SCRIPTS[@]} -gt 0 ]; then
    PRE_ENTRYPOINT_CTX="$(mktemp -d)"
    printf 'FROM %s\n' "$FROM_IMAGE" > "$PRE_ENTRYPOINT_CTX/Dockerfile"
    i=0
    for script in "${PRE_ENTRYPOINT_SCRIPTS[@]}"; do
        i=$((i + 1))
        dest="$(printf '%02d.sh' "$i")"
        cp "$script" "$PRE_ENTRYPOINT_CTX/$dest"
        printf 'COPY %s /sandbox/pre-entrypoint.d/%s\n' "$dest" "$dest" >> "$PRE_ENTRYPOINT_CTX/Dockerfile"
    done
    FROM_IMAGE="openshell-sandbox-$WORKDIR_HASH-customized"
    echo "Building customized workdir sandbox image '$FROM_IMAGE'..."
    docker build -t "$FROM_IMAGE" -f "$PRE_ENTRYPOINT_CTX/Dockerfile" "$PRE_ENTRYPOINT_CTX"
    DOCKERFILE="$PRE_ENTRYPOINT_CTX/Dockerfile"
fi

# Create sandbox
echo "Starting sandbox '$SANDBOX_NAME'..."
echo "with policy '$TMP_POLICY'"

# --no-keep deletes the sandbox when the session ends; skipped when any port
# is forwarded so a forwarded service can keep running past the session.
NO_KEEP_ARGS=(--no-keep)
[ ${#PORT_ARGS[@]} -gt 0 ] && NO_KEEP_ARGS=()

openshell sandbox create \
    --name "$SANDBOX_NAME" \
    --from "$DOCKERFILE" \
    "${NO_KEEP_ARGS[@]}" \
    --tty \
    "${GPU_ARGS[@]}" \
    "${PORT_ARGS[@]}" \
    --env NODE_USE_ENV_PROXY=0 \
    --env "PROJECT_NAME=$PROJECT_NAME" \
    "${ENV_ARGS[@]}" \
    "${UPLOAD_ARGS[@]}" \
    "${NO_GIT_IGNORE_ARGS[@]}" \
    --provider "$PROVIDER_NAME" \
    --policy "$TMP_POLICY" \
    --driver-config-json "$DRIVER_CONFIG_JSON" \
    --no-auto-providers \
    -- /sandbox/entrypoint.sh "bash"