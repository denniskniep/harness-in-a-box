"""llm_txt.py — Scraper for the llms.txt convention: some sites publish a
plain-text documentation index at the domain root, which is cheaper and
cleaner to ingest than crawling the site.
"""

import sys
import urllib.request
from pathlib import Path
from urllib.parse import urlparse


def _llms_txt_url(url: str) -> str:
    parsed = urlparse(url)
    return f"{parsed.scheme}://{parsed.netloc}/llms.txt"


def _fetch(llms_url: str) -> str | None:
    try:
        with urllib.request.urlopen(llms_url, timeout=10) as resp:
            if resp.status == 200:
                return resp.read().decode("utf-8")
    except Exception:
        pass
    return None


def CanHandle(url: str) -> bool:
    return _fetch(_llms_txt_url(url)) is not None


async def Scrape(url: str, output_dir: Path, **kwargs) -> bool:
    llms_url = _llms_txt_url(url)
    content = _fetch(llms_url)
    if content is None:
        return False

    output_dir.mkdir(parents=True, exist_ok=True)
    llms_file = output_dir / "index.md"
    llms_file.write_text(f"# Source: {llms_url}\n\n{content}", encoding="utf-8")
    print(f"[llms.txt] Found {llms_url} — saved to {llms_file}", file=sys.stderr)
    return True
