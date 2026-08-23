"""firecrawl_crawl.py — Deep-crawl scraper using the Firecrawl v2 HTTP API
directly (no `firecrawl` SDK dependency). Crawls an entire site starting
from a URL and saves every discovered page as a Markdown file in a
mirrored folder structure.

Opt-in only: it is not part of the default scraper chain. An entry must
name "firecrawl_crawl" in its "scraper" list to use it. Requires
FIRECRAWL_API_KEY (and, for a self-hosted instance, FIRECRAWL_API_URL) to
be set in the environment.
"""

import asyncio
import json
import os
import sys
import urllib.error
import urllib.request
from pathlib import Path
from types import SimpleNamespace
from urllib.parse import urlparse

from scrapers.common import (
    HEALTH_CHECK_RETRIES,
    rewrite_internal_links,
    sanitize_content,
    url_to_filepath,
    wait_for_firecrawl,
    write_index,
)

DEFAULT_API_URL = "https://api.firecrawl.dev"
POLL_INTERVAL_SECONDS = 1.0
DONE_STATUSES = ("completed", "failed", "cancelled")


def CanHandle(url: str) -> bool:
    if not os.environ.get("FIRECRAWL_API_KEY"):
        return False
    return urlparse(url).scheme in ("http", "https")


def _api_request(method: str, url: str, api_key: str, payload: dict | None = None) -> dict:
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {"Content-Type": "application/json", "Authorization": f"Bearer {api_key}"}
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        body = e.read().decode("utf-8", errors="replace")
        try:
            message = json.loads(body).get("error", body)
        except json.JSONDecodeError:
            message = body
        raise RuntimeError(f"HTTP {e.code} from {url}: {message}") from e


def _save_page(doc: dict, output_dir: Path, source_url: str) -> Path:
    filepath = url_to_filepath(source_url, output_dir)
    filepath.parent.mkdir(parents=True, exist_ok=True)
    content = rewrite_internal_links(doc.get("markdown") or "", source_url, output_dir)
    content = sanitize_content(content)
    filepath.write_text(f"# Source: {source_url}\n\n{content}", encoding="utf-8")
    return filepath


async def _crawl_with_progress(api_key: str, status_url: str, output_dir: Path, saved: list[Path]) -> dict:
    # v2 paginates the currently-available data instead of exposing a
    # single partial-results array like v1 did, so pages already seen
    # (and already saved) can reappear — dedupe on the resulting file
    # path before writing.
    saved_paths: set[Path] = set()
    count = 0
    poll_url = status_url
    while True:
        job = _api_request("GET", poll_url, api_key)
        total = job.get("total") or 0
        for doc in job.get("data") or []:
            metadata = doc.get("metadata") or {}
            source_url = metadata.get("sourceURL")
            if not source_url or not doc.get("markdown"):
                continue
            filepath = url_to_filepath(source_url, output_dir)
            if filepath in saved_paths:
                continue
            filepath = _save_page(doc, output_dir, source_url)
            saved_paths.add(filepath)
            saved.append(filepath)
            count += 1
            progress = f"{count}/{total}" if total else f"{count}/?"
            print(f"  [firecrawl-crawl {progress}] {source_url} -> {filepath.relative_to(output_dir)}", file=sys.stderr)
        next_url = job.get("next")
        if job.get("status") in DONE_STATUSES and not next_url:
            return job
        if next_url:
            poll_url = next_url
        else:
            await asyncio.sleep(POLL_INTERVAL_SECONDS)


async def Scrape(
    url: str,
    output_dir: Path,
    max_depth: int | None = None,
    max_pages: int | None = None,
    url_include_patterns: list[str] | None = None,
    url_blocked_patterns: list[str] | None = None,
    **kwargs,
) -> bool:
    api_key = os.environ["FIRECRAWL_API_KEY"]
    api_url = os.environ.get("FIRECRAWL_API_URL", DEFAULT_API_URL).rstrip("/")

    if not await wait_for_firecrawl(SimpleNamespace(api_url=api_url)):
        print(
            f"[firecrawl-crawl] failed: server at {api_url} not reachable after {HEALTH_CHECK_RETRIES} attempts",
            file=sys.stderr,
        )
        return False

    payload: dict = {"url": url, "scrapeOptions": {"formats": ["markdown"]}}
    if max_depth is not None:
        payload["maxDiscoveryDepth"] = max_depth
    if max_pages is not None:
        payload["limit"] = max_pages
    if url_include_patterns:
        payload["includePaths"] = url_include_patterns
    if url_blocked_patterns:
        payload["excludePaths"] = url_blocked_patterns

    output_dir.mkdir(parents=True, exist_ok=True)
    saved: list[Path] = []

    print(f"[firecrawl-crawl] Starting crawl: {url}", file=sys.stderr)
    try:
        response = _api_request("POST", f"{api_url}/v2/crawl", api_key, payload)
        if not response.get("success"):
            raise RuntimeError(response)
        print(f"[firecrawl-crawl] Crawl status: {response['url']}", file=sys.stderr)
        job = await _crawl_with_progress(api_key, response["url"], output_dir, saved)
    except Exception as e:
        # Pages already fetched before the error are on disk — write an
        # index for them instead of throwing away partial progress.
        print(f"[firecrawl-crawl] failed: {e}", file=sys.stderr)
        if saved:
            print(f"[firecrawl-crawl] Saved {len(saved)} partial page(s) to {output_dir.resolve()}", file=sys.stderr)
            write_index(saved, output_dir, url)
        return False

    if job.get("status") != "completed":
        print(f"[firecrawl-crawl] failed: crawl job ended with status={job.get('status')}", file=sys.stderr)
        if saved:
            print(f"[firecrawl-crawl] Saved {len(saved)} partial page(s) to {output_dir.resolve()}", file=sys.stderr)
            write_index(saved, output_dir, url)
        return False

    print(f"[firecrawl-crawl] Saved {len(saved)} page(s) to {output_dir.resolve()}", file=sys.stderr)
    write_index(saved, output_dir, url)
    return bool(saved)
