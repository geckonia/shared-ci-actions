#!/usr/bin/env bash
# Tests for validate.sh.
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
printf '[default]\n' > "$tmp/typos.toml"

valid() {
  INPUT_ISOLATED="$1" INPUT_CONFIG="$2" bash "$script_dir/validate.sh"
}
invalid() {
  if valid "$@" 2> /dev/null; then
    echo "FAIL: accepted isolated=$1 config=$2" >&2
    exit 1
  fi
}

valid false ""
valid true ""
valid false "$tmp/typos.toml"
invalid yes ""
invalid "" ""
invalid false "$tmp/missing.toml"
invalid false "$tmp"

echo "typos validate tests passed"
