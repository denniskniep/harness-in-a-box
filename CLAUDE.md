# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

A launcher (`claude.sh`) that runs Claude Code inside an [NVIDIA OpenShell](https://docs.nvidia.com/openshell/) sandbox — an isolated Docker container with a restricted filesystem and network. The host working directory is bind-mounted into the container so Claude Code can operate on it without exposing the rest of the host. It also brings up companion services (Firecrawl for web search, Litefuse for observability), scrapes reference docs into a local QMD search index, and bundles GSD/superpowers/ponytail plugins. See `Readme.md` for the full feature list and setup prerequisites.

## Running the sandbox

`claude.sh` (run from any workdir, e.g. via a `claude-sandbox` symlink):
1. Checks required host tools (`openshell`, `docker`, `jq`, `curl`, `yq`) and that the workdir has world-rw(x) perms + a default ACL for the sandbox user (UID/GID 998)
2. Reads `.secrets.env` → `openshell provider create --credential ...`; reads `.env` → `--env` args and `sandbox/policy.yaml` `$VAR` substitution
3. Starts the `applications/firecrawl` and `applications/litefuse` docker-compose stacks (shared across instances, skipped if already running)
4. Runs `wiki/wiki.sh` to scrape docs listed in `.wiki/wiki.json` into `.wiki/`
5. Uploads files listed in `.sandbox/config.yaml` (`upload: [{source, target}]`; URLs are cached under `.sandbox/.cache`)
6. Creates/reuses a named Docker volume (`claude-projects-<workdir>-<hash>`) to persist `.claude/projects` across runs
7. Bind-mounts the workdir into the container at `/sandbox/development/claude`, launches the sandbox from the `sandbox/` image with `sandbox/entrypoint.sh` as init, and drops into a bash shell

`claude.sh --down` tears down this launcher's providers/sandboxes plus the firecrawl/litefuse compose stacks.

## Architecture

| File/Dir | Purpose |
|---|---|
| `claude.sh` | Main launcher — see steps above |
| `.secrets.env` / `.env` | Personal credentials / sandbox env vars (gitignored) |
| `.sandbox/config.yaml` | Files/URLs to upload into the sandbox |
| `.sandbox/policy.yaml` (optional) | Workdir-supplied `network_policies` merged into `sandbox/policy.yaml`'s at startup; workdir keys win on collision |
| `.wiki/wiki.json` | Doc sources to scrape into `.wiki/` before sandbox start |
| `applications/firecrawl/`, `applications/litefuse/` | docker-compose stacks for web search and observability, started alongside the sandbox |
| `wiki/` | Scraper tool (`wiki.sh`, `scrape.py`, `scrapers/*.py`) that populates `.wiki/` from `.wiki/wiki.json` |
| `sandbox/Dockerfile` | Sandbox image (Ubuntu 24.04, Node 22, Python 3.14, Claude CLI) |
| `sandbox/entrypoint.sh` | Container init — merges uploaded settings, builds QMD collections from `.wiki/` and `.firecrawl/`, then execs the shell |
| `sandbox/policy.yaml` | OpenShell network + filesystem policy |
| `sandbox/claude-settings.json` | Claude Code settings uploaded into sandbox as `~/.claude/settings.json` |
| `sandbox/claude-config.json` | Marks onboarding complete; uploaded as `~/.claude.json` |
| `sandbox/claude-CLAUDE.md` | Global CLAUDE.md uploaded into the sandbox |
| `sandbox/claude-statusline.sh` | Statusline script uploaded into the sandbox |
| `sandbox/agents/` | Custom agents (e.g. `knowledge-search.md`) copied into the sandbox |
| `sandbox/hooks/` | Hooks (e.g. `litefuse_hook.py`) copied into the sandbox |
| `sandbox/skills/` | Skills bundled into the image at build time |
| `sandbox/install-skills.sh` | Installs Claude plugins (qmd, firecrawl, superpowers, GSD, ponytail) as sandbox user at image build time |
| `sandbox/install-tools.sh` | Installs global npm tools (qmd, firecrawl-cli) as root at image build time |

## Skills
To add a new bundled skill, create a subdirectory under `sandbox/skills/` containing a `SKILL.md` file, then rebuild the image.
