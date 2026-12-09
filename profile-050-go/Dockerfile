FROM openshell-sandbox-base

USER root

# Install Go
ENV GO_VERSION=1.26.5
RUN wget https://go.dev/dl/go${GO_VERSION}.linux-amd64.tar.gz && \
    tar -C /usr/local -xzf go${GO_VERSION}.linux-amd64.tar.gz && \
    rm go${GO_VERSION}.linux-amd64.tar.gz && \
    ln -s /usr/local/go/bin/go /usr/local/bin/go
    
USER 1000

RUN go install github.com/go-gremlins/gremlins/cmd/gremlins@v0.6.0 && \
    ln -s /sandbox/go/bin/gremlins /sandbox/.local/bin/gremlins && \
     go install github.com/unclebob/crap4go/cmd/crap4go@latest && \
    ln -s /sandbox/go/bin/crap4go /sandbox/.local/bin/crap4go && \
     go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@latest && \
    ln -s /sandbox/go/bin/golangci-lint /sandbox/.local/bin/golangci-lint && \
     go install github.com/securego/gosec/v2/cmd/gosec@latest && \
    ln -s /sandbox/go/bin/gosec /sandbox/.local/bin/gosec && \
    # gopls + the official gopls-lsp plugin (enabled by pre-entrypoint.sh).
    go install golang.org/x/tools/gopls@latest && \
    ln -s /sandbox/go/bin/gopls /sandbox/.local/bin/gopls && \
    /sandbox/.local/bin/claude plugin install gopls-lsp@claude-plugins-official

COPY --chown=1000:1000 hooks/quality-defer-lib-go.sh /sandbox/.claude/hooks/quality-defer-lib-go.sh
COPY --chown=1000:1000 hooks/crap4go-check.sh /sandbox/.claude/hooks/crap4go-check.sh
COPY --chown=1000:1000 hooks/gremlins-check.sh /sandbox/.claude/hooks/gremlins-check.sh
COPY --chown=1000:1000 hooks/golangci-lint-check.sh /sandbox/.claude/hooks/golangci-lint-check.sh
COPY --chown=1000:1000 hooks/semgrep-go-check.sh /sandbox/.claude/hooks/semgrep-go-check.sh
COPY --chown=1000:1000 hooks/gosec-check.sh /sandbox/.claude/hooks/gosec-check.sh