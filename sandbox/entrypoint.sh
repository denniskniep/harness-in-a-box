#!/usr/bin/env bash
set -euo pipefail

if [ -f /sandbox/pre-entrypoint.sh ]; then
    bash /sandbox/pre-entrypoint.sh
fi

mkdir -p /sandbox/logs

unset NODE_USE_ENV_PROXY

# Change to Workingdir
cd /sandbox/development/claude

# Merge host-uploaded settings into image-baked settings.
# extra keys win (model, theme, env, etc.); image keys not in extra are preserved.
python3 - <<'EOF'
import json, os
SETTINGS = '/sandbox/.claude/settings.json'
EXTRA    = '/sandbox/claude-settings-extra.json'
if os.path.isfile(SETTINGS) and os.path.isfile(EXTRA):
    base  = json.load(open(SETTINGS))
    extra = json.load(open(EXTRA))
    base.update(extra)
    json.dump(base, open(SETTINGS, 'w'), indent=2)
EOF

# Build QMD collection index for each enabled entry in .wiki/wiki.json
export XDG_CACHE_HOME="${PWD}/.wiki/.cache"

# CMake build option in llama.cpp and ggml that disables the use of CUDA Virtual Memory Management (VMM)
# When enabled, it prevents the library from attempting to use CUDA VMM features
export GGML_CUDA_NO_VMM=1

# qmd's models were previously downloaded into the default cache location
# (~/.cache/qmd/models). Symlink them into the new project-scoped cache dir
# so they aren't re-downloaded every time XDG_CACHE_HOME changes.
OLD_QMD_MODELS_DIR="${HOME}/.cache/qmd/models"
NEW_QMD_MODELS_DIR="${XDG_CACHE_HOME}/qmd/models"
if [ -d "$OLD_QMD_MODELS_DIR" ]; then
    mkdir -p "$NEW_QMD_MODELS_DIR"
    for f in "$OLD_QMD_MODELS_DIR"/*; do
        [ -e "$f" ] || continue
        ln -sf "$f" "$NEW_QMD_MODELS_DIR/$(basename "$f")"
    done
fi

mkdir -p .firecrawl
qmd collection add .firecrawl --name firecrawl
qmd context add qmd://firecrawl "Collection of previous web scrapes and search results"

WIKI_DIR="${PWD}/.wiki"
WIKI_JSON="${WIKI_DIR}/wiki.json"
if [ -d "$WIKI_DIR" ] && [ -f "$WIKI_JSON" ]; then
    python3 - "$WIKI_DIR" "$WIKI_JSON" <<'EOF'
import json, os, subprocess, sys

wiki_dir, wiki_json = sys.argv[1], sys.argv[2]
entries = json.load(open(wiki_json))

for entry in entries:
    if not entry.get("enabled", True):
        continue
    name = entry["name"]
    path = os.path.join(wiki_dir, name)
    if not os.path.isdir(path):
        continue
    print(f"Adding collection {name!r} from {path}")
    subprocess.run(
        ["qmd", "collection", "add", path, "--name", name],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )

    description = entry.get("description")
    if description:
        print(f"Adding context to collection {name!r}")
        subprocess.run(
            ["qmd", "context", "add", f"qmd://{name}", description],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )

subprocess.run(["qmd", "update"])

subprocess.run(["qmd", "embed", "--max-batch-mb", "5"])
EOF
fi

# Virtual GTK GUI
Xvfb :99 -screen 0 1024x768x24 -ac +extension GLX +render -noreset > /sandbox/logs/xvfb.log 2>&1 &

git config --global --add safe.directory /sandbox/development/claude

exec "$@"
