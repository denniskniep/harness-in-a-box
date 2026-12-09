#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"

# Escape hatch: `claude.sh docker-vm <args>` is docker-vm.sh, run from
# the same cwd (its workdir key), with no launcher setup or host-tool gate
# (the VM script checks only what its own command needs).
if [ "${1:-}" = "docker-vm" ]; then
    shift
    exec "$SCRIPT_DIR/docker-vm.sh" "$@"
fi

# --help must work even when the host tools below are missing.
if [ "${1:-}" = "--help" ] || [ "${1:-}" = "help" ]; then
    cat <<'EOF'
Usage: claude.sh [command] [options]

Launch Claude Code in an OpenShell sandbox for the current workdir.

Commands:
  (no command)        Build the image and start a new sandbox session
  help                Show this help
  down [--all]        Delete this workdir's sandboxes/providers and stop its Docker VM
                      (--all: every workdir's, plus all profile compose apps)
  connect [sandbox]   Open another shell into a running sandbox; the name picks one when this workdir has several
  ls [--all]          List this workdir's sandboxes (--all: every workdir) as a table
  init                Scaffold a workdir .sandbox/ with example optional config files
  use-vm              Switch the OpenShell gateway to the microVM compute driver
  use-docker          Switch the OpenShell gateway to the Docker compute driver
  docker-vm <args>    Run docker-vm.sh directly

Options:
  --forward <port>    Forward an extra port from the sandbox (repeatable)
  --<profile>         Activate the profile-<NNN>-<profile> profile (e.g. --firecrawl)

Profiles can also be activated via a workdir .sandbox/config.yaml `profiles:` list.
EOF
    exit 0
fi

# Per-run temp dir, exported so .profile-local/pre-claude.sh can drop generated files into it; removed on exit.
CLAUDE_RUN_TMP="$(mktemp -d)"
export CLAUDE_RUN_TMP
trap 'rm -rf "$CLAUDE_RUN_TMP"' EXIT

# Optional machine-local profile (gitignored): .profile-local/ is a full
# profile directory (same files as profile-<NNN>-<name>/) that is always
# active, so it never needs a flag. It joins the normal pipeline right after
# "begin". (Its down-claude.sh still runs on --down --all; see below.)
LOCAL_PROFILE_DIR="$SCRIPT_DIR/.profile-local"

# Any profile-<NNN>-<name>/applications/<app>/docker-compose*.y*ml is a
# compose app bundled with that profile (e.g. profile-010-firecrawl's
# firecrawl stack, profile-070-litefuse's observability stack,
# profile-060-ntfy's notification-bridge stack): started automatically when
# the profile is active, and stopped by --down --all regardless of which
# profiles are active for that invocation (plain --down leaves them running).
# No profile-specific wiring needed beyond dropping the compose file in place.
find_all_profile_compose_files() {
    find "$SCRIPT_DIR"/profile-*/applications "$LOCAL_PROFILE_DIR"/applications -mindepth 2 -maxdepth 2 -type f \( -name 'docker-compose*.yaml' -o -name 'docker-compose*.yml' \) 2>/dev/null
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

# ls [--all]: table of this launcher's sandboxes for this workdir, or every
# workdir with --all. Status is the gateway phase (Ready/Completed/Error/...);
# profiles come from the per-profile `profile.<name>` labels set at create time
# (begin/end omitted there); ports come from the gateway's live forward list,
# so ad-hoc/additional forwards show up too.
if [ "${1:-}" = "ls" ]; then
    LS_PREFIX="${SBX_PREFIX}${WORKDIR_HASH}-"
    [ "${2:-}" = "--all" ] && LS_PREFIX="$SBX_PREFIX"
    if ! SANDBOX_JSON="$(openshell sandbox list -o json 2>/dev/null)"; then
        echo "Error: could not list sandboxes (openshell sandbox list failed)" >&2
        exit 1
    fi
    ROWS="$(printf '%s' "$SANDBOX_JSON" | jq -r --arg prefix "$LS_PREFIX" '
        (.sandboxes // [])[]
        | select(.name | startswith($prefix))
        | (.labels // {}) as $l
        | ([$l | keys[] | select(startswith("profile.")) | ltrimstr("profile.")] | sort | join(".")) as $profiles
        | [.name, (.phase // "-"), ($l["workdir"] // "-"), (if $profiles == "" then "-" else $profiles end)]
        | @tsv
    ')"
    if [ -z "$ROWS" ]; then
        echo "No sandboxes."
        exit 0
    fi

    declare -A FWD_PORTS=()
    FORWARD_JSON="$(openshell forward list -o json 2>/dev/null || true)"
    if [ -n "$FORWARD_JSON" ]; then
        # tolerate either a bare array or a {forwards:[...]} envelope
        while IFS=$'\t' read -r fwd_sbx fwd_port; do
            [ -z "$fwd_sbx" ] && continue
            FWD_PORTS["$fwd_sbx"]="${FWD_PORTS[$fwd_sbx]:+${FWD_PORTS[$fwd_sbx]},}$fwd_port"
        done < <(printf '%s' "$FORWARD_JSON" | jq -r '
            (if type == "array" then . else (.forwards // []) end)[]
            | select(.alive != false)
            | [.sandbox, (.port | tostring)] | @tsv
        ' | sort -t$'\t' -k1,1 -k2,2n)
    fi

    {
        printf 'NAME\tSTATUS\tWORKDIR\tPROFILES\tPORT-FORWARDS\n'
        while IFS=$'\t' read -r sbx_name sbx_phase sbx_workdir sbx_profiles; do
            [ -z "$sbx_name" ] && continue
            printf '%s\t%s\t%s\t%s\t%s\n' "$sbx_name" "$sbx_phase" "$sbx_workdir" "${sbx_profiles//./,}" "${FWD_PORTS[$sbx_name]:--}"
        done <<< "$ROWS"
    } | if command -v column >/dev/null 2>&1; then column -t -s $'\t'; else cat; fi
    exit 0
fi

# --use-vm / --use-docker: point the gateway at the microVM or Docker compute
# driver (see Readme "Use VM Driver"), validate, restart it, and exit.
# shortcut: yq rewrites the toml without its comments (a .bak is kept), fine
# for this small file; the VM tables only get defaults if missing.
switch_compute_driver() {
    local driver="$1" cfg="${OPENSHELL_GATEWAY_CONFIG:-$HOME/.config/openshell/gateway.toml}"
    if [ ! -f "$cfg" ]; then
        echo "Error: gateway config not found: $cfg (see Readme 'Enable driver config and bind mounts')" >&2
        exit 1
    fi
    cp "$cfg" "$cfg.bak"
    DRIVER="$driver" yq -p toml -o toml -i '.openshell.gateway.compute_driver = strenv(DRIVER)' "$cfg"
    # claude.sh passes its mounts via --driver-config-json, which the driver
    # ignores/rejects unless these three are set (see Readme).
    DRIVER="$driver" yq -p toml -o toml -i '
        .openshell.drivers[strenv(DRIVER)].allow_driver_config = true |
        .openshell.drivers[strenv(DRIVER)].enable_bind_mounts = true |
        .openshell.drivers[strenv(DRIVER)].resource_admission.enabled = false' "$cfg"
    if [ "$driver" = "vm" ]; then
        yq -p toml -o toml -i '
            .openshell.drivers.vm.mem_mib = (.openshell.drivers.vm.mem_mib // 4096) |
            .openshell.drivers.vm.vcpus = (.openshell.drivers.vm.vcpus // 2) |
            .openshell.drivers.vm.default_image = (.openshell.drivers.vm.default_image // "ghcr.io/nvidia/openshell-community/sandboxes/base:fffb6b2") |
            .openshell.drivers.vm.bootstrap_image = (.openshell.drivers.vm.bootstrap_image // "ghcr.io/nvidia/openshell-community/sandboxes/base:fffb6b2")' "$cfg"
    fi
    if ! openshell-gateway config preflight --path "$cfg"; then
        mv "$cfg.bak" "$cfg"
        echo "Error: preflight failed, restored previous $cfg" >&2
        exit 1
    fi
    systemctl --user restart openshell-gateway
    echo "Gateway now uses the '$driver' compute driver."
}
case "${1:-}" in
    --use-vm|use-vm) switch_compute_driver vm; exit 0 ;;
    --use-docker|use-docker) switch_compute_driver docker; exit 0 ;;
esac

if [ "${1:-}" = "--down" ] || [ "${1:-}" = "down" ]; then
    # Plain `down` tears down this workdir only (its sandboxes/providers and
    # its Docker VM); `down --all` additionally stops every other workdir's
    # sandboxes/providers/VM, then all profile compose apps and down hooks.
    DOWN_ALL=0
    [ "${2:-}" = "--all" ] && DOWN_ALL=1

    if ! docker ps &>/dev/null; then
        echo "Error: docker daemon is not accessible (docker ps failed)" >&2
        exit 1
    fi

    DOWN_PREFIX="$SBX_PREFIX"
    [ "$DOWN_ALL" -eq 0 ] && DOWN_PREFIX="${SBX_PREFIX}${WORKDIR_HASH}-"

    mapfile -t SANDBOXES < <(openshell sandbox list -o json 2>/dev/null | jq -r --arg prefix "$DOWN_PREFIX" '(.sandboxes // [])[].name | select(startswith($prefix))')
    for s in "${SANDBOXES[@]}"; do
        echo "Deleting sandbox '$s'..."
        openshell sandbox delete "$s"
    done

    mapfile -t PROVIDERS < <(openshell provider list -o json 2>/dev/null | jq -r --arg prefix "$DOWN_PREFIX" '(.providers // [])[].name | select(startswith($prefix))')
    for p in "${PROVIDERS[@]}"; do
        echo "Deleting provider '$p'..."
        openshell provider delete "$p"
    done

    if [ "$DOWN_ALL" -eq 1 ]; then
        "$SCRIPT_DIR/docker-vm.sh" down --all ||
            echo "Warning: could not stop every Docker VM" >&2
    else
        "$SCRIPT_DIR/docker-vm.sh" down --workdir "$PWD" ||
            echo "Warning: could not stop this workdir's Docker VM" >&2
    fi

    if [ "$DOWN_ALL" -eq 1 ]; then
        # Optional down-claude.sh hooks: run on the host for every profile
        # found on disk -- like the compose apps below, regardless of which
        # profiles were active -- so a profile can release long-lived host
        # resources. .profile-local/ first, then profile-*/ ascending,
        # workdir's .sandbox/ last; each hook must be idempotent.
        for down_dir in "$LOCAL_PROFILE_DIR" "$SCRIPT_DIR"/profile-* "$PWD/.sandbox"; do
            [ -f "$down_dir/down-claude.sh" ] && bash "$down_dir/down-claude.sh"
        done

        while IFS= read -r compose_file; do
            [ -z "$compose_file" ] && continue
            echo "Stopping $(basename "$(dirname "$compose_file")")..."
            docker compose -f "$compose_file" down -v
        done < <(find_all_profile_compose_files)
    fi

    exit 0
fi

# --connect: open another interactive shell into this workdir's already
# running sandbox instead of creating a new one. exec starts a fresh shell
# (no SSH/editor setup) in the same container and workdir; with more than one
# instance for this workdir, pass the sandbox name to pick one.
if [ "${1:-}" = "--connect" ] || [ "${1:-}" = "connect" ]; then
    CONNECT_NAME="${2:-}"
    if [ -z "$CONNECT_NAME" ]; then
        mapfile -t WORKDIR_SANDBOXES < <(openshell sandbox list -o json 2>/dev/null | jq -r --arg prefix "${SBX_PREFIX}${WORKDIR_HASH}-" '(.sandboxes // [])[].name | select(startswith($prefix))')
        if [ ${#WORKDIR_SANDBOXES[@]} -eq 0 ]; then
            echo "Error: no running sandbox for this workdir (start one with claude.sh first)" >&2
            exit 1
        fi
        if [ ${#WORKDIR_SANDBOXES[@]} -gt 1 ]; then
            echo "Error: multiple running sandboxes for this workdir, pass one to connect:" >&2
            printf '  claude.sh connect %s\n' "${WORKDIR_SANDBOXES[@]}" >&2
            exit 1
        fi
        CONNECT_NAME="${WORKDIR_SANDBOXES[0]}"
    fi
    # exec skips the EXIT trap above, so remove the (unused) per-run tmp dir.
    rm -rf "$CLAUDE_RUN_TMP"
    exec openshell sandbox exec -n "$CONNECT_NAME" --tty \
        --workdir "/sandbox/development/$PROJECT_NAME" -- /bin/bash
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
if [ "${1:-}" = "--init" ] || [ "${1:-}" = "init" ]; then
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
#
# Fine-grained HTTP example: replace `access: full` with a `rules:` list to
# allow only specific method/path combinations. `path` is a glob (`**` matches
# any suffix); any request not matched by an `allow` rule is denied.
#
# network_policies:
#   my_api:
#     name: my-api
#     endpoints:
#       - host: $MY_SERVICE_HOST
#         port: 443
#         protocol: rest
#         enforcement: enforce
#         rules:
#           - allow:
#               method: GET
#               path: "/api/v1/**"
#           - allow:
#               method: POST
#               path: "/api/v1/items"
#     binaries:
#       - path: /usr/bin/curl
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

    if create_if_missing "$SANDBOX_DIR/down-claude.sh" <<'EOF'
#!/usr/bin/env bash
# Runs on the HOST (not in the sandbox) on `claude.sh --down`, before bundled
# compose apps are stopped. Use to release long-lived host resources set up by
# pre-claude.sh. Must be idempotent (it runs regardless of active profiles).
set -euo pipefail

# rm -f "$(dirname "${BASH_SOURCE[0]}")/data.json"
EOF
    then chmod +x "$SANDBOX_DIR/down-claude.sh"; fi

    if create_if_missing "$SANDBOX_DIR/pre-entrypoint.sh" <<'EOF'
#!/usr/bin/env bash
# Layered onto the image and run inside the sandbox before the main shell.
# Use to re-enable a plugin profile-999-end disabled, or other one-time
# container-start setup.
set -euo pipefail

# /sandbox/enable-plugin.sh my-plugin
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
container-start setup. `claude plugin enable` fails on an already-enabled
plugin, which would abort this script under `set -e` since it may run more
than once against the same container state -- use `/sandbox/enable-plugin.sh`
instead, which treats "already enabled" as success but still propagates any
other failure.
```bash
/sandbox/enable-plugin.sh my-plugin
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
# way as "profile-998-workdir" -- always on, sorted right before end. The
# gitignored .profile-local/ dir is the same deal: always on, named "local",
# added right after begin so it overrides the base but no repo profile. No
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

# The gitignored .profile-local/ dir is always active as profile "local",
# right after begin so its files override the base but nothing else.
[ -d "$LOCAL_PROFILE_DIR" ] && add_profile "local" "$LOCAL_PROFILE_DIR"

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

# Resolve every active profile's config.yaml `mounts:` blocks (the workdir's
# own .sandbox/config.yaml counts as a profile) into TSV `source<TAB>target`
# lines. A relative `source` resolves against the directory containing that
# config.yaml (same convention as `upload`); `target` is absolute, resolved
# under /sandbox/development/ when relative, or defaults to
# /sandbox/development/<source-folder-name>. Computed and exported before any
# pre-claude.sh runs so profiles that must mirror these host paths into their
# own environment (profile-090-docker's microVM) share exactly the same set.
resolve_mounts() {
    local name yaml_file base_dir tsv src tgt
    for name in "${PROFILES[@]}"; do
        yaml_file="${PROFILE_DIR_OF[$name]}/config.yaml"
        base_dir="${PROFILE_DIR_OF[$name]}"
        [ -f "$yaml_file" ] || continue
        tsv="$(yq -o=tsv '(.mounts // [])[] | [.source, (.target // "")]' "$yaml_file")"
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
            printf '%s\t%s\n' "$src" "$tgt"
        done <<< "$tsv"
    done
}
CLAUDE_BIND_MOUNTS="$(resolve_mounts)"
export CLAUDE_BIND_MOUNTS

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

# Optional per-run overlay generated by any pre-claude.sh in this run's temp
# dir ($CLAUDE_RUN_TMP/profile): the same file set as a profile dir (env/.env,
# config.yaml, policy.yaml, uploads, ...), active for this run only. Placed
# after the workdir profile and before "end" so it can inject values that only
# exist at runtime (e.g. dynamically allocated ports). "end" stays last.
if [ -d "$CLAUDE_RUN_TMP/profile" ]; then
    have_run=0
    for name in "${PROFILES[@]}"; do [ "$name" = "run" ] && have_run=1; done
    if [ "$have_run" = 0 ]; then
        PROFILES=("${PROFILES[@]:0:${#PROFILES[@]}-1}" "run" "${PROFILES[@]: -1}")
        PROFILE_DIR_OF["run"]="$CLAUDE_RUN_TMP/profile"
    fi
fi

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
# Every exit-time cleanup step lives in this one function/trap -- `trap EXIT`
# replaces rather than stacks, so any later `trap ... EXIT` in this script
# would silently drop everything registered here, including the provider
# delete (this previously happened via the temp provider-profile file's own
# trap below, which clobbered this one and left $PROVIDER_NAME never deleted).
FORWARD_PID=""
EXTRA_PORTS=()
cleanup() {
    rm -rf "$CLAUDE_RUN_TMP"
    [ -n "${TMP_POLICY:-}" ] && rm -f "$TMP_POLICY"
    [ -n "${TMP_SETTINGS:-}" ] && rm -f "$TMP_SETTINGS"
    [ -n "${PRE_ENTRYPOINT_CTX:-}" ] && rm -rf "$PRE_ENTRYPOINT_CTX"
    [ -n "${PROFILE_FILE:-}" ] && rm -f "$PROFILE_FILE"
    [ -n "${UPLOAD_STAGING_DIR:-}" ] && rm -rf "$UPLOAD_STAGING_DIR"
    # --no-keep (see sandbox create below) deletes the sandbox when the
    # session ends; the provider has no such flag, so clean it up here
    # instead. Also attempt sandbox delete as a fallback in case --no-keep
    # didn't fire (e.g. the script is killed before the session starts).
    [ -n "${FORWARD_PID:-}" ] && kill "$FORWARD_PID" 2>/dev/null
    for port in "${EXTRA_PORTS[@]}"; do
        openshell forward stop "$port" "$SANDBOX_NAME" >/dev/null 2>&1 || true
    done
    openshell sandbox delete "$SANDBOX_NAME" >/dev/null 2>&1 || true
    openshell provider delete "$PROVIDER_NAME" >/dev/null 2>&1 || true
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
CREDENTIAL_KEYS=()

for f in "${SECRETS_FILES[@]}"; do
    [ -f "$f" ] || continue
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line// }" ]] && continue

        # tolerate "export KEY=value" and CRLF line endings
        line="${line%$'\r'}"
        line="${line#"${line%%[![:space:]]*}"}"   # trim leading whitespace
        line="${line#export }"

        if [[ "$line" != *=* ]]; then
            echo "Error: '$line' in $f is not KEY=VALUE" >&2
            exit 1
        fi

        key="${line%%=*}"
        key="${key//[[:space:]]/}"
        if [[ ! "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
            echo "Error: invalid credential name '$key' in $f" >&2
            exit 1
        fi

        CREDENTIAL_ARGS+=(--credential "$line")
        CREDENTIAL_KEYS+=("$key")
    done < "$f"
done

if [ ${#CREDENTIAL_ARGS[@]} -eq 0 ]; then
    echo "Error: no credentials found in ${SECRETS_FILES[*]}" >&2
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

SUFFIX="$(date +%s)-$$"
PROFILE_ID="profile-tmp-${SUFFIX}"
PROVIDER_NAME="${PROVIDER_NAME:-provider-tmp-${SUFFIX}}"

# de-duplicate keys, keep order
mapfile -t UNIQUE_KEYS < <(printf '%s\n' "${CREDENTIAL_KEYS[@]}" | awk '!seen[$0]++')
ENV_VARS_YAML="$(printf '%s, ' "${UNIQUE_KEYS[@]}")"
ENV_VARS_YAML="${ENV_VARS_YAML%, }"

PROFILE_FILE="$(mktemp --suffix=.yaml)"

cat > "$PROFILE_FILE" <<EOF
id: ${PROFILE_ID}
display_name: ${PROFILE_ID}
description: Static API key
category: other
credentials:
  - name: api_key
    env_vars: [${ENV_VARS_YAML}]
    required: true
EOF

echo "Importing profile '$PROFILE_ID' (env vars: ${UNIQUE_KEYS[*]})..."
# NOTE: verify the exact subcommand/flags for your openshell version
openshell provider profile import --file "$PROFILE_FILE" || {
    echo "Error: profile import failed" >&2
    exit 1
}


echo "Configuring provider '$PROVIDER_NAME'..."
openshell provider create \
    --name "$PROVIDER_NAME" \
    --type "$PROFILE_ID" \
    "${CREDENTIAL_ARGS[@]}"


# Create (or reuse) a named volume for persisting .claude/projects across runs.
if ! docker volume inspect "$VOLUME_NAME" &>/dev/null; then
    echo "Creating volume '$VOLUME_NAME'..."
    docker volume create "$VOLUME_NAME"
fi

# The VM driver only accepts bind mounts (no named volumes), so it gets a host
# dir instead, outside /tmp (see UPLOAD_STAGING_BASE below for why).
PROJECTS_BIND_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/claude-sandbox/$VOLUME_NAME"
mkdir -p "$PROJECTS_BIND_DIR"

# Docker volumes default to root:root ownership, which the sandbox user cannot write to.
docker run --rm -v "$VOLUME_NAME:/mnt" -v "$PROJECTS_BIND_DIR:/mnt-bind" alpine:3.24.1 chown -R 1000:1000 /mnt /mnt-bind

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

inject_credential_binding() {
    local policy_file="$1"
    [ -n "${PROVIDER_NAME:-}" ] || { echo "PROVIDER_NAME not set" >&2; return 1; }
    export PROVIDER_NAME

    yq -i '
      (.network_policies[]?.endpoints[]?
        | select((.protocol // "") | test("^(rest|websocket|graphql|mcp|json-rpc)$"))
        | select(has("credential_binding") | not))
      |= . + {"credential_binding": {"provider": strenv(PROVIDER_NAME)}}
    ' "$policy_file"
}

replace_env_vars "$TMP_POLICY"
inject_credential_binding "$TMP_POLICY"

# Parse `upload` lists ({source, target} pairs) from each active profile's
# profile-<NNN>-<name>/config.yaml (the workdir's own .sandbox/ counts as a
# profile here too) into files staged under UPLOAD_STAGING_DIR, mirroring
# each entry's absolute target path (e.g. target /sandbox/foo lands at
# UPLOAD_STAGING_DIR/sandbox/foo). UPLOAD_STAGING_DIR is bind-mounted into
# the sandbox at /sandbox/.upload-staging (see DRIVER_MOUNTS_ARR below); since
# `sandbox create` doesn't allow --upload alongside a trailing command,
# entrypoint.sh copies everything under that mount to its real target path
# before anything else runs. URL sources are downloaded into .sandbox/.cache
# (gitignored) and reused on later runs; local sources are copied as-is,
# resolved relative to the directory containing their config.yaml if not
# absolute. An upload item may set `replaceEnvVars: true` to substitute $VAR
# placeholders in its content from the gathered ENV_FILES before staging
# (same substitution used for the policy file below).
# Not under /tmp: openshell-gateway runs with systemd PrivateTmp=true, so it
# can't see host /tmp and fails the bind mount ("bind source path does not exist").
UPLOAD_STAGING_BASE="${XDG_RUNTIME_DIR:-$HOME/.cache}"
mkdir -p "$UPLOAD_STAGING_BASE"
UPLOAD_STAGING_DIR="$(mktemp -d -p "$UPLOAD_STAGING_BASE" claude-upload.XXXXXX)"
UPLOAD_CACHE_DIR="$WORKDIR/.sandbox/.cache"

collect_uploads() {
    local yaml_file="$1" base_dir="$2"
    [ -f "$yaml_file" ] || return 0
    local tsv; tsv="$(yq -o=tsv '(.upload // [])[] | [.source, .target, (.replaceEnvVars // false)]' "$yaml_file")"

    while IFS=$'\t' read -r src tgt replace_vars; do
        [ -z "$src" ] && continue
        if [[ "$tgt" != /* ]]; then
            echo "Error: upload target must be absolute: '$tgt' (source: $src)" >&2
            exit 1
        fi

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

        local dest="$UPLOAD_STAGING_DIR$tgt"
        mkdir -p "$(dirname "$dest")"
        cp "$src" "$dest"

        if [ "$replace_vars" = "true" ]; then
            replace_env_vars "$dest"
        fi
    done <<< "$tsv"
}

for name in "${PROFILES[@]}"; do
    collect_uploads "${PROFILE_DIR_OF[$name]}/config.yaml" "${PROFILE_DIR_OF[$name]}"
done

# The sandbox user (UID 1000) needs read access to staged files regardless of
# host ownership/umask -- same reasoning as the volume chown above.
chmod -R a+rX "$UPLOAD_STAGING_DIR"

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
    # Forwards bind the host's 127.0.0.1. Skip a port already in use there
    # rather than letting `sandbox create` fail (or the background extra-port
    # loop below fail silently) after the image build.
    if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
        echo "⚠️  Host port '$port' is already in use; not forwarding it (forwarded ports listen on 127.0.0.1)" >&2
        return
    fi
    # `sandbox create` accepts --forward only once: the first port rides on it,
    # the rest are added with `openshell forward start` once the sandbox is up.
    if [ ${#PORT_ARGS[@]} -eq 0 ]; then
        PORT_ARGS+=(--forward "$port")
    else
        EXTRA_PORTS+=("$port")
    fi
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
# replacing it. Staged (like the uploads above) to /sandbox/claude-settings-extra.json;
# entrypoint.sh merges that over the image-baked settings into the final
# ~/.claude/settings.json.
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
# Optional per-run overlay generated by .profile-local/pre-claude.sh in this run's temp dir.
merge_claude_settings "$CLAUDE_RUN_TMP/claude-settings.json"

mkdir -p "$UPLOAD_STAGING_DIR/sandbox"
cp "$TMP_SETTINGS" "$UPLOAD_STAGING_DIR/sandbox/claude-settings-extra.json"
chmod a+r "$UPLOAD_STAGING_DIR/sandbox/claude-settings-extra.json"

# Re-resolve `mounts` now that the per-run overlay (which a pre-claude.sh may
# have created) is part of PROFILES, and turn the TSV into driver mount JSON.
EXTRA_MOUNTS_JSON=()
CLAUDE_BIND_MOUNTS="$(resolve_mounts)"
while IFS=$'\t' read -r src tgt; do
    [ -z "$src" ] && continue
    EXTRA_MOUNTS_JSON+=("$(jq -nc --arg src "$src" --arg tgt "$tgt" '{type:"bind",source:$src,target:$tgt,read_only:false}')")
done <<< "$CLAUDE_BIND_MOUNTS"

# Build driver config: bind-mount the workdir + named volume for .claude/projects,
# the upload staging dir (see collect_uploads above; entrypoint.sh copies its
# contents to their real target paths), plus any extra mounts collected
# above. Same mounts under both keys so podman works as a drop-in docker
# replacement.
# The vm driver rejects `volume` mounts, so it gets a bind of
# $PROJECTS_BIND_DIR for .claude/projects instead.
DRIVER_MOUNTS_ARR=(
    "{\"type\":\"bind\",\"source\":\"$(pwd)\",\"target\":\"/sandbox/development/$PROJECT_NAME\",\"read_only\":false}"
    "{\"type\":\"bind\",\"source\":\"$UPLOAD_STAGING_DIR\",\"target\":\"/sandbox/.upload-staging\",\"read_only\":true}"
    "${EXTRA_MOUNTS_JSON[@]}"
)
PROJECTS_VOLUME_MOUNT="{\"type\":\"volume\",\"source\":\"$VOLUME_NAME\",\"target\":\"/sandbox/.claude/projects\",\"read_only\":false}"
PROJECTS_BIND_MOUNT="{\"type\":\"bind\",\"source\":\"$PROJECTS_BIND_DIR\",\"target\":\"/sandbox/.claude/projects\",\"read_only\":false}"
DRIVER_MOUNTS="[$(IFS=,; echo "${DRIVER_MOUNTS_ARR[*]}")"
DRIVER_CONFIG_JSON="{\"docker\":{\"mounts\":$DRIVER_MOUNTS,$PROJECTS_VOLUME_MOUNT]},\"podman\":{\"mounts\":$DRIVER_MOUNTS,$PROJECTS_VOLUME_MOUNT]},\"vm\":{\"mounts\":$DRIVER_MOUNTS,$PROJECTS_BIND_MOUNT]}}"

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
# .profile-local/ sorts right after profile-000-begin/ (its files overlay the
# base but no repo profile); the "profile-000-local" key only exists to place
# it in that order.
[ -f "$LOCAL_PROFILE_DIR/Dockerfile" ] && DOCKER_LAYERS+=("profile-000-local"$'\t'"$LOCAL_PROFILE_DIR"$'\t'"openshell-sandbox-local")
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
# applied above). `openshell sandbox create --from` (0.1.0+) takes an image
# reference and no longer builds Dockerfiles, so it gets this tag directly.
FROM_IMAGE="$CURRENT_IMAGE"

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
fi

# Create sandbox
echo "Starting sandbox '$SANDBOX_NAME'..."
echo "with policy '$TMP_POLICY'"

# --no-keep deletes the sandbox when the session ends; skipped when any port
# is forwarded so a forwarded service can keep running past the session.
NO_KEEP_ARGS=(--no-keep)
[ ${#PORT_ARGS[@]} -gt 0 ] && NO_KEEP_ARGS=()

# Extra forwards need a running sandbox, but `sandbox create` blocks in the
# foreground, so a background loop retries until each forward starts.
if [ ${#EXTRA_PORTS[@]} -gt 0 ]; then
    (
        for port in "${EXTRA_PORTS[@]}"; do
            for _ in $(seq 1 120); do
                openshell forward start "$port" "$SANDBOX_NAME" -d >/dev/null 2>&1 && break
                sleep 1
            done
        done
    ) &
    FORWARD_PID=$!
fi

# Record the workdir and the fully-resolved profile set on the sandbox so
# `claude.sh ls` can show them. PROFILES already includes every profile
# activated by CLI flags, config.yaml `profiles:` dependencies, .profile-local
# and the workdir's own .sandbox/, not just the CLI ones.
# One label per active profile (`profile.<name>=true`) so the full set fits
# ls regardless of count — a single joined value would hit the 63-char label
# cap. begin/end are omitted (always-on bookends); names cannot contain '.',
# so the computed keys are valid label names.
# workdir is sanitized to label-safe chars (basenames may contain spaces etc.).
LABEL_ARGS=()
for name in "${PROFILES[@]}"; do
    case "$name" in begin|end) continue ;; esac
    LABEL_ARGS+=(--label "profile.$name=true")
done
WORKDIR_LABEL="$(printf '%s' "$PROJECT_NAME" | tr -c 'A-Za-z0-9_.-' '-' | sed 's/^[-_.]*//; s/[-_.]*$//' | cut -c1-63)"
[ -n "$WORKDIR_LABEL" ] && LABEL_ARGS+=(--label "workdir=$WORKDIR_LABEL")

# `sandbox create` doesn't allow --upload alongside a trailing command, so
# uploads are handled entirely via the UPLOAD_STAGING_DIR bind mount (already
# folded into DRIVER_CONFIG_JSON above) instead -- entrypoint.sh copies it
# into place before anything else runs.
openshell sandbox create \
    --name "$SANDBOX_NAME" \
    --from "$FROM_IMAGE" \
    "${NO_KEEP_ARGS[@]}" \
    --tty \
    "${GPU_ARGS[@]}" \
    "${PORT_ARGS[@]}" \
    "${LABEL_ARGS[@]}" \
    --env NODE_USE_ENV_PROXY=0 \
    --env "PROJECT_NAME=$PROJECT_NAME" \
    "${ENV_ARGS[@]}" \
    --provider "$PROVIDER_NAME" \
    --policy "$TMP_POLICY" \
    --driver-config-json "$DRIVER_CONFIG_JSON" \
    --no-auto-providers \
    -- /sandbox/entrypoint.sh bash