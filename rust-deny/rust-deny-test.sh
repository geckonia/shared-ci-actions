#!/usr/bin/env bash
# Validation tests: invalid inputs fail before any download.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
printf '[package]\nname = "fixture"\n' > "$work/Cargo.toml"

expect_fail() {
  if (cd "$work" && env "$@" bash "$here/rust-deny.sh") 2>/dev/null; then
    echo "expected failure: $*" >&2
    exit 1
  fi
}

expect_fail INPUT_AUDIT=yes
expect_fail INPUT_MANIFEST=/etc/passwd
expect_fail INPUT_MANIFEST=../Cargo.toml
expect_fail INPUT_MANIFEST=missing.toml

echo "rust-deny tests pass"
