#!/usr/bin/env bash
set -euo pipefail

/sandbox/.local/bin/claude plugin enable qmd
/sandbox/activate-agents.sh "knowledge-search-local"

cd "/sandbox/development/$PROJECT_NAME"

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

# Build QMD collection index for each enabled entry in .wiki/wiki.json
WIKI_DIR="${PWD}/.wiki"
WIKI_JSON="${WIKI_DIR}/wiki.json"
if [ -d "$WIKI_DIR" ] && [ -f "$WIKI_JSON" ]; then
    python3 - "$WIKI_DIR" "$WIKI_JSON" <<'EOF'
import json, os, re, subprocess, sys

wiki_dir, wiki_json = sys.argv[1], sys.argv[2]
entries = json.load(open(wiki_json))
resolved_wiki_dir = os.path.realpath(wiki_dir)

for entry in entries:
    if not entry.get("enabled", True):
        continue
    name = entry["name"]
    if not re.fullmatch(r"[A-Za-z0-9_-]+", name):
        print(f"Skipping {name!r}: invalid characters")
        continue
    path = os.path.realpath(os.path.join(wiki_dir, name))
    if not path.startswith(resolved_wiki_dir + os.sep):
        print(f"Skipping {name!r}: path escapes wiki dir")
        continue
    if not os.path.isdir(path):
        continue
    print(f"Adding collection {name!r} from {path}")
    subprocess.run(
        ["qmd", "collection", "add", "--name", name, "--", path],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )

    description = entry.get("description")
    if description:
        print(f"Adding context to collection {name!r}")
        subprocess.run(
            ["qmd", "context", "add", "--", f"qmd://{name}", description],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )

subprocess.run(["qmd", "update"])

subprocess.run(["qmd", "embed", "--max-batch-mb", "5"])
EOF
fi
