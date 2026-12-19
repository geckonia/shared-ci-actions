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
for id in validate validate-typos validate-dependency-review install \
    dependency-review-skip; do
  grep -qx "      id: $id" "$action" || fail "missing step id: $id"
done
test "$(grep -c "always() && steps.validate.outputs" "$action")" -ge 6 \
  || fail "check steps do not all gate on always() plus selection"
test "$(grep -c 'continue-on-error: true' "$action")" -ge 8 \
  || fail "installer/validators/checks are not all continue-on-error"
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
