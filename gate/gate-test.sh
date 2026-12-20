#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fail() { echo "FAIL: $*" >&2; exit 1; }

# Separators are comma, space, tab, and newline, mixed; the
# exit code separates a failed needed job (1) from an input
# the gate cannot read (2).
assert_gate() {
  local code=0
  INPUT_RESULTS="$1" bash "$here/gate.sh" > /dev/null 2>&1 || code=$?
  test "$code" = "$2" || fail "gate '$1': exit $code, want $2"
}
assert_gate 'success,skipped' 0
assert_gate 'skipped skipped' 0
assert_gate "$(printf 'success\nskipped')" 0
assert_gate "$(printf 'success\tskipped')" 0
assert_gate "$(printf 'success, skipped\n success')" 0
assert_gate 'failure' 1
assert_gate 'cancelled' 1
assert_gate 'success,failure' 1
assert_gate 'success cancelled' 1
assert_gate '' 2
assert_gate 'bogus' 2
assert_gate 'success,bogus' 2
assert_gate 'SUCCESS' 2
assert_gate 'success;skipped' 2
echo "gate tests passed"
