#!/usr/bin/env python3
"""
scrape.py — Reads a wiki.json config and scrapes each entry into Markdown
files.

For each entry, scrapers under scrapers/ are tried in order — gitingest,
llm_txt, crawl4ai. The first whose CanHandle(url) returns True gets to
Scrape() it; if it fails, the next scraper in line is tried. This default
list is only ever narrowed, never changed automatically.

firecrawl_scrape and firecrawl_crawl are opt-in only and never run
automatically: an entry must explicitly name them in its "scraper"
property (array of scraper names) to use them. Naming any scraper in
"scraper" narrows the candidates down to just the named ones, in the same
relative order; CanHandle is still consulted for each of them.

Usage:
    python scrape.py --config wiki.json --output .wiki
"""

import argparse
import asyncio
import json
import sys
from pathlib import Path

from scrapers import crawl4ai, firecrawl_crawl, firecrawl_scrape, gitingest, llm_txt

DEFAULT_SCRAPERS = [gitingest, llm_txt, firecrawl_crawl]
OPT_IN_SCRAPERS = [crawl4ai, firecrawl_scrape]
ALL_SCRAPERS = DEFAULT_SCRAPERS + OPT_IN_SCRAPERS


def scraper_name(scraper) -> str:
    return scraper.__name__.rsplit(".", 1)[-1]


def _already_scraped(output_dir: Path) -> bool:
    return output_dir.exists() and any(not p.name.startswith(".") for p in output_dir.iterdir())


async def scrape(url: str, output_dir: Path, scrapers: list[str] | None = None, **kwargs) -> bool:
    if _already_scraped(output_dir):
        print(f"[scrape] {output_dir} already exists — skipping {url}", file=sys.stderr)
        return True
    candidates = DEFAULT_SCRAPERS if not scrapers else [s for s in ALL_SCRAPERS if scraper_name(s) in scrapers]
    for scraper in candidates:
        name = scraper_name(scraper)
        if not await asyncio.to_thread(scraper.CanHandle, url):
            continue
        print(f"[scrape] {name} handling {url}", file=sys.stderr)
        if await scraper.Scrape(url, output_dir, **kwargs):
            return True
        print(f"[scrape] {name} failed, trying next scraper.", file=sys.stderr)
    print(f"[scrape] No scraper could handle {url}", file=sys.stderr)
    return False


def entry_to_scrape_kwargs(entry: dict, output_base: Path) -> dict:
    return dict(
        url=entry["url"],
        output_dir=output_base / entry["name"],
        scrapers=entry.get("scraper"),
        max_depth=entry.get("max-depth"),
        max_pages=entry.get("max-pages"),
        url_include_patterns=entry.get("include"),
        url_blocked_patterns=entry.get("exclude"),
    )


async def run_config(config_path: Path, output_base: Path):
    entries = json.loads(config_path.read_text(encoding="utf-8"))
    for entry in entries:
        if not entry.get("enabled", True):
            continue
        await scrape(**entry_to_scrape_kwargs(entry, output_base))


def parse_args():
    parser = argparse.ArgumentParser(
        description="Scrape the websites listed in a wiki.json config into Markdown files."
    )
    parser.add_argument("--config", "-c", required=True, help="JSON config file with an array of scrape entries")
    parser.add_argument("--output", "-o", required=True, help="Base output directory for scraped entries")
    return parser.parse_args()


if __name__ == "__main__":
    args = parse_args()
    asyncio.run(run_config(Path(args.config), Path(args.output)))
