"""crawl4ai.py — Deep-crawl scraper using the Crawl4AI SDK. This is the
generic fallback: it handles any http/https URL by crawling pages and
saving each one as a Markdown file in a mirrored folder structure.
"""

import json
import sys
from pathlib import Path
from urllib.parse import urlparse

from crawl4ai import AsyncWebCrawler, BrowserConfig, CrawlerRunConfig, UndetectedAdapter
from crawl4ai.async_configs import LXMLWebScrapingStrategy
from crawl4ai.async_crawler_strategy import AsyncHTTPCrawlerStrategy, AsyncPlaywrightCrawlerStrategy
from crawl4ai.deep_crawling import BFSDeepCrawlStrategy
from crawl4ai.deep_crawling.filters import (
    FilterChain,
    DomainFilter,
    ContentTypeFilter,
    URLPatternFilter,
)

from scrapers.common import rewrite_internal_links, sanitize_content, url_to_filepath, write_index


def CanHandle(url: str) -> bool:
    return urlparse(url).scheme in ("http", "https")


def save_page(result, output_dir: Path) -> Path:
    filepath = url_to_filepath(result.url, output_dir)
    filepath.parent.mkdir(parents=True, exist_ok=True)
    content = (
        result.markdown.fit_markdown
        if result.markdown and result.markdown.fit_markdown
        else (result.markdown.raw_markdown if result.markdown else "")
    )
    content = rewrite_internal_links(content or "", result.url, output_dir)
    content = sanitize_content(content)
    filepath.write_text(f"# Source: {result.url}\n\n{content}", encoding="utf-8")
    return filepath


def is_antibot_blocked(result) -> bool:
    if result.success:
        return False
    msg = (result.error_message or "").lower()
    return "anti" in msg and "bot" in msg or "blocked" in msg


def save_checkpoint(state: dict, checkpoint_file: Path):
    checkpoint_file.write_text(json.dumps(state, indent=2), encoding="utf-8")


def load_checkpoint(checkpoint_file: Path) -> dict | None:
    if checkpoint_file.exists():
        print(f"[resume] Found checkpoint at {checkpoint_file}", file=sys.stderr)
        return json.loads(checkpoint_file.read_text(encoding="utf-8"))
    return None


async def crawl_undetected(
    url: str,
    output_dir: Path,
    max_depth: int | None,
    max_pages: int | None,
    filter_chain: FilterChain,
    checkpoint_file: Path,
    verbose: bool,
) -> list[Path]:
    browser_config = BrowserConfig(headless=True, verbose=verbose)
    adapter = UndetectedAdapter()
    crawler_strategy = AsyncPlaywrightCrawlerStrategy(
        browser_config=browser_config,
        browser_adapter=adapter,
    )
    saved_state = load_checkpoint(checkpoint_file)
    if saved_state:
        print(f"[undetected] Resuming from checkpoint — {saved_state.get('pages_crawled', 0)} pages already crawled.", file=sys.stderr)

    async def on_state_change(state: dict):
        save_checkpoint(state, checkpoint_file)

    strategy_kwargs: dict = dict(
        max_depth=max_depth,
        include_external=False,
        filter_chain=filter_chain,
        resume_state=saved_state,
        on_state_change=on_state_change,
    )
    if max_pages is not None:
        strategy_kwargs["max_pages"] = max_pages
    strategy = BFSDeepCrawlStrategy(**strategy_kwargs)

    config = CrawlerRunConfig(
        deep_crawl_strategy=strategy,
        scraping_strategy=LXMLWebScrapingStrategy(),
        stream=True,
        word_count_threshold=20,
        remove_overlay_elements=True,
        preserve_https_for_internal_links=True,
        magic=True,
        simulate_user=True,
        delay_before_return_html=3.0,
        page_timeout=60000,
        verbose=verbose,
    )
    saved: list[Path] = []
    async with AsyncWebCrawler(crawler_strategy=crawler_strategy, config=browser_config) as crawler:
        async for result in await crawler.arun(url, config=config):
            depth = result.metadata.get("depth", 0)
            if result.success:
                filepath = save_page(result, output_dir)
                saved.append(filepath)
                print(f"  [undetected depth {depth}] {result.url} -> {filepath.relative_to(output_dir)}", file=sys.stderr)
            else:
                print(f"  FAILED [undetected depth {depth}] {result.url}", file=sys.stderr)
    return saved


async def Scrape(
    url: str,
    output_dir: Path,
    max_depth: int | None = None,
    max_pages: int | None = None,
    url_include_patterns: list[str] | None = None,
    url_blocked_patterns: list[str] | None = None,
    resume: bool = True,
    verbose: bool = True,
    **kwargs,
) -> bool:
    start_url = url
    base_domain = urlparse(start_url).netloc
    checkpoint_file = output_dir / ".crawl_checkpoint.json"

    if output_dir.exists() and any(output_dir.iterdir()) and not checkpoint_file.exists():
        print(f"[skip] {output_dir} already has content and no checkpoint — skipping.", file=sys.stderr)
        return True

    output_dir.mkdir(parents=True, exist_ok=True)

    filters = [
        DomainFilter(allowed_domains=[base_domain]),
        ContentTypeFilter(allowed_types=["text/html"]),
    ]
    if url_include_patterns:
        filters.append(URLPatternFilter(patterns=url_include_patterns))
    if url_blocked_patterns:
        filters.append(URLPatternFilter(patterns=url_blocked_patterns, reverse=True))

    saved_state = load_checkpoint(checkpoint_file) if resume else None
    if saved_state:
        print(f"[resume] Resuming — {saved_state.get('pages_crawled', 0)} pages already crawled.", file=sys.stderr)

    async def on_state_change(state: dict):
        save_checkpoint(state, checkpoint_file)

    filter_chain = FilterChain(filters)
    strategy_kwargs: dict = dict(
        max_depth=max_depth,
        include_external=False,
        filter_chain=filter_chain,
        resume_state=saved_state,
        on_state_change=on_state_change,
    )
    if max_pages is not None:
        strategy_kwargs["max_pages"] = max_pages
    strategy = BFSDeepCrawlStrategy(**strategy_kwargs)

    config = CrawlerRunConfig(
        deep_crawl_strategy=strategy,
        scraping_strategy=LXMLWebScrapingStrategy(),
        stream=True,
        verbose=verbose,
        word_count_threshold=20,
        preserve_https_for_internal_links=True,
    )

    saved_files: list[Path] = []
    antibot_blocked: list[str] = []
    errors: list[str] = []

    print(f"Starting deep crawl: {start_url}", file=sys.stderr)
    depth_str = f"max_depth={max_depth}" if max_depth is not None else "max_depth=unlimited"
    pages_str = f"max_pages={max_pages}" if max_pages is not None else "max_pages=unlimited"
    print(f"  {depth_str}  {pages_str}  output={output_dir.resolve()}", file=sys.stderr)

    async with AsyncWebCrawler(crawler_strategy=AsyncHTTPCrawlerStrategy()) as crawler:
        async for result in await crawler.arun(start_url, config=config):
            depth = result.metadata.get("depth", 0)
            if result.success:
                filepath = save_page(result, output_dir)
                saved_files.append(filepath)
                print(f"  [depth {depth}] {result.url} -> {filepath.relative_to(output_dir)}", file=sys.stderr)
            elif is_antibot_blocked(result):
                antibot_blocked.append(result.url)
                print(f"  ANTIBOT [depth {depth}] {result.url}", file=sys.stderr)
                print(f"  --- HTML ---\n{result.html}\n  --- END HTML ---", file=sys.stderr)
            else:
                errors.append(result.url)
                print(f"  FAILED [depth {depth}] {result.url}", file=sys.stderr)

    if antibot_blocked:
        print(f"\n[fallback] Retrying {len(antibot_blocked)} anti-bot blocked URL(s) with undetected browser (deep crawl)...", file=sys.stderr)
        for blocked_url in antibot_blocked:
            pages = await crawl_undetected(blocked_url, output_dir, max_depth, max_pages, filter_chain, checkpoint_file, verbose)
            if pages:
                saved_files.extend(pages)
            else:
                errors.append(blocked_url)
                print(f"  FAILED [undetected] {blocked_url}", file=sys.stderr)

    print(f"\nSaved: {len(saved_files)}  Errors: {len(errors)}  Output: {output_dir.resolve()}", file=sys.stderr)
    if errors:
        print("Failed URLs:", file=sys.stderr)
        for failed_url in errors:
            print(f"  {failed_url}", file=sys.stderr)

    if not strategy.cancelled and checkpoint_file.exists():
        checkpoint_file.unlink()

    write_index(saved_files, output_dir, start_url)
    return True
