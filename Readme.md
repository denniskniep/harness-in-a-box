## Overview

Runs batteries included ai agent inside an openshell sandbox.

A launcher (`claude.sh`) that runs Claude Code inside an [NVIDIA OpenShell](https://docs.nvidia.com/openshell/) sandbox — an isolated Docker container with a restricted filesystem and network. The host working directory is bind-mounted into the container so Claude Code can operate on it without exposing the rest of the host. It also brings up companion services (Firecrawl for web search, Litefuse for observability), scrapes reference docs into a local QMD search index, and bundles GSD/superpowers/ponytail plugins.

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

If the workdir contains a `.wiki/wiki.json` file, then before entering the sandbox it will download via `wiki/scrape.py` the defined content.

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

Starting https://github.com/firecrawl/firecrawl as docker-compose before sandbox startup

UI: "http://localhost:3001 (https://github.com/obeone/firecrawl-ui)
API: "http://localhost:3002

**Todo:**

- openshell middleware to prevent data leaks via firecrawl query string / tool parameter -> https://github.com/data-privacy-stack/presidio

### upload files into sandbox

If the workdir contains a `.sandbox/config.yaml` file, then specified files will be uploaded into sandbox

```
upload:
  - source: "https://github.com/envoyproxy/envoy/releases/download/v1.38.3/envoy-1.38.3-linux-x86_64"
    target: /sandbox/upload-test/envoy-1.38.3-linux-x86_64
  - source: /etc/hosts
    target: /sandbox/upload-test/hosts
  - source: Readme.md
    target: /sandbox/upload-test/Readme.md
```

### Spec driven development

Using [GSD](https://github.com/open-gsd/gsd-core) in combination with [superpowers](https://github.com/obra/superpowers).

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

Using Litefuse for Observability: http://localhost:3000/project/1/traces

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

### File Permissions

The current directory is bind-mounted directly into the sandbox (no user-namespace
remap), and the sandbox always runs as a fixed `sandbox` user (UID/GID 998) that
won't match your host user. That means every file/dir under the workdir needs
world-rw(x) bits for both sides to read/write it

### Create file with personal secrets

Create a `.secrets.env` file in this repository (gitignored by default). Each line becomes a `--credential` passed to `openshell provider create`:

```
ANTHROPIC_AUTH_TOKEN=<token>
```

### Create file with sandbox env vars

Create a `.env` file in this repository (gitignored by default). Each line becomes a `--env` passed to `openshell sandbox create`:

```
ANTHROPIC_BASE_URL=<url>
```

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

## Sandbox

The sandbox image is located in `sandbox/` path.
It is derived from [here](https://github.com/NVIDIA/OpenShell-Community/tree/main/sandboxes/base)

### What's Included

| Category         | Tools                                                            |
| ---------------- | ---------------------------------------------------------------- |
| OS               | Ubuntu 24.04                                                     |
| Languages        | `python3` (3.14.3), `node` (22.22.1)                             |
| Package managers | `npm` (11.11.0), `uv` (0.10.8), `pip`                            |
| Coding agents    | `claude`                                                         |
| Developer        | `git`, `vim`, `nano`                                             |
| Networking       | `ping`, `dig`, `nslookup`, `nc`, `traceroute`, `netstat`, `curl` |

### Extra Content

1. All Skills from `sandbox/skills` are copied into sandbox
2. All Agents from `sandbox/agents` are copied into sandbox
3. execute what is listed here `sandbox/install-skills.sh` as sandbox user
4. execute what is listed here `sandbox/install-tools.sh` as root user

### Multi-Instances

You can start multiple instances.
Instances of same workdir share Claudes project memory
Applications like firecrawl and litefuse are started together with the first sandbox instance

They need to be explicitly stopped with `--down`

## UI

```
openshell term
```

## Troubleshoot blockings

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
