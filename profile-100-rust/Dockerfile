FROM openshell-sandbox-base

USER root

# Native build deps for `cargo install` below (openssl-sys/libgit2-sys when the
# quality tools' dependency trees pull them in; build-essential comes from the
# base image).
RUN apt-get update && \
    apt-get install -y --no-install-recommends pkg-config libssl-dev cmake && \
    rm -rf /var/lib/apt/lists/*

USER 1000

# Rust via rustup: minimal profile (rustc + cargo + rust-std) plus clippy,
# rustfmt, and rust-analyzer. Tracks current stable so the profile doesn't rot; pin
# `--default-toolchain <version>` for a fully reproducible image.
ENV CARGO_HOME=/sandbox/.cargo \
    RUSTUP_HOME=/sandbox/.rustup \
    PATH="/sandbox/.cargo/bin:${PATH}"

RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | \
        sh -s -- -y --profile minimal --default-toolchain stable && \
    rustup component add clippy rustfmt rust-analyzer

# Quality tools, matching the Go/Java gate set: clippy ships with rustup,
# cargo-audit covers RustSec advisories, cargo-mutants is the mutation-testing
# analog of gremlins/pitest.
RUN cargo install cargo-audit cargo-mutants --locked

# Pre-seed the RustSec advisory DB so the audit hook needs no network at
# runtime (see cargo-audit-check.sh). Refresh advisories by rebuilding the
# image. Kept as a shallow git clone because cargo-audit expects a repo.
RUN git clone --depth 1 https://github.com/RustSec/advisory-db "$CARGO_HOME/advisory-db"

# Interactive shells source .bashrc, which overwrites PATH without
# $CARGO_HOME/bin -- symlink into .local/bin (already on it), same as the Go
# profile does for its installed tools.
RUN for b in "$CARGO_HOME"/bin/*; do ln -sf "$b" /sandbox/.local/bin/; done

COPY --chown=1000:1000 hooks/quality-defer-lib-rust.sh /sandbox/.claude/hooks/quality-defer-lib-rust.sh
COPY --chown=1000:1000 hooks/cargo-clippy-check.sh /sandbox/.claude/hooks/cargo-clippy-check.sh
COPY --chown=1000:1000 hooks/cargo-audit-check.sh /sandbox/.claude/hooks/cargo-audit-check.sh
COPY --chown=1000:1000 hooks/semgrep-rust-check.sh /sandbox/.claude/hooks/semgrep-rust-check.sh
COPY --chown=1000:1000 hooks/cargo-mutants-check.sh /sandbox/.claude/hooks/cargo-mutants-check.sh

RUN /sandbox/.local/bin/claude plugin install rust-analyzer-lsp@claude-plugins-official
