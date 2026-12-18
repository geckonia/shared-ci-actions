#!/usr/bin/env bash
# Tests for validate.sh.
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
printf 'fail-on-severity: high\n' > "$tmp/config.yml"

valid() {
  INPUT_FAIL_ON_SEVERITY="$1" INPUT_COMMENT_SUMMARY_IN_PR="$2" \
    INPUT_CONFIG_FILE="$3" bash "$script_dir/validate.sh"
}
invalid() {
  if valid "$@" 2> /dev/null; then
    echo "FAIL: accepted severity=$1 comment=$2 config=$3" >&2
    exit 1
  fi
}

valid high on-failure ""
valid low always "$tmp/config.yml"
valid critical never ""
invalid "" on-failure ""
invalid severe on-failure ""
invalid high sometimes ""
invalid high on-failure "$tmp/missing.yml"

echo "dependency-review validate tests passed"
