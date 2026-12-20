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
# The results input is required with no default, and the step
# receives it through the environment: a default would let a
# caller who wires nothing pass the required check, and a
# deleted env line fails every gate the same way.
action="$here/action.yml"
grep -qx '    required: true' "$action" \
  || fail "results input is not required"
if grep -q '^    default:' "$action"; then
  fail "results input has a default"
fi
# shellcheck disable=SC2016
for line in \
    '      shell: bash' \
    '        INPUT_RESULTS: ${{ inputs.results }}' \
    '        ACTION_PATH: ${{ github.action_path }}' \
    '        bash "$action_path/gate.sh"'; do
  grep -qxF "$line" "$action" || fail "action does not wire: $line"
done

echo "gate tests passed"
