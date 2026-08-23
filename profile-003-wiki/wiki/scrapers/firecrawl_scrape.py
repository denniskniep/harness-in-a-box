"""firecrawl_scrape.py — Single-page scraper using the Firecrawl v2 HTTP API
directly (no `firecrawl` SDK dependency).

Opt-in only: it is not part of the default scraper chain. An entry must
name "firecrawl_scrape" in its "scraper" list to use it. Requires
FIRECRAWL_API_KEY (and, for a self-hosted instance, FIRECRAWL_API_URL) to
be set in the environment.
"""

import json
import os
import sys
import urllib.error
import urllib.request
from pathlib import Path
from types import SimpleNamespace
from urllib.parse import urlparse

from scrapers.common import HEALTH_CHECK_RETRIES, sanitize_content, wait_for_firecrawl

DEFAULT_API_URL = "https://api.firecrawl.dev"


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


async def Scrape(url: str, output_dir: Path, **kwargs) -> bool:
    api_key = os.environ["FIRECRAWL_API_KEY"]
    api_url = os.environ.get("FIRECRAWL_API_URL", DEFAULT_API_URL).rstrip("/")

    if not await wait_for_firecrawl(SimpleNamespace(api_url=api_url)):
        print(
            f"[firecrawl-scrape] failed: server at {api_url} not reachable after {HEALTH_CHECK_RETRIES} attempts",
            file=sys.stderr,
        )
        return False

    try:
        response = _api_request("POST", f"{api_url}/v2/scrape", api_key, {"url": url, "formats": ["markdown"]})
        if not response.get("success"):
            raise RuntimeError(response)
    except Exception as e:
        print(f"[firecrawl-scrape] failed: {e}", file=sys.stderr)
        return False

    markdown = (response.get("data") or {}).get("markdown")
    if not markdown:
        print(f"[firecrawl-scrape] no markdown content for {url}", file=sys.stderr)
        return False

    output_dir.mkdir(parents=True, exist_ok=True)
    filepath = output_dir / "index.md"
    filepath.write_text(f"# Source: {url}\n\n{sanitize_content(markdown)}", encoding="utf-8")
    print(f"[firecrawl-scrape] Saved {url} -> {filepath}", file=sys.stderr)
    return True
