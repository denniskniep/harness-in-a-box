"""gitingest.py — Scraper for GitHub repositories, using the gitingest
library to produce a markdown-only digest instead of crawling pages.
"""

import re
import sys
from pathlib import Path
from urllib.parse import urlparse

from scrapers.common import sanitize_content

_FILE_RE = re.compile(r"={40,}\nFILE: (.+?)\n={40,}\n", re.MULTILINE)


def CanHandle(url: str) -> bool:
    return urlparse(url).netloc in ("github.com", "www.github.com")


def _save_files(content: str, output_dir: Path, base_url: str) -> list[Path]:
    parts = _FILE_RE.split(content)
    saved = []
    # parts alternates: [preamble, filepath, body, filepath, body, ...]
    for i in range(1, len(parts), 2):
        rel = parts[i].strip()
        body = parts[i + 1] if i + 1 < len(parts) else ""
        out_path = output_dir / rel
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(
            f"# Source: {base_url}/blob/HEAD/{rel}\n\n{sanitize_content(body)}",
            encoding="utf-8",
        )
        saved.append(out_path)
    return saved


async def Scrape(url: str, output_dir: Path, **kwargs) -> bool:
    try:
        from gitingest import ingest_async
    except ImportError:
        print("[gitingest] library not available.", file=sys.stderr)
        return False

    try:
        summary, tree, content = await ingest_async(url, include_patterns=["*.md"])
    except Exception as e:
        print(f"[gitingest] failed: {e}", file=sys.stderr)
        return False

    output_dir.mkdir(parents=True, exist_ok=True)
    saved = _save_files(content, output_dir, url)
    for f in saved:
        print(f"  [gitingest] {f.relative_to(output_dir)}", file=sys.stderr)

    index_path = output_dir / "_index.md"
    index_path.write_text(f"# Source: {url}\n\n{summary}\n\n{tree}", encoding="utf-8")
    print(f"[gitingest] {len(saved)} files saved to {output_dir.resolve()}", file=sys.stderr)
    return True
