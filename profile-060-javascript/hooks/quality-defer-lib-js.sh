#!/usr/bin/env bash
# JavaScript/TypeScript-specific addition to quality-defer-lib.sh (source that
# first). Used by this profile's per-tool Stop hooks (eslint/tsc/npm-audit/
# semgrep-js-check.sh).

# quality_js_root <cwd>
# Prints the npm package root containing <cwd>, via `npm prefix` (the
# canonical way to ask the toolchain, rather than walking up for package.json
# ourselves). Returns non-zero (prints nothing) if <cwd> isn't in a package.
quality_js_root() {
    local cwd="$1" root
    root="$(cd "$cwd" && npm prefix 2>/dev/null)" || return 1
    [[ -n "$root" && -f "$root/package.json" ]] || return 1
    echo "$root"
}

# quality_js_bin <root> <name>
# Prints the project-local binary at <root>/node_modules/.bin/<name> when it is
# executable, so hooks prefer the project's pinned version over the image's
# global one.
quality_js_bin() {
    local bin="$1/node_modules/.bin/$2"
    [[ -x "$bin" ]] && echo "$bin"
}
