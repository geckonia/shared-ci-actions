#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$tmp/crates/api"
printf '[workspace.package]\nversion = "1.2.3"\n[package]\nname = "x"\nversion.workspace = true\n' >"$tmp/Cargo.toml"
printf '[package]\nname = "api"\nversion.workspace = true\n' >"$tmp/crates/api/Cargo.toml"
run() {
  (cd "$tmp" && VERSION_INPUT="${VERSION_INPUT-}" GITHUB_REF="${GITHUB_REF-refs/tags/v1.2.3}" \
    MANIFEST=Cargo.toml INHERIT_MEMBERS="${INHERIT_MEMBERS-Cargo.toml
crates/api/Cargo.toml}" WORKING_DIRECTORY=. GITHUB_OUTPUT="$tmp/out" \
    bash "$here/check-version.sh")
}
: >"$tmp/out"; run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "happy"; }
grep -qx 'version=1.2.3' "$tmp/out" || fail "output"
VERSION_INPUT=v1.2.4 run >"$tmp/log" 2>&1 && fail "mismatch accepted"
printf '[package]\nname = "api"\nversion = "1.2.3"\n' >"$tmp/crates/api/Cargo.toml"
run >"$tmp/log" 2>&1 && fail "literal member version accepted"
grep -q 'does not inherit' "$tmp/log" || fail "inherit message"
GITHUB_REF=refs/heads/main run >"$tmp/log" 2>&1 && fail "non-tag ref accepted"
echo "check-version tests passed"
