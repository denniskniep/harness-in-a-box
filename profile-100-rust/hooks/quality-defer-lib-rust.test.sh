#!/usr/bin/env bash
# Self-check for quality_rust_cargo_root in quality-defer-lib-rust.sh. Needs
# cargo, so run it inside the rust profile image:
#   bash quality-defer-lib-rust.test.sh
set -euo pipefail

lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$lib_dir/quality-defer-lib-rust.sh"

if ! command -v cargo >/dev/null 2>&1; then
    echo "SKIP: cargo not installed"
    exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail=0
assert_eq() {
    local desc="$1" got="$2" want="$3"
    if [[ "$got" != "$want" ]]; then
        echo "FAIL: $desc (got [$got], want [$want])"
        fail=1
    else
        echo "ok: $desc"
    fi
}

pkg="$work/pkg"
mkdir -p "$pkg/src" "$pkg/nested/deeper"
printf '[package]\nname = "pkg"\nversion = "0.1.0"\nedition = "2021"\n' >"$pkg/Cargo.toml"
echo 'fn main() {}' >"$pkg/src/main.rs"

assert_eq "resolves root from the package dir" "$(quality_rust_cargo_root "$pkg")" "$pkg"
assert_eq "resolves root from a nested dir" "$(quality_rust_cargo_root "$pkg/nested/deeper")" "$pkg"

if quality_rust_cargo_root "$work" >/dev/null 2>&1; then
    echo "FAIL: resolved a root outside any Cargo project"
    fail=1
else
    echo "ok: no root outside a Cargo project"
fi

if [[ "$fail" -eq 0 ]]; then
    echo "ALL OK"
else
    echo "FAILURES DETECTED"
    exit 1
fi
