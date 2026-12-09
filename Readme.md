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
There are batteries included, most opt-in via a [profile](#profiles) (`--<name>` / `profiles: [<name>]`). `begin` and `end` are the always-on bookend profiles described in [Profiles](#profiles) and aren't listed here, and the gitignored [`.profile-local`](#profile-local-machine-local-profile) directory is an always-on machine-local profile.

| Profile                     | Summary                                                                                                                                      |
| --------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------- |
| [Playwright](#playwright)   | Browser automation via Playwright + Chromium, exposed as the `playwright-cli` skill.                                                         |
| [Firecrawl](#firecrawl)     | Local Firecrawl instance for web search/scrape/crawl, plus the `knowledge-search-web` agent.                                                 |
| [Wiki](#wiki)               | Scrapes doc sources into markdown and indexes them with QMD, a local GPU-accelerated search engine, plus the `knowledge-search-local` agent. |
| [Ntfy](#ntfy)               | Pushes "waiting for input" / stop notifications to an ntfy topic.                                                                            |
| [Litefuse](#litefuse)       | Local Litefuse instance; traces every session for observability.                                                                             |
| [GSD](#gsd)                 | Spec-driven planning — slices epics into phases/tasks stored under `.planning/`.                                                             |
| [Superpowers](#superpowers) | Spec-driven development (TDD, brainstorming, systematic debugging, ...)                                                                      |
| [Matt](#matt)               | Matt Pocock's skills — TDD, codebase design, bug diagnosis, PR writing, and more.                                                            |
| [All](#all)                 | Meta-profile: activates every other profile at once.                                                                                         |
| [Default](#default)         | Meta-profile: activates a sane default set (firecrawl, wiki, ntfy, superpowers).                                                             |
| [Semgrep](#semgrep)         | Installs semgrep with an offline rule pack; used by `review`, `go`, `java`, and `rust`.                                                      |
| [Review](#review)           | `pr-agent` CLI + the `azdo-pr-review` skill for multi-perspective Azure DevOps PR reviews.                                                   |
| [Go](#go)                   | Golang and quality gates (crap4go, golangci-lint, gosec, gremlins, semgrep) enforced on every edit.                                          |
| [Wails](#wails)             | Installs the Wails CLI for Go+web desktop apps.                                                                                              |
| [Rust](#rust)               | Rust and quality gates (clippy, cargo audit, cargo mutants, semgrep) enforced on every edit.                                                 |
| [Javascript](#javascript)   | npm                                                                                                                                          |
| [Java](#java)               | Java and quality gates (crap4java, spotbugs+find-sec-bugs, pitest, semgrep) enforced on every edit.                                          |
| [Holmes](#holmes)           | Installs the HolmesGPT CLI for AI-driven infrastructure investigation.                                                                       |
| [Elastic](#elastic)         | Enables HolmesGPT's Elasticsearch toolsets against your cluster.                                                                             |
| [K8s](#k8s)                 | Mints a short-lived, read-only kubeconfig on the host for Holmes to query a real cluster.                                                    |
| [Docker VM](#docker-vm)     | Rootless microVM running dockerd on the host; images pulled through per-registry pull-through caches inside the sandbox.                              |

### Playwright

`profile-001-playwright`. Installs Playwright, Chromium and its runtime deps, and the `@playwright/cli`, then activates the `playwright-cli` skill so Claude can drive a real browser (navigate, click, screenshot, etc.) inside the sandbox.

### Firecrawl

`profile-002-firecrawl`. Starts [Firecrawl](https://github.com/firecrawl/firecrawl) as a docker-compose app before sandbox startup and enables the `knowledge-search-web` agent for internet search.

UI: http://localhost:3001 ([firecrawl-ui](https://github.com/obeone/firecrawl-ui))
API: http://localhost:3002

**Todo:**

- openshell middleware to prevent data leaks via firecrawl query string / tool parameter -> https://github.com/data-privacy-stack/presidio
- --build arg (rebuilds harness)
- grafana mcp (https://github.com/grafana/mcp-grafana)
- language server (e.g. https://github.com/oraios/serena)
- lsp plugin (https://code.claude.com/docs/en/plugins/code-intelligence) --> https://github.com/lsp-mux/lsp-mux
- claude mods (https://code.claude.com/docs/en/plugins/mods/overview)
- IDE integration


### Wiki

`profile-003-wiki`. Two things bundled together:

1. **Download content as markdown.** If the workdir contains a `.wiki/wiki.json` file, then before entering the sandbox it downloads the defined content via `profile-003-wiki/wiki/scrape.py`. Entries using the `firecrawl_crawl` scraper also need the `firecrawl` profile active.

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

2. **Search markdown.** An in-sandbox search engine — [QMD](https://github.com/tobi/qmd) combines BM25 full-text search, vector semantic search, and LLM re-ranking, all running locally and GPU-accelerated. Before entering the sandbox, every scraped wiki collection (and `.firecrawl/`) is indexed and embedded; later it's searchable in Claude via the `knowledge-search-local` agent/skill.

   Check via:

   ```
   nvidia-smi
   ```

   or

   ```
   qmd doctor
   ```

**Todo:**

- Try crawling this first https://llmstxt.org/ (e.g. https://www.fastht.ml/docs/llms.txt, https://docs.nvidia.com/openshell/llms.txt)
- Convert downloaded wiki into [OKF - Open Knowledge Format](https://github.com/GoogleCloudPlatform/knowledge-catalog/tree/main/okf)
- Download npm, py, go, maven packages etc. (maybe by looking at dependency tree?!) So agent can look into framework code if necessary! (maybe https://github.com/yamadashy/repomix)

### Ntfy

`profile-004-ntfy`. Starts a `notification-bridge` docker-compose app and wires up `PreToolUse:AskUserQuestion`/`Stop` hooks that curl it, so it can relay "waiting for input" events to an ntfy topic (`NTFY_URL` in `profile-004-ntfy/applications/notification-bridge/.env`).

### Litefuse

`profile-005-litefuse`. Starts [Litefuse](https://github.com/litefuse/litefuse) as a docker-compose app before sandbox startup, and wires up a Stop/SessionEnd hook that reports Claude Code traces to it.

UI: http://localhost:3000/project/1/traces

- Username: user@example.com
- Password: password

### GSD

`profile-006-gsd`, Spec-driven planning using [GSD](https://github.com/open-gsd/gsd-core) — slices epics into a plan with fine-grained tasks; specs are written to disk under `.planning/`. Might pair with [Superpowers](#superpowers), which implements the tasks GSD plans.

Create project high-level plan: architecture, requirements, roadmap, etc.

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

### Superpowers

`profile-007-superpowers`. Bundles [superpowers](https://github.com/obra/superpowers). Spec-driven development — skills for TDD, brainstorming, systematic debugging, and other development best practices.

### Matt

`profile-008-matt`. Installs [Matt Pocock's skills](https://github.com/mattpocock/skills) with `npx skills@latest add mattpocock/skills` (27 skills covering TDD, codebase design, bug diagnosis, PR writing, and more), baked into the image but deactivated until the profile is active.

### All

`profile-010-all`. Meta-profile with no files of its own beyond a `config.yaml` `profiles:` list — activates every other profile (playwright, firecrawl, wiki, ntfy, litefuse, gsd, superpowers, matt, review, go, wails, javascript, java) in one flag.

### Default

`profile-011-default`. Meta-profile activating a sane everyday set: firecrawl, wiki, ntfy, superpowers.

### Semgrep

`profile-030-semgrep`. Installs [semgrep](https://semgrep.dev/) with the public rule pack cloned at build time, so scans need zero network at runtime. Not meant to be activated directly — it's pulled in via `config.yaml`'s `profiles:` dependency key by any profile that needs it (`review`, `go`, `java`, `rust`).

### Review

`profile-040-review`. Installs [pr-agent](https://github.com/qodo-ai/pr-agent) and the `azdo-pr-review` skill, which runs 8 sequential review perspectives (functionality, standard, clean-code/complexity, performance, breaking-changes, observability, test-coverage, security) over an Azure DevOps PR and posts findings back as line comments only after explicit confirmation. Depends on `semgrep`.

```
pr-agent --pr_url <pr-url> review
```

### Go

`profile-050-go`. Wires PostToolUse/Stop hooks that run crap4go (CRAP score), golangci-lint, gosec, gremlins (mutation testing), and semgrep against every touched Go file/package, feeding results back to Claude until clean. Installs `gopls` and the official `gopls-lsp` plugin for code intelligence. Depends on `semgrep`.

### Wails

`profile-051-wails`. Installs the [Wails](https://wails.io/) CLI for building Go+web desktop apps.

### Rust

`profile-100-rust`. Rust analog of [Go](#go): installs the Rust toolchain via rustup (with clippy, rustfmt, and rust-analyzer) and wires PostToolUse/Stop hooks for cargo clippy, cargo audit (RustSec advisories), cargo mutants (mutation testing), and semgrep. The official `rust-analyzer-lsp` plugin provides code intelligence. The RustSec advisory DB is cloned at image build time, so `cargo audit` runs without network access. Depends on `semgrep`.

### Javascript

`profile-060-javascript`. Installs `typescript-language-server` and the official `typescript-lsp` plugin for code intelligence. Opens network egress to `registry.npmjs.org` / `www.npmjs.com` for `node`/`curl`, so `npm install` works inside the sandbox's default-deny network policy.

### Java

`profile-070-java`. Java analog of [Go](#go): wires PostToolUse/Stop hooks for crap4java, spotbugs + find-sec-bugs, pitest (mutation testing), and semgrep. Installs Eclipse JDT.LS and the official `jdtls-lsp` plugin for code intelligence. Depends on `semgrep`.

### Holmes

`profile-080-holmes`. Installs the [HolmesGPT](https://holmesgpt.dev/) CLI for AI-driven infrastructure investigation/root-cause analysis, with every toolset disabled by default until a companion profile (e.g. [Elastic](#elastic), [K8s](#k8s)) turns on the ones it needs.

### Elastic

`profile-081-elastic`. Flips on HolmesGPT's `elasticsearch/data` and `elasticsearch/cluster` toolsets and opens network access to your cluster. Requires `ELASTIC_HOST`/`ELASTIC_PORT`/`ELASTIC_URL` in `profile-081-elastic/.env`.

### K8s

`profile-082-k8s`. Before sandbox start, lets you interactively pick a kubectl context and mints a short-lived, read-only ServiceAccount token (via `setup-k8s-temp-user.sh`) for that cluster, then uploads the resulting kubeconfig into the sandbox — so Holmes (or other tools) can query a real cluster without your real kubeconfig/credentials ever entering it. Requires `K8S_ASSUMED_CLUSTERROLE` in `profile-082-k8s/.env`.

### Docker VM

`profile-090-docker`. Gives the agent a Docker daemon without exposing the host's Docker socket: `docker-vm.sh` starts a dedicated rootless QEMU microVM on the host — one per workdir — and the Docker CLI in the sandbox reaches it over mTLS at `host.docker.internal:<allocated port>`.

Host prerequisites: `/dev/kvm`, `qemu-system-x86_64`, `qemu-img`, `mkfs.ext4` (e2fsprogs), `cpio`, `socat`, `modprobe`, and the host Docker CLI/daemon (used to build the guest rootfs). Ubuntu may need `linux-modules-extra-$(uname -r)` for the virtio, 9p and iptables kernel modules. The microVM boots the host's own kernel (`/boot/vmlinuz-$(uname -r)`) with that kernel's module tree; if the running kernel has neither, the newest installed kernel that has both is used instead (explicit `AGENT_DOCKER_VM_KERNEL` / `AGENT_DOCKER_VM_MODDIR` win). That is the WSL2 case: Microsoft's kernel ships no modules (`linux-modules-extra` for it does not exist), so install a distro kernel (`linux-image-generic` + `linux-modules-extra-*`) and enable nested virtualization (`[wsl2] nestedVirtualization=true` plus the `/dev/kvm` chown in `.wslconfig`). WSL2 is untested with microvm; native Linux is the supported host.

The VM has **no internet egress**. Images are fetched by pull-through registries that the profile starts inside the sandbox on loopback, one per entry in `profile-090-docker/registries.yaml` (default: `docker.io`, `ghcr.io`, `quay.io`). Each entry takes `upstream` (default `https://<name>`), `aliases` (extra hostnames the VM resolves to it, e.g. `index.docker.io`) and `hosts` (extra hosts the generated network policy must allow: token servers and blob/CDN redirect targets). Each registry gets its own QEMU `guestfwd` endpoint, and all of them share one forwarded sandbox port (openshell accepts a single `--forward`); a small demultiplexer in the sandbox routes each connection to the right cache. Image traffic is governed by the sandbox network policy, which `docker-vm.sh` generates from the same list. Routing inside the VM does not rely on Docker mirror settings (Docker 27 ignores them for non-Hub registries): each registry hostname resolves to its own loopback address in the guest, where a TLS endpoint with a certificate from the VM's own CA forwards to that registry's guest port. Blob redirect hosts are not published by registries, so the generated policy only lists the `hosts` configured per registry (the shipped file covers Docker Hub's auth/Cloudflare/CloudFront/R2 hosts and ghcr.io's blob host); if a pull is denied for a missing host, add it to that registry's `hosts` in `registries.yaml`. Private images, or anything the proxy cannot handle, can be pushed in from the host with `./docker-vm.sh load-image IMAGE`.

The workdir is shared into the VM at the same absolute path the sandbox sees, so bind mounts and compose files resolve identically. Host paths listed under `mounts:` in any active profile's `config.yaml` (including the workdir's `.sandbox/config.yaml`) are shared too, at the same path the sandbox sees — so compose files binding a sibling project work unchanged. Directories are exported as-is; a file mount exports its parent directory and bind-mounts the single file at the target (only while it is a regular file, and the parent is visible to the guest). Changes to the mount set restart that workdir's VM; its disk is kept.

Ports published inside the VM (`docker run -p 8080:80`) are mirrored into the sandbox on loopback: `127.0.0.1:8080` in here reaches the container, with no per-port forward and no host port. A watcher in the sandbox follows the daemon's events, and each published TCP port becomes a local listener that talks to a SOCKS5 proxy in the VM (one `hostfwd`, one policy endpoint) which connects to the published port on the VM's own address. Containers already running when the sandbox starts are picked up too, and the listener goes away when the container does. TCP only, and the container needs no extra tooling. A publish bound to the VM's `127.0.0.1` is not reachable this way.

Each workdir gets its own VM, disk and CA under `${XDG_STATE_HOME:-$HOME/.local/state}/agent-docker-vm/workdirs/<name>-<hash>/` (a 50G sparse ext4 image), keyed like the `claude-projects-*` volume, so several workdirs can run sandboxes concurrently. Host ports are allocated dynamically (20000-29999) and injected into that run's policy and sandbox env; the API port is stable across restarts, while the single registry forward port is allocated per `claude.sh` run, and the VM always pulls through the most recently started sandbox of its workdir. Changing `registries.yaml` restarts that workdir's VM (the guest ports are baked into its initramfs); its disk is kept.

| Command | Behavior |
|---|---|
| `up [--share PATH] [--mount SRC TGT]... [--registries FILE] [--registry NAME[=UPSTREAM]]...` | Start/refresh this workdir's VM (what `profile-090-docker/pre-claude.sh` does, passing the sandbox's resolved `mounts:` and the profile's `registries.yaml`; `--registry` adds a plain entry, and with neither option the profile's file is used) |
| `status [--workdir PATH]` | List every VM (pid, API port and readiness, disk); exit 0 only when all are ready |
| `down [--workdir PATH] \| --all` | Stop one VM; bare or `--all` stops every VM (`claude.sh --down` stops this workdir's, `claude.sh --down --all` stops every VM) |
| `purge [--workdir PATH]` | Stop that VM and delete its disk and certs |
| `disk increase --size SIZE [--workdir PATH]` | Grow that VM's raw ext4 disk (50G/50GB/50GiB accepted); stops the VM, resizes the image and filesystem, leaves it stopped for the next `up`/`claude.sh` run |
| `load-image [--workdir PATH] IMAGE...` | Pull on the host, `docker load` into that VM over mTLS |
| `exec [--workdir PATH]` | Root shell inside the VM on a pty served over a host-loopback-only forwarded port, so the kernel/`dockerd` console stream (`ttyS0`, what `log` shows) never interleaves with it; **Ctrl-Q detaches** (`exit` ends that session only); for debugging the guest |
| `log [--workdir PATH] [-f]` | Show the VM console log in `less` (starts at the end; `-f` follows it instead) |

Every command above is also reachable through the launcher: `claude.sh docker-vm <command> ...` execs `docker-vm.sh` with the same arguments and cwd (e.g. `claude.sh docker-vm status`).

Activate it with `--docker` (or `profiles: [docker]` in `.sandbox/config.yaml`). This is unrelated to `--use-vm` / `--use-docker`, which select the OpenShell compute driver for the sandbox itself.

### Roadmap ideas

Not tied to a specific profile:

**Development** — using [ponytail](https://github.com/DietrichGebert/ponytail) (always baked in, not a profile) to think like the laziest senior dev.

- test [serena](https://github.com/oraios/serena) vs. [JetBrains MCP](https://www.jetbrains.com/help/idea/mcp-server.html)
- test [codegraph](https://github.com/colbymchenry/codegraph)

**Compress Context**

- https://github.com/chopratejas/headroom
- https://github.com/rtk-ai/rtk

**Agent Learning**

- https://github.com/mozilla-ai/cq
- https://github.com/zilliztech/memsearch

**Loop Engineering**

- https://github.com/snarktank/ralph

## Profiles

A profile is an optional, named bundle of sandbox customizations that lives in this repo as a `profile-<NNN>-<name>/` directory (e.g. `profile-050-go/`, `profile-060-javascript/`, `profile-040-review/`). The `<NNN>` prefix only controls the on-disk/build order (see below) and carries no meaning of its own — profiles are triggered and configured by `<name>` alone. Profiles let you extend the base sandbox with per-language or per-workflow tooling, credentials, network access, and uploads without touching the base config.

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

| File                                      | Effect                                                                                                                                                                                                                                                                |
| ----------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `.secrets.env`                            | Extra lines merged into the base `profile-000-begin/.secrets.env`, each becoming a `--credential` for `openshell provider create` (gitignored — for private credentials)                                                                                              |
| `.env`                                    | Extra lines merged into the base `profile-000-begin/.env`, each becoming a `--env` for `openshell sandbox create` (gitignored — for private paths/URLs)                                                                                                               |
| `env`                                     | Same effect as `.env`, but **not** gitignored — for general-purpose values safe to commit and share publicly                                                                                                                                                          |
| `policy.yaml`                             | Its `network_policies` key is merged into the base `profile-000-begin/policy.yaml`'s `network_policies` (profile keys win on name collision)                                                                                                                          |
| `config.yaml`                             | `upload:`, `mounts:`, and `ports:` entries (same format as the workdir's, see below), merged in, plus an optional `profiles:` list of other profiles this one depends on (activated automatically, added before this profile so its own files still win on collision) |
| `Dockerfile`                              | Layered onto the sandbox image to install profile-specific tooling                                                                                                                                                                                                    |
| `applications/<app>/docker-compose*.y*ml` | A docker-compose app bundled with the profile (e.g. `profile-002-firecrawl/applications/firecrawl/`)                                                                                                                                                                  |
| `pre-claude.sh`                           | If the profile is activated, executed on the **host** (not in the sandbox) near the start of `claude.sh`, before secrets/env/image-build/upload setup                                                                                                                 |
| `down-claude.sh`                          | On `claude.sh --down --all`, executed on the **host** before bundled compose apps are stopped — for every profile found on disk, whether or not it was active. Must be idempotent (see below)                                                                         |
| `pre-entrypoint.sh`                       | If the profile is activated, executed before the main entrypoint command                                                                                                                                                                                              |

A profile's `Dockerfile`, if present, is **always** applied when building the image — regardless of whether the profile is activated for that run — so the image stays deterministic and independent of invocation args. All `profile-*/Dockerfile`s found in the repo are applied in ascending `<NNN>` order, starting from `profile-000-begin` (built straight from its own `FROM` line, since there's no prior layer) and ending with `profile-999-end` (which disables every baked-in plugin so profiles must explicitly re-enable their own at container start); every other Dockerfile in between has its own `FROM` line ignored and rewritten to chain onto the previous layer. Each layer is tagged `openshell-sandbox-<name>`. The workdir's own `.sandbox/Dockerfile` (see below), if present, is folded into this exact same ordered chain as `profile-998-workdir` — always sorted right before `profile-999-end`, tagged with the workdir's hash instead of a plain name so concurrent runs against different workdirs never race on the same tag. The gitignored `.profile-local/Dockerfile`, if present, is folded in right after `profile-000-begin`'s (tagged `openshell-sandbox-local`), since `.profile-local` overlays the base but no repo profile.

Any `docker-compose*.y*ml` under a profile's `applications/<app>/` folder starts automatically (via `up -d`, skipped if already running) when that profile is activated — before any `pre-claude.sh` scripts run, so they can rely on it already being up — and `--down --all` stops every profile's compose app found on disk, regardless of which profiles are passed as flags to `--down`. Plain `--down` leaves compose apps running.

A profile's `pre-claude.sh` and `pre-entrypoint.sh` only run when that profile is actually activated for the run. If multiple activated profiles provide one, they run in ascending `<NNN>` order; the workdir's own `.sandbox/pre-claude.sh` / `.sandbox/pre-entrypoint.sh` (see below), if present, always runs last.

`down-claude.sh` is the teardown counterpart: on `--down --all` it runs for **every** profile found on disk — active or not, same as compose apps — before those apps are stopped. Order is the always-on [`.profile-local`](#profile-local-machine-local-profile) first, then `profile-*` ascending, then the workdir's `.sandbox/down-claude.sh` last. Because it can run for a profile that was never active this session, it must be idempotent.

## `.sandbox` folder

An optional folder inside the **workdir** you run `claude.sh` from (not this repo) that lets you customize the sandbox for that specific project, without needing a profile.

It's the exact same mechanism as a `profile-<NNN>-<name>/` directory (same files, same effects — see the table above) — `.sandbox/` is just treated as an implicit profile named `workdir`, always active and sorted right before `end`.

### Scaffolding one with `--init`

```bash
claude.sh --init
```

Creates `.sandbox/` in the current workdir (if missing) and writes one example of every file a profile can supply — `.secrets.env`, `.env`, `env`, `policy.yaml`, `config.yaml`, `claude-settings.json`, `pre-claude.sh`, `down-claude.sh`, `pre-entrypoint.sh`, `Dockerfile` — skipped for `applications/`, since a compose app needs real content to do anything. Also writes a `README.md` briefing an agent working in that workdir on what each file is for. Each example is inert (comments/no-op content showing the syntax; nothing that changes sandbox behavior) and only written if the file doesn't already exist, so re-running `--init` later (e.g. after a new file type is added) never clobbers your customizations. It also creates a starter `.gitignore` (if missing) covering the caches/artifacts these files produce (`.wiki/.cache/`, `.firecrawl`, `.sandbox/.cache`, `.pr`).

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

### forward ports from the sandbox

A `.sandbox/config.yaml` (or a profile's `config.yaml`) may also list ports to forward:

```yaml
ports:
  - 8000
  - 5432
```

Before anything is built, `claude.sh` checks each port on the host's `127.0.0.1`; if a service is already listening there it prints a warning and skips forwarding that port (the rest still launch). `openshell sandbox create` accepts `--forward` only once, so the first port is passed that way and every further port is added with `openshell forward start <port> <sandbox> -d` as soon as the sandbox is up (a few seconds after launch). You can also forward a port ad hoc with `--forward <port>` on `claude.sh` itself, e.g. `claude.sh --forward 8080` — unioned with whatever `config.yaml` already lists (duplicates collapsed).

## Prerequisite

### Install OpenShell

[OpenShell](https://docs.nvidia.com/openshell/) need to be installed

```
curl -LsSf https://raw.githubusercontent.com/NVIDIA/OpenShell/main/install.sh | sh
```

0.1.0 can't be upgraded in place from 0.0.x: run `claude.sh --down`, uninstall 0.0.x, install 0.1.0, and recreate sandboxes (https://docs.nvidia.com/openshell/latest/upgrade/0-1-0).

### Enable driver config and bind mounts

Since 0.1.0 the compute drivers ignore the caller-supplied `--driver-config-json` by default, and reject host bind mounts while resource admission is on. `claude.sh` passes the workdir bind mount, the `.claude/projects` volume and any `config.yaml` `mounts:` through it, so all three settings below are required.

Configure `~/.config/openshell/gateway.toml` (schema v2)
https://docs.nvidia.com/openshell/latest/reference/gateway-config

```
[openshell]
version = 2

[openshell.drivers.docker]
allow_driver_config = true
enable_bind_mounts = true

[openshell.drivers.docker.resource_admission]
enabled = false
```

With admission disabled the `openshell.ai/sandbox-attachable*` volume labels are not needed. There is no host-path allowlist, so this allows any bind mount a caller requests.

validate and restart openshell

```
openshell-gateway config preflight --path ~/.config/openshell/gateway.toml
systemctl --user restart openshell-gateway
```

### Use VM Driver

https://docs.nvidia.com/openshell/latest/reference/sandbox-compute-drivers#microvm-driver

Configure `~/.config/openshell/gateway.toml`
https://docs.nvidia.com/openshell/latest/reference/gateway-config

```
[openshell]
version = 2

[openshell.gateway]
compute_driver = "vm"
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

Or let `claude.sh` do all of the above: `claude.sh --use-vm` / `claude.sh --use-docker` set `compute_driver` in `gateway.toml` (adding the `[openshell.drivers.vm]` defaults above if missing), run `openshell-gateway config preflight` (restoring `gateway.toml.bak` on failure), restart the gateway and exit. Running sandboxes are not migrated.

### Create files with personal secrets and sandbox env vars

`.secrets.env` and `.env` files are gitignored — they hold real credentials/URLs and are never part of the public repo, but the sandbox won't start without them. Every directory that needs one ships a companion `.secrets.env.md` / `.env.md` (committed, not gitignored) listing the variable names to set, without values:

- `profile-000-begin/.secrets.env.md` / `.env.md` — base vars required for every run
- `profile-<NNN>-<name>/.secrets.env.md` / `.env.md` — extra vars required only when that profile is active
- `.sandbox/.secrets.env.md` / `.env.md` — optional, workdir-specific overrides

Copy each `.md`'s variable list into a same-named file without the `.md` suffix (e.g. `profile-000-begin/.secrets.env.md` → `profile-000-begin/.secrets.env`) and fill in real values. Each line becomes a `--credential` (`.secrets.env`) or `--env` (`.env`) passed to `openshell provider create` / `openshell sandbox create`.

### `.profile-local` (machine-local profile)

`.profile-local/` next to `claude.sh` is a gitignored profile directory that is **always active** — it needs no flag and isn't listed in the table above. Use it for machine-specific setup that shouldn't be shared (local secrets, bridging a local service into the sandbox's docker network, ...).

It accepts the exact same file set as any `profile-<NNN>-<name>/` directory (see [Defining a new profile](#defining-a-new-profile)): its normal hooks run through the standard pipeline, and its `down-claude.sh` runs on `--down --all`. Its files join the pipeline right after `profile-000-begin` — overriding the base but no repo profile.

## Running the sandbox

From any directory you want to use claude run:

```bash
/path/to/this/repo/claude.sh
```

You can also create a symlink and use it via `claude-sandbox` from any directory

```
ln -s /opt/claude/claude.sh /usr/bin/claude-sandbox
```

To open another interactive shell into this workdir's already-running sandbox
without starting a new one:

```bash
/path/to/this/repo/claude.sh --connect
```

With multiple instances for the same workdir, pass the sandbox name
(`claude.sh --connect sbx-...`); `--connect` lists the candidates on ambiguity.

## Update

Reference for `policy.yaml`
https://github.com/NVIDIA/OpenShell/blob/main/providers/claude-code.yaml

Reference for `Dockerfile`
https://github.com/NVIDIA/OpenShell-Community/tree/main/sandboxes/base

### Multi-Instances

You can start multiple instances.
Instances of same workdir share Claudes project memory
Profile-bundled applications (litefuse when the `litefuse` profile is active, firecrawl when the `firecrawl` profile is active, etc.) are started together with the first sandbox instance

They need to be explicitly stopped with `--down --all`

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
