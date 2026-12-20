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
# Every output is emitted for every selection, selected or
# not, whatever separator or order the caller used.
assert_outputs() {
  local checks=$1
  shift
  : > "$tmp/out"
  GITHUB_OUTPUT="$tmp/out" INPUT_CHECKS="$checks" \
    bash "$here/validate.sh" > /dev/null || fail "valid checks: $checks"
  test "$(wc -l < "$tmp/out" | tr -d ' ')" = "4" \
    || fail "output count for '$checks': $(cat "$tmp/out")"
  local pair
  for pair in "$@"; do
    grep -qx "$pair" "$tmp/out" \
      || fail "output $pair for '$checks': $(cat "$tmp/out")"
  done
}
assert_outputs 'actionlint,typos,narration,dependency-review' \
  actionlint=true typos=true narration=true dependency-review=true
assert_outputs 'typos' \
  actionlint=false typos=true narration=false dependency-review=false
assert_outputs 'dependency-review narration' \
  actionlint=false typos=false narration=true dependency-review=true
assert_outputs "$(printf 'actionlint\ndependency-review')" \
  actionlint=true typos=false narration=false dependency-review=true
for bad in '' 'bogus' 'typos,typos'; do
  if INPUT_CHECKS="$bad" bash "$here/validate.sh" > /dev/null 2>&1; then
    fail "accepted: '$bad'"
  fi
done

# Result aggregation names every failed step: an install or
# validator failure fails the result even when the checks it
# gated report skipped, and an empty or unknown outcome fails.
OUTCOMES='validate=success validate-typos=success validate-dependency-review=skipped install=success actionlint=success typos=success narration=success dependency-review=skipped dependency-review-skip=success' \
  bash "$here/result.sh" > /dev/null || fail "result all ok"
for bad in \
  'validate=failure actionlint=skipped typos=skipped' \
  'validate=success install=failure actionlint=skipped typos=success' \
  'validate=success validate-typos=failure typos=success' \
  'validate=success dependency-review-skip=failure dependency-review=skipped' \
  'validate=success actionlint=cancelled' \
  'validate=success actionlint=bogus' \
  ''; do
  if OUTCOMES="$bad" bash "$here/result.sh" > /dev/null 2>&1; then
    fail "result accepted: '$bad'"
  fi
done

# Every selected check runs after an install or validator
# failure: installer, validators, checks, and the skip report
# are continue-on-error and gate on always() plus the validated
# selection, and shellcheck presence asserts whenever the
# actionlint check is selected, globs or not.
action="$here/action.yml"
# Each step carries its own condition: a count of always()
# gates passes with one step gated on another check, so
# assert every step's exact condition and error handling.
step_lines() {
  # The block starts at the step name line: a condition or
  # continue-on-error between name and id is still the step's.
  awk -v marker="$1" '
    /^    - name:/ {
      if (found) { printf "%s", block; exit }
      block = ""; found = 0
    }
    { block = block $0 "\n"; if ($0 == marker) found = 1 }
    END { if (found) printf "%s", block }
  ' "$action"
}
assert_step() {
  local block
  block=$(step_lines "      id: $1")
  [ -n "$block" ] || fail "missing step id: $1"
  if [ -n "$2" ]; then
    grep -qxF "      if: $2" <<< "$block" \
      || fail "step $1 condition is not: $2"
  elif grep -q '^      if:' <<< "$block"; then
    fail "step $1 has a condition"
  fi
  if [ "$3" = yes ]; then
    grep -qx '      continue-on-error: true' <<< "$block" \
      || fail "step $1 is not continue-on-error"
  elif grep -q 'continue-on-error' <<< "$block"; then
    fail "step $1 is continue-on-error"
  fi
}
# shellcheck disable=SC2016
assert_step validate '' no
# shellcheck disable=SC2016
assert_step validate-typos \
  '${{ always() && steps.validate.outputs.typos == '\''true'\'' }}' yes
# shellcheck disable=SC2016
assert_step validate-dependency-review \
  '${{ always() && steps.validate.outputs.dependency-review == '\''true'\'' }}' yes
# shellcheck disable=SC2016
assert_step install \
  '${{ always() && steps.validate.outputs.actionlint == '\''true'\'' }}' yes
# shellcheck disable=SC2016
assert_step actionlint \
  '${{ always() && steps.validate.outputs.actionlint == '\''true'\'' }}' yes
# shellcheck disable=SC2016
assert_step typos \
  '${{ always() && steps.validate.outputs.typos == '\''true'\'' }}' yes
# shellcheck disable=SC2016
assert_step narration \
  '${{ always() && steps.validate.outputs.narration == '\''true'\'' }}' yes
# shellcheck disable=SC2016
assert_step dependency-review-skip \
  '${{ always() && steps.validate.outputs.dependency-review == '\''true'\'' && github.event_name != '\''pull_request'\'' }}' yes
# shellcheck disable=SC2016
assert_step dependency-review \
  '${{ always() && steps.validate.outputs.dependency-review == '\''true'\'' && github.event_name == '\''pull_request'\'' }}' yes
result_block=$(step_lines '    - name: Lint result')
[ -n "$result_block" ] || fail "missing Lint result step"
# shellcheck disable=SC2016
grep -qxF '      if: ${{ always() }}' <<< "$result_block" \
  || fail "result step does not always run"
if grep -q 'continue-on-error' <<< "$result_block"; then
  fail "result step is continue-on-error"
fi
# The narration step runs the checker self-test.
grep -qx '        INPUT_SELF_TEST: "true"' \
  <<< "$(step_lines '      id: narration')" \
  || fail "narration step does not enable the self-test"
grep -qx '        shellcheck --version' "$action" \
  || fail "shellcheck assert is not unconditional in the actionlint step"
# shellcheck disable=SC2016
grep -q 'bash "$action_path/result.sh"' "$action" \
  || fail "result step does not run result.sh"
# The typos and dependency-review validators run at the checkout
# root, where their checks run: no working-directory on those
# steps.
for id in validate-typos validate-dependency-review; do
  if awk -v id="id: $id" '
      $0 ~ id { in_step = 1; next }
      in_step && /^    - name:/ { exit }
      in_step && /working-directory:/ { found = 1 }
      END { exit(found ? 0 : 1) }' "$action"; then
    fail "$id runs in inputs.working-directory, not the checkout root"
  fi
done

echo "lint tests passed"
