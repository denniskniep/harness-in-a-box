#!/usr/bin/env bash
# wiki.sh — Scrape docs listed in .wiki/wiki.json into .wiki/
set -euo pipefail

WIKI_DIR="$(pwd)/.wiki"
WIKI_JSON="$(pwd)/.wiki/wiki.json"
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
WIKI_IMAGE="claude-wiki"

if [ ! -f "$WIKI_JSON" ]; then
    echo "[wiki] No .wiki/wiki.json found, skipping scrape." >&2
    exit 0
fi

mkdir -p "$WIKI_DIR"

echo "[wiki] Building $WIKI_IMAGE ..." >&2
docker build -t "$WIKI_IMAGE" "$SCRIPT_DIR" >&2

echo "[wiki] Running scrape with config $WIKI_JSON ..." >&2

docker run --rm \
    -v "$WIKI_DIR:/wiki" \
    -v "$SCRIPT_DIR/scrape.py:/app/scrape.py:ro" \
    -v "$SCRIPT_DIR/scrapers:/app/scrapers:ro" \
    -v "$WIKI_JSON:/wiki.json:ro" \
    -e "FIRECRAWL_API_URL=http://host.docker.internal:3002" \
    -e "FIRECRAWL_API_KEY=notnecessary" \
    --add-host=host.docker.internal:host-gateway \
    "$WIKI_IMAGE" \
    python /app/scrape.py --config /wiki.json --output /wiki \
    || echo "[wiki] Warning: scrape exited non-zero." >&2

echo "[wiki] Done." >&2
