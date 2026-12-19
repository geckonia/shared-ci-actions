#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

: > "$tmp/out"
GITHUB_OUTPUT="$tmp/out" INPUT_CHECKS='actionlint,typos narration' \
  bash "$here/validate.sh" > /dev/null || fail "valid checks"
grep -qx 'actionlint=true' "$tmp/out" || fail "actionlint output"
grep -qx 'dependency-review=false' "$tmp/out" || fail "dependency-review output"
for bad in '' 'bogus' 'typos,typos'; do
  if INPUT_CHECKS="$bad" bash "$here/validate.sh" > /dev/null 2>&1; then
    fail "accepted: '$bad'"
  fi
done
echo "lint tests passed"
