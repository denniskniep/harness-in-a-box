#!/usr/bin/env bash
# Rust-specific addition to quality-defer-lib.sh (source that first). Used by
# this profile's per-tool Stop hooks (cargo-clippy/cargo-audit/cargo-mutants/
# semgrep-rust-check.sh).

# quality_rust_cargo_root <cwd>
# Prints the Cargo workspace root containing <cwd>, via `cargo locate-project`
# (the canonical way to ask the toolchain, rather than walking up for
# Cargo.toml ourselves). Returns non-zero (prints nothing) if <cwd> isn't in
# a Cargo package/workspace.
quality_rust_cargo_root() {
    local cwd="$1" manifest
    manifest="$(cd "$cwd" && cargo locate-project --workspace --message-format plain 2>/dev/null)" || return 1
    [[ -n "$manifest" ]] || return 1
    dirname "$manifest"
}
