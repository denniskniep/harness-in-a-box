#!/usr/bin/env bash
# Go-specific addition to quality-defer-lib.sh (source that first). Used by
# this profile's per-tool Stop hooks (crap4go/golangci-lint/gosec/gremlins/
# semgrep-go-check.sh).

# quality_go_mod_root <cwd>
# Prints the Go module root containing <cwd>, via `go env GOMOD` (the
# canonical way to ask the Go toolchain, rather than walking up for go.mod
# ourselves). Returns non-zero (prints nothing) if <cwd> isn't in a module.
quality_go_mod_root() {
    local cwd="$1" gomod
    gomod="$(cd "$cwd" && go env GOMOD 2>/dev/null || true)"
    [[ -n "$gomod" && "$gomod" != /dev/null ]] || return 1
    realpath -m "$(dirname "$gomod")"
}
