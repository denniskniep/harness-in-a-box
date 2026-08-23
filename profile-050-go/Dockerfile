FROM openshell-sandbox-base

USER root

# Install Go
ENV GO_VERSION=1.26.5
RUN wget https://go.dev/dl/go${GO_VERSION}.linux-amd64.tar.gz && \
    tar -C /usr/local -xzf go${GO_VERSION}.linux-amd64.tar.gz && \
    rm go${GO_VERSION}.linux-amd64.tar.gz && \
    ln -s /usr/local/go/bin/go /usr/local/bin/go

USER 1000

RUN go install github.com/wailsapp/wails/v2/cmd/wails@v2.13.0 && \
    ln -s /sandbox/go/bin/wails /sandbox/.local/bin/wails
