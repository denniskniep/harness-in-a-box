FROM unclecode/crawl4ai:0.9.1
ENV PLAYWRIGHT_BROWSERS_PATH=/ms-playwright
USER root
RUN mkdir -p /ms-playwright && \
    playwright install chromium && \
    chmod -R 755 /ms-playwright && \
    useradd -m -s /bin/bash -u 1000 scraper && \
    pip install gitingest
USER scraper
