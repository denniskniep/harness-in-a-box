FROM openshell-sandbox-base

USER root

# Chromium runtime dependencies
RUN apt-get update && apt-get install -y --no-install-recommends \
        pkg-config \
        libgtk-3-dev \
        libwebkit2gtk-4.1-dev \
        xvfb \
        libnss3 \
        libnspr4 \
        libatk1.0-0 \
        libatk-bridge2.0-0 \
        libcups2 \
        libdrm2 \
        libxkbcommon0 \
        libxcomposite1 \
        libxdamage1 \
        libxfixes3 \
        libxrandr2 \
        libgbm1 \
        libpango-1.0-0 \
        libcairo2 \
        libatspi2.0-0 \
        libwayland-client0 \
        fonts-liberation \
    && rm -rf /var/lib/apt/lists/*

# -------------
# playwright
# -------------

RUN export PLAYWRIGHT_BROWSERS_PATH=/sandbox/browsers && \
    pip install --no-cache-dir playwright && \
    playwright install chromium && \
    playwright install-deps chromium && \
    playwright install && \
    npm install -g @playwright/cli@latest
    

RUN chown -R 1000:1000 /sandbox/.venv /sandbox/browsers

USER 1000

RUN playwright-cli install --skills
RUN /sandbox/deactivate-skills.sh "playwright-cli"