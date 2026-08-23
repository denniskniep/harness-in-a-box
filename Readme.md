## Overview

Runs batteries included ai agent inside an openshell sandbox.

A launcher (`claude.sh`) that runs Claude Code inside an [NVIDIA OpenShell](https://docs.nvidia.com/openshell/) sandbox — an isolated Docker container with a restricted filesystem and network. The host working directory is bind-mounted into the container so Claude Code can operate on it without exposing the rest of the host. It also brings up companion services (Litefuse for observability via the `litefuse` profile, Firecrawl for web search via the `firecrawl` profile), scrapes reference docs into a local QMD search index, and bundles GSD/ponytail/superpowers plugins

## Sandbox

Runs claudecode in an openshell sandbox!

Controls:

- run inside docker container
- isolated filesystem - share nothing except current working directory
- container has no access to real secrets - dummy secrets are passed which are later replaced by proxy
- Blocks outbound connections - only access to urls that are whitelisted; even that finegranular so that it can be defined which binary can access which url

More detailed list: https://docs.nvidia.com/openshell/latest/about/overview#protection-layers-at-a-glance

## Harness Customizations

This is not only a sandbox environment with a vanilla claude code!
There are batteries included:

### Download content as markdown

Requires the `wiki` profile (`--wiki` / `profiles: [wiki]`). If the workdir contains a `.wiki/wiki.json` file, then before entering the sandbox it will download via `profile-020-wiki/wiki/scrape.py` the defined content. Entries using the `firecrawl_crawl` scraper also need the `firecrawl` profile active.

```
[
  {
    "name": "openshell",
    "description": "openshell - safe, private runtime for autonomous AI agents. It provides sandboxed execution environments",
    "url": "https://docs.nvidia.com/openshell/latest",
    "max-depth": 999,
    "scraper": [
        "firecrawl_crawl"
    ]
  }
]
```

**Todo:**

- Try crawling this first https://llmstxt.org/ (e.g. https://www.fastht.ml/docs/llms.txt, https://docs.nvidia.com/openshell/llms.txt)
- Convert downloaded wiki into [OKF - Open Knowledge Format](https://github.com/GoogleCloudPlatform/knowledge-catalog/tree/main/okf)
- Download npm, py, go, maven packages etc. (maybe by looking at dependency tree?!) So agent can look into framework code if necessary! ()maybe https://github.com/yamadashy/repomix)

### Search Markdown

An in-sandbox search engine.
QMD combines BM25 full-text search, vector semantic search, and LLM re-ranking—all running locally

Before entering the sandbox all markdown in the workdir will be indexed and vector embedded using the tool https://github.com/tobi/qmd

Later it can be used for searching (incl. as skill into claude)

Furthermore its GPU accelerated!

Check via:

```
nvidia-smi
```

or

```
qmd doctor
```

### internet search

Requires the `firecrawl` profile (`--firecrawl` / `profiles: [firecrawl]`). Starts https://github.com/firecrawl/firecrawl as docker-compose before sandbox startup

UI: "http://localhost:3001 (https://github.com/obeone/firecrawl-ui)
API: "http://localhost:3002

**Todo:**

- openshell middleware to prevent data leaks via firecrawl query string / tool parameter -> https://github.com/data-privacy-stack/presidio

### Spec driven development

Using [GSD](https://github.com/open-gsd/gsd-core) (bundled via `profile-006-gsd`, always baked into the sandbox image) in combination with [superpowers](https://github.com/obra/superpowers) (requires the `superpowers` profile: `--superpowers` / `profiles: [superpowers]`).

1. GSD slices Epics into a plan with finegranular tasks-> Specs are written to disk
2. Superpowers implements tasks by follwing tdd and development best practices

#### GSD

Create Project high-level Plan: architecture, requirements, roadmap, etc.
Everything stored in `.planning/`

```
/gsd-new-project   # greenfield project
/gsd-onboard       # existing codebase
```

Discuss phase individually

```
/gsd-discuss-phase X # detailed planning of phase
/gsd-plan-phase X
```

Execute plan

```
/gsd-execute-phase X
```

### Development

Using ponytail - think like the laziest senior dev (https://github.com/DietrichGebert/ponytail)

**Todo:**

- test [serena](https://github.com/oraios/serena) vs. [JetBrains MCP](https://www.jetbrains.com/help/idea/mcp-server.html)
- test [codegraph](https://github.com/colbymchenry/codegraph)

### Review

```
 pr-agent --pr_url <pr-url> review
```

### Observability

Requires the `litefuse` profile (`--litefuse` / `profiles: [litefuse]`). Starts https://github.com/litefuse/litefuse as docker-compose before sandbox startup, and wires up a Stop/SessionEnd hook that reports traces to it.

UI: http://localhost:3000/project/1/traces

- Username: user@example.com
- Password: password

### Compress Context

**todo:**

- https://github.com/chopratejas/headroom
- https://github.com/rtk-ai/rtk

### Review

**todo:**

- https://github.com/cloudflare/security-audit-skill

### Agent Learning

**todo:**

- https://github.com/mozilla-ai/cq
- https://github.com/zilliztech/memsearch

### Loop Engineering

**todo:**

- https://github.com/snarktank/ralph

## Profiles

A profile is an optional, named bundle of sandbox customizations that lives in this repo as a `profile-<NNN>-<name>/` directory (e.g. `profile-010-go/`, `profile-030-javascript/`, `profile-040-review/`). The `<NNN>` prefix only controls the on-disk/build order (see below) and carries no meaning of its own — profiles are triggered and configured by `<name>` alone. Profiles let you extend the base sandbox with per-language or per-workflow tooling, credentials, network access, and uploads without touching the base config.

### Triggering a profile

A profile is activated by either:

1. Passing `--<name>` as an arg to `claude.sh`, e.g. `claude.sh --go --review`
2. Listing it under `profiles:` in the workdir's `.sandbox/config.yaml`:

   ```yaml
   profiles:
     - go
     - javascript
   ```

The final set of active profiles is the **union** of both sources — profiles don't need to be passed as CLI args if the workdir config already requests them, and vice versa.

### Defining a new profile

Create a `profile-<NNN>-<name>/` directory in this repo, where `<NNN>` is a number that orders it among other profiles (e.g. `profile-025-foo` to slot it between `profile-020-...` and `profile-030-...`) — it plays no role in triggering or configuring the profile, which is always done by `<name>` alone. Every file in it is optional; include only what the profile needs. `profile-000-begin` and `profile-999-end` are reserved, always-on bookend profiles (never gated behind a flag, and no other profile may use number 999 or higher) — `begin` supplies the base image and every base host-side file (`.secrets.env`, `.env`, `policy.yaml`, `claude-settings.json`), `end` finalizes the image after every other profile is layered on:

| File                                      | Effect                                                                                                                                                                                                                                       |
| ----------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `.secrets.env`                            | Extra lines merged into the base `profile-000-begin/.secrets.env`, each becoming a `--credential` for `openshell provider create` (gitignored — for private credentials)                                                                     |
| `.env`                                    | Extra lines merged into the base `profile-000-begin/.env`, each becoming a `--env` for `openshell sandbox create` (gitignored — for private paths/URLs)                                                                                      |
| `env`                                     | Same effect as `.env`, but **not** gitignored — for general-purpose values safe to commit and share publicly                                                                                                                                 |
| `policy.yaml`                             | Its `network_policies` key is merged into the base `profile-000-begin/policy.yaml`'s `network_policies` (profile keys win on name collision)                                                                                                 |
| `config.yaml`                             | `upload:` and `mounts:` entries (same format as the workdir's, see below), merged in, plus an optional `profiles:` list of other profiles this one depends on (activated automatically, added before this profile so its own files still win on collision) |
| `Dockerfile`                              | Layered onto the sandbox image to install profile-specific tooling                                                                                                                                                                           |
| `applications/<app>/docker-compose*.y*ml` | A docker-compose app bundled with the profile (e.g. `profile-010-firecrawl/applications/firecrawl/`)                                                                                                                                         |
| `pre-claude.sh`                           | If the profile is activated, executed on the **host** (not in the sandbox) near the start of `claude.sh`, before secrets/env/image-build/upload setup                                                                                        |
| `pre-entrypoint.sh`                       | If the profile is activated, executed before the main entrypoint command                                                                                                                                                                     |

A profile's `Dockerfile`, if present, is **always** applied when building the image — regardless of whether the profile is activated for that run — so the image stays deterministic and independent of invocation args. All `profile-*/Dockerfile`s found in the repo are applied in ascending `<NNN>` order, starting from `profile-000-begin` (built straight from its own `FROM` line, since there's no prior layer) and ending with `profile-999-end` (which disables every baked-in plugin so profiles must explicitly re-enable their own at container start); every other Dockerfile in between has its own `FROM` line ignored and rewritten to chain onto the previous layer. Each layer is tagged `openshell-sandbox-<name>`. The workdir's own `.sandbox/Dockerfile` (see below), if present, is folded into this exact same ordered chain as `profile-998-workdir` — always sorted right before `profile-999-end`, tagged with the workdir's hash instead of a plain name so concurrent runs against different workdirs never race on the same tag.

Any `docker-compose*.y*ml` under a profile's `applications/<app>/` folder starts automatically (via `up -d`, skipped if already running) when that profile is activated — before any `pre-claude.sh` scripts run, so they can rely on it already being up — and `--down` always stops every profile's compose app found on disk, regardless of which profiles are passed as flags to `--down`.

A profile's `pre-claude.sh` and `pre-entrypoint.sh` only run when that profile is actually activated for the run. If multiple activated profiles provide one, they run in ascending `<NNN>` order; the workdir's own `.sandbox/pre-claude.sh` / `.sandbox/pre-entrypoint.sh` (see below), if present, always runs last.

## `.sandbox` folder

An optional folder inside the **workdir** you run `claude.sh` from (not this repo) that lets you customize the sandbox for that specific project, without needing a profile.

It's the exact same mechanism as a `profile-<NNN>-<name>/` directory (same files, same effects — see the table above) — `.sandbox/` is just treated as an implicit profile named `workdir`, always active and sorted right before `end`.

### Scaffolding one with `--init`

```bash
claude.sh --init
```

Creates `.sandbox/` in the current workdir (if missing) and writes one example of every file a profile can supply — `.secrets.env`, `.env`, `env`, `policy.yaml`, `config.yaml`, `claude-settings.json`, `pre-claude.sh`, `pre-entrypoint.sh`, `Dockerfile` — skipped for `applications/`, since a compose app needs real content to do anything. Each example is inert (comments/no-op content showing the syntax; nothing that changes sandbox behavior) and only written if the file doesn't already exist, so re-running `--init` later (e.g. after a new file type is added) never clobbers your customizations. It also creates a starter `.gitignore` (if missing) covering the caches/artifacts these files produce (`.wiki/.cache/`, `.firecrawl`, `.sandbox/.cache`, `.pr`).

Edit whichever files you actually need and delete the rest, or leave the inert ones in place.

### upload files into sandbox

If the workdir contains a `.sandbox/config.yaml` file, then specified files will be uploaded into sandbox

```yaml
upload:
  - source: "https://github.com/envoyproxy/envoy/releases/download/v1.38.3/envoy-1.38.3-linux-x86_64"
    target: /sandbox/upload-test/envoy-1.38.3-linux-x86_64
  - source: /etc/hosts
    target: /sandbox/upload-test/hosts
  - source: Readme.md
    target: /sandbox/upload-test/Readme.md
```

`source` may be a local path (resolved relative to the workdir if not absolute) or an `https?://` URL, which is downloaded once and cached under `.sandbox/.cache`. An upload entry may also set `replaceEnvVars: true` to substitute `$VAR` placeholders in its content from the gathered `.env` files before upload.

### mount host directories into sandbox

A `.sandbox/config.yaml` (or a profile's `config.yaml`) may also list extra host bind mounts:

```yaml
mounts:
  - source: /xyz/abc
    target: /sandbox/development/abc
  - source: ../other-project
    target: other-project
  - source: ../super-project
```

`source` may be absolute, or relative to the directory containing that `config.yaml` (same convention as `upload` — for the workdir's own `config.yaml`, that's `.sandbox/`). `target` may be absolute (used as-is), relative (resolved under `/sandbox/development/`), or omitted entirely — in which case the mount lands at `/sandbox/development/<source-folder-name>`.

## Prerequisite

### Install OpenShell

[OpenShell](https://docs.nvidia.com/openshell/) need to be installed

```
curl -LsSf https://raw.githubusercontent.com/NVIDIA/OpenShell/main/install.sh | sh
```

### Allow Bindmounts

Configure `~/.config/openshell/gateway.toml`
https://docs.nvidia.com/openshell/latest/reference/gateway-config

```
[openshell.drivers.docker]
enable_bind_mounts = true
```

restart openshell

```
systemctl --user restart openshell-gateway
```

### Use VM Driver

https://docs.nvidia.com/openshell/latest/reference/sandbox-compute-drivers#microvm-driver

Configure `~/.config/openshell/gateway.toml`
https://docs.nvidia.com/openshell/latest/reference/gateway-config

```
[openshell.gateway]
compute_drivers = ["vm"]
log_level = "debug"

[openshell.drivers.vm]
mem_mib = 4096
vcpus = 2
default_image = "ghcr.io/nvidia/openshell-community/sandboxes/base:fffb6b2"
bootstrap_image = "ghcr.io/nvidia/openshell-community/sandboxes/base:fffb6b2"
```

restart openshell

```
systemctl --user restart openshell-gateway
```

### Create files with personal secrets and sandbox env vars

`.secrets.env` and `.env` files are gitignored — they hold real credentials/URLs and are never part of the public repo, but the sandbox won't start without them. Every directory that needs one ships a companion `.secrets.env.md` / `.env.md` (committed, not gitignored) listing the variable names to set, without values:

- `profile-000-begin/.secrets.env.md` / `.env.md` — base vars required for every run
- `profile-<NNN>-<name>/.secrets.env.md` / `.env.md` — extra vars required only when that profile is active
- `.sandbox/.secrets.env.md` / `.env.md` — optional, workdir-specific overrides

Copy each `.md`'s variable list into a same-named file without the `.md` suffix (e.g. `profile-000-begin/.secrets.env.md` → `profile-000-begin/.secrets.env`) and fill in real values. Each line becomes a `--credential` (`.secrets.env`) or `--env` (`.env`) passed to `openshell provider create` / `openshell sandbox create`.

## Running the sandbox

From any directory you want to use claude run:

```bash
/path/to/this/repo/claude.sh
```

You can also create a symlink and use it via `claude-sandbox` from any directory

```
ln -s /opt/claude/claude.sh /usr/bin/claude-sandbox
```

## Update

Reference for `policy.yaml`
https://github.com/NVIDIA/OpenShell/blob/main/providers/claude-code.yaml

Reference for `Dockerfile`
https://github.com/NVIDIA/OpenShell-Community/tree/main/sandboxes/base

### Multi-Instances

You can start multiple instances.
Instances of same workdir share Claudes project memory
Profile-bundled applications (litefuse when the `litefuse` profile is active, firecrawl when the `firecrawl` profile is active, etc.) are started together with the first sandbox instance

They need to be explicitly stopped with `--down`

## UI

```
openshell term
```

## Troubleshoot network blockings

You can generate policies out of blocked traffic

show sandboxes

```
openshell sandbox list
```

show pending rule proposals

```
openshell rule get <sandbox-name> --status pending
```

apply pending rule proposals

```
openshell rule approve --chunk-id <chunk-id> <sandbox-name>
```

show current policy

```
openshell policy get <sandbox-name> --output json --full
```
