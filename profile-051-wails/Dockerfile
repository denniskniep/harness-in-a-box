FROM openshell-sandbox-base

USER 1000

RUN go install github.com/wailsapp/wails/v2/cmd/wails@v2.13.0 && \
    ln -s /sandbox/go/bin/wails /sandbox/.local/bin/wails
