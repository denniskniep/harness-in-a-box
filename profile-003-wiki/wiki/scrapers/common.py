"""common.py — Helpers shared by more than one scraper."""

import asyncio
import re
import urllib.error
import urllib.request
from pathlib import Path
from urllib.parse import urlparse

HEALTH_CHECK_RETRIES = 30
HEALTH_CHECK_INTERVAL_SECONDS = 1.0


def _is_reachable(base_url: str) -> bool:
    try:
        urllib.request.urlopen(base_url, timeout=5)
        return True
    except urllib.error.HTTPError:
        # Any HTTP response, even an error status, means the server is up.
        return True
    except (urllib.error.URLError, OSError):
        return False


async def wait_for_firecrawl(
    client,
    retries: int = HEALTH_CHECK_RETRIES,
    interval: float = HEALTH_CHECK_INTERVAL_SECONDS,
) -> bool:
    """Poll the Firecrawl server's base URL until it accepts connections.

    Firecrawl (self-hosted) has no dedicated health endpoint — the
    health/liveness and health/readiness routes are commented out in
    upstream v1.ts — so reachability is inferred from getting any HTTP
    response, even an error status, at the base URL.
    """
    for attempt in range(1, retries + 1):
        if await asyncio.to_thread(_is_reachable, client.api_url):
            return True
        if attempt < retries:
            await asyncio.sleep(interval)
    return False


def sanitize_content(markdown: str) -> str:
    # Remove empty links like [](url) or [   ](url)
    markdown = re.sub(r"\[\s*\]\([^)]*\)", "", markdown)
    # Collapse any run of 3 or more consecutive newlines down to exactly 2
    return re.sub(r"\n{3,}", "\n\n", markdown).strip()


def url_to_filepath(url: str, output_dir: Path) -> Path:
    parsed = urlparse(url)
    path = parsed.path.strip("/")
    if not path:
        return output_dir / "index.md"
    if re.search(r"\.[^/]+$", path):
        path = re.sub(r"\.[^.]+$", ".md", path)
        return output_dir / path
    return output_dir / path / "index.md"


def rewrite_internal_links(markdown: str, current_url: str, output_dir: Path) -> str:
    current_netloc = urlparse(current_url).netloc
    current_dir = url_to_filepath(current_url, output_dir).parent

    def replace(match):
        text, url = match.group(1), match.group(2)
        parsed = urlparse(url)
        if not parsed.netloc or parsed.netloc != current_netloc:
            return match.group(0)
        target = url_to_filepath(url.split("#")[0], output_dir)
        rel = target.relative_to(current_dir, walk_up=True)
        suffix = f"#{parsed.fragment}" if parsed.fragment else ""
        return f"[{text}]({rel}{suffix})"

    return re.sub(r"\[([^\]]*)\]\((https?://[^)\s]+)\)", replace, markdown)


def write_index(files: list[Path], output_dir: Path, start_url: str):
    index_path = output_dir / "_index.md"
    lines = [f"# Crawl Index\n\nSource: {start_url}\n\n## Pages\n"]
    for f in sorted(files):
        rel = f.relative_to(output_dir)
        lines.append(f"- [{rel}]({rel})")
    index_path.write_text("\n".join(lines), encoding="utf-8")
