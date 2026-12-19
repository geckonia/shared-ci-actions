#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fail() { echo "FAIL: $*" >&2; exit 1; }

INPUT_RESULTS='success,skipped' bash "$here/gate.sh" > /dev/null \
  || fail "success and skipped"
INPUT_RESULTS='skipped skipped' bash "$here/gate.sh" > /dev/null \
  || fail "all skipped"
for bad in 'failure' 'success,cancelled' '' 'bogus' 'success,bogus'; do
  if INPUT_RESULTS="$bad" bash "$here/gate.sh" > /dev/null 2>&1; then
    fail "accepted: '$bad'"
  fi
done
echo "gate tests passed"
