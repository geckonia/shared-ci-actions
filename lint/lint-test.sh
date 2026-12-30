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
yaml_check() { python3 "$here/../yaml-guards/check.py" "$@"; }
# No step is disabled by a false condition, named or new.
yaml_check no-false-if "$action" \
  || fail "lint action carries a false condition"
# Continue-on-error only on the named check steps: a new
# coe step masks its failure behind the result step.
yaml_check coe-allow-steps "$action" validate-typos \
  validate-dependency-review install actionlint typos \
  narration dependency-review-skip dependency-review \
  || fail "lint action continue-on-error outside check steps"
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
  # Parsed per step id: a quoted, spaced, or flow condition
  # or continue-on-error key is the same key to GitHub.
  local coe=none
  [ "$3" = yes ] && coe=true
  if [ -n "$2" ]; then
    yaml_check step "$action" "$1" "if=$2" "coe=$coe" \
      || fail "step $1 condition or error handling differs"
  else
    yaml_check step "$action" "$1" if=none "coe=$coe" \
      || fail "step $1 condition or error handling differs"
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
yaml_check step "$action" 'Lint result' \
  'if=${{ always() }}' coe=none \
  || fail "result step does not always run without continue-on-error"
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
  yaml_check step "$action" "$id" no-key=working-directory \
    || fail "$id runs in inputs.working-directory, not the checkout root"
done

# Input defaults and step wiring are asserted where they sit:
# a shrunk default or a deleted env/with line changes what a
# caller who sets nothing gets, and the CI fixture passes
# explicit values, so it does not see it.
input_default() {
  awk -v input="  $1:" '
    $0 == input { in_input = 1; next }
    in_input && /^  [a-z]/ { exit }
    in_input && /^    default:/ {
      sub(/^    default: ?/, ""); print; exit
    }
  ' "$action"
}
assert_default() {
  local got
  got=$(input_default "$1")
  test "$got" = "$2" || fail "$1 default is '$got', want '$2'"
}
assert_default checks actionlint,typos,narration,dependency-review
assert_default shellcheck-globs '"scripts/*.sh .github/workflows/*.sh"'
assert_default typos-files '""'
assert_default typos-config '""'
assert_default typos-isolated '"false"'
assert_default narration-base '""'
assert_default narration-scan both
assert_default narration-paths '""'
assert_default narration-allowlist-file '""'
assert_default dependency-review-fail-on-severity '""'
assert_default dependency-review-comment-summary-in-pr '""'
assert_default dependency-review-allow-licenses '""'
assert_default dependency-review-allow-dependencies-licenses '""'
assert_default dependency-review-config-file '""'
assert_default working-directory .

# Every step receives the inputs its script or action reads,
# on that step: a line on another step does not wire it.
assert_lines() {
  local block=$1
  shift
  local line
  for line in "$@"; do
    grep -qxF "$line" <<< "$block" \
      || fail "step does not wire: $line"
  done
}
# shellcheck disable=SC2016
assert_lines "$(step_lines '      id: validate')" \
  '        INPUT_CHECKS: ${{ inputs.checks }}' \
  '        ACTION_PATH: ${{ github.action_path }}' \
  '        bash "$action_path/validate.sh"'
# shellcheck disable=SC2016
assert_lines "$(step_lines '      id: validate-typos')" \
  '        INPUT_ISOLATED: ${{ inputs.typos-isolated }}' \
  '        INPUT_CONFIG: ${{ inputs.typos-config }}' \
  '        ACTION_PATH: ${{ github.action_path }}' \
  '        sibling="$action_path/../typos/validate.sh"' \
  '        bash "$sibling"'
# shellcheck disable=SC2016
assert_lines "$(step_lines '      id: validate-dependency-review')" \
  '        INPUT_FAIL_ON_SEVERITY: ${{ inputs.dependency-review-fail-on-severity }}' \
  '        INPUT_COMMENT_SUMMARY_IN_PR: ${{ inputs.dependency-review-comment-summary-in-pr }}' \
  '        INPUT_CONFIG_FILE: ${{ inputs.dependency-review-config-file }}' \
  '        INPUT_ALLOW_LICENSES: ${{ inputs.dependency-review-allow-licenses }}' \
  '        INPUT_ALLOW_DEPENDENCIES_LICENSES: ${{ inputs.dependency-review-allow-dependencies-licenses }}' \
  '        ACTION_PATH: ${{ github.action_path }}' \
  '        sibling="$action_path/../dependency-review/validate.sh"' \
  '        bash "$sibling"'
# The install step carries the pinned actionlint version and
# digest the pin guard holds to the actionlint action.
install_block=$(step_lines '      id: install')
grep -qE '^        ACTIONLINT_VERSION: [0-9]+\.[0-9]+\.[0-9]+$' \
  <<< "$install_block" || fail "install step has no version pin"
grep -qE '^        ACTIONLINT_SHA256: [0-9a-f]{64} # linux_amd64$' \
  <<< "$install_block" || fail "install step has no digest pin"
# shellcheck disable=SC2016
assert_lines "$(step_lines '      id: actionlint')" \
  '      working-directory: ${{ inputs.working-directory }}' \
  '        INPUT_SHELLCHECK_GLOBS: ${{ inputs.shellcheck-globs }}' \
  '        ACTION_PATH: ${{ github.action_path }}' \
  '        "${RUNNER_TEMP:-/tmp}/actionlint" -color -pyflakes= -ignore '\''unexpected key "queue" for "concurrency" section\. expected one of "cancel-in-progress", "group"'\'' -ignore '\''property "(workflow_repository|workflow_sha)" is not defined in object type \{check_run_id: number; container:'\''' \
  '          sibling="$action_path/../actionlint/shellcheck.sh"'
# The actionlint action carries the same invocation: its
# schema has no concurrency queue key and no
# job.workflow_repository or job.workflow_sha property, and
# the ignores name those exact diagnostics only.
# shellcheck disable=SC2016
grep -qxF '        "${RUNNER_TEMP:-/tmp}/actionlint" -color -pyflakes= -ignore '\''unexpected key "queue" for "concurrency" section\. expected one of "cancel-in-progress", "group"'\'' -ignore '\''property "(workflow_repository|workflow_sha)" is not defined in object type \{check_run_id: number; container:'\''' \
  "$here/../actionlint/action.yml" \
  || fail "actionlint action does not ignore the queue and workflow property diagnostics"
# The typos and dependency-review steps forward every input
# and pin a full SHA with its version comment.
typos_block=$(step_lines '      id: typos')
grep -qE '^      uses: crate-ci/typos@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+$' \
  <<< "$typos_block" || fail "typos step pin is not complete"
# shellcheck disable=SC2016
assert_lines "$typos_block" \
  '        files: ${{ inputs.typos-files }}' \
  '        config: ${{ inputs.typos-config }}' \
  '        isolated: ${{ inputs.typos-isolated }}' \
  '        write_changes: "false"'
# shellcheck disable=SC2016
assert_lines "$(step_lines '      id: narration')" \
  '      working-directory: ${{ inputs.working-directory }}' \
  '        INPUT_BASE: ${{ inputs.narration-base }}' \
  '        INPUT_SCAN: ${{ inputs.narration-scan }}' \
  '        INPUT_PATHS: ${{ inputs.narration-paths }}' \
  '        INPUT_ALLOWLIST_FILE: ${{ inputs.narration-allowlist-file }}' \
  '        EVENT_BASE_SHA: ${{ github.event.pull_request.base.sha || github.event.before }}' \
  '        ACTION_PATH: ${{ github.action_path }}' \
  '        sibling="$action_path/../narration-check/narration.sh"' \
  '        bash "$sibling"'
# The skip report names the event through the environment,
# like every other input and context value reaching shell.
# shellcheck disable=SC2016
assert_lines "$(step_lines '      id: dependency-review-skip')" \
  '        EVENT_NAME: ${{ github.event_name }}' \
  '        echo "dependency-review runs on pull request events only; skipped on $EVENT_NAME"'
dependency_review_block=$(step_lines '      id: dependency-review')
grep -qE '^      uses: actions/dependency-review-action@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+$' \
  <<< "$dependency_review_block" \
  || fail "dependency-review step pin is not complete"
# shellcheck disable=SC2016
assert_lines "$dependency_review_block" \
  '        fail-on-severity: ${{ inputs.dependency-review-fail-on-severity }}' \
  '        comment-summary-in-pr: ${{ inputs.dependency-review-comment-summary-in-pr }}' \
  '        allow-licenses: ${{ inputs.dependency-review-allow-licenses }}' \
  '        allow-dependencies-licenses: ${{ inputs.dependency-review-allow-dependencies-licenses }}' \
  '        config-file: ${{ inputs.dependency-review-config-file }}'
# The result step receives every step outcome: a deleted
# outcome line masks that step's failure behind the checks
# that ran.
# shellcheck disable=SC2016
assert_lines "$result_block" \
  '          validate=${{ steps.validate.outcome }}' \
  '          validate-typos=${{ steps.validate-typos.outcome }}' \
  '          validate-dependency-review=${{ steps.validate-dependency-review.outcome }}' \
  '          install=${{ steps.install.outcome }}' \
  '          actionlint=${{ steps.actionlint.outcome }}' \
  '          typos=${{ steps.typos.outcome }}' \
  '          narration=${{ steps.narration.outcome }}' \
  '          dependency-review=${{ steps.dependency-review.outcome }}' \
  '          dependency-review-skip=${{ steps.dependency-review-skip.outcome }}' \
  '        ACTION_PATH: ${{ github.action_path }}'

echo "lint tests passed"
