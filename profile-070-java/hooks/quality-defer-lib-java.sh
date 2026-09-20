#!/usr/bin/env bash
# Java/Maven-specific addition to quality-defer-lib.sh (source that first).
# Used by this profile's per-tool Stop hooks (crap4java/semgrep-java/
# spotbugs/pitest-check.sh).

# quality_maven_root <cwd>
# Prints the nearest ancestor of <cwd> containing a pom.xml. Returns non-zero
# (prints nothing) if no ancestor has one.
quality_maven_root() {
    local dir="$1"
    while [[ "$dir" != "/" && ! -f "$dir/pom.xml" ]]; do
        dir="$(dirname "$dir")"
    done
    [[ -f "$dir/pom.xml" ]] || return 1
    realpath -m "$dir"
}
