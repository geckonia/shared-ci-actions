#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# Every run below names the comment-length inputs it
# exercises; ambient INPUT_NARRATION_COMMENT_* from the
# caller must not leak into the default run.
unset INPUT_NARRATION_COMMENT_LENGTH \
  INPUT_NARRATION_COMMENT_MAX_WIDTH \
  INPUT_NARRATION_COMMENT_MAX_LINES \
  INPUT_NARRATION_COMMENT_MAX_WORDS \
  INPUT_NARRATION_COMMENT_WIDTH_EXEMPT_PATHS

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
assert_outputs "$(printf 'typos\r\nnarration')" \
  actionlint=false typos=true narration=true dependency-review=false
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
assert_default narration-comment-length '"false"'
assert_default narration-comment-max-width '"100"'
assert_default narration-comment-max-lines '"40"'
assert_default narration-comment-max-words '"300"'
assert_default narration-comment-width-exempt-paths src/cli.rs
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
    grep -qxF -e "$line" <<< "$block" \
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
  '        INPUT_COMMENT_LENGTH: ${{ inputs.narration-comment-length }}' \
  '        INPUT_COMMENT_MAX_WIDTH: ${{ inputs.narration-comment-max-width }}' \
  '        INPUT_COMMENT_MAX_LINES: ${{ inputs.narration-comment-max-lines }}' \
  '        INPUT_COMMENT_MAX_WORDS: ${{ inputs.narration-comment-max-words }}' \
  '        INPUT_COMMENT_WIDTH_EXEMPT_PATHS: ${{ inputs.narration-comment-width-exempt-paths }}' \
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

# local-lint.sh runs the selected checks against a consumer
# checkout. Stub tools log their working directory and
# arguments, so selection, wiring, aggregation, and the named
# dependency-review skip are asserted without the real tools;
# the narration leg also runs for real on a fixture checkout.
stub=$tmp/stub-bin
mkdir -p "$stub" "$tmp/fail"
for tool in actionlint shellcheck typos python3; do
  cat > "$stub/$tool" <<'STUB'
#!/usr/bin/env bash
name=$(basename "$0")
printf '%s cwd=%s args=%s\n' "$name" "$PWD" "$*" >> "$STUB_LOG"
printf 'env INPUT_FAIL_ON_SEVERITY=%s INPUT_COMMENT_SUMMARY_IN_PR=%s INPUT_CONFIG_FILE=%s INPUT_ALLOW_LICENSES=%s INPUT_ALLOW_DEPENDENCIES_LICENSES=%s INPUT_BASE=%s INPUT_SCAN=%s INPUT_ALLOWLIST_FILE=%s INPUT_SELF_TEST=%s EVENT_BASE_SHA=%s\n' \
  "${INPUT_FAIL_ON_SEVERITY-<unset>}" \
  "${INPUT_COMMENT_SUMMARY_IN_PR-<unset>}" \
  "${INPUT_CONFIG_FILE-<unset>}" \
  "${INPUT_ALLOW_LICENSES-<unset>}" \
  "${INPUT_ALLOW_DEPENDENCIES_LICENSES-<unset>}" \
  "${INPUT_BASE-<unset>}" "${INPUT_SCAN-<unset>}" \
  "${INPUT_ALLOWLIST_FILE-<unset>}" \
  "${INPUT_SELF_TEST-<unset>}" \
  "${EVENT_BASE_SHA-<unset>}" >> "$STUB_LOG"
fail_marker=$name
# shellcheck runs twice in the actionlint leg: --version asserts
# presence, then shellcheck.sh checks the matched scripts. A
# shellcheck marker fails only the script call, so that call's
# exit status cannot hide behind the version probe; a
# shellcheck-version marker fails only the probe.
if [ "$name" = shellcheck ] && [ "${1-}" = --version ]; then
  fail_marker=shellcheck-version
fi
if [ -e "$STUB_FAIL_DIR/$fail_marker" ]; then
  echo "$name stub failure" >&2
  exit 3
fi
STUB
  chmod +x "$stub/$tool"
done
# The stub directory is the whole PATH for stub runs: the
# stub tools plus symlinks to the core tools local-lint and
# its siblings invoke, bash being the interpreter running
# this suite. A runner image carrying a real shellcheck or
# typos in /usr/bin cannot satisfy a leg or silently untest
# a missing-tool case.
for tool in cat dirname mktemp rm tr basename git; do
  ln -s "$(command -v "$tool")" "$stub/$tool"
done
ln -s "$BASH" "$stub/bash"
# hermetic_bin <dir> [excluded-tool...]: a PATH directory
# like the stub directory minus the named tools, stub or
# core, so a missing-tool case is missing on every runner.
hermetic_bin() {
  local dir=$1
  shift
  mkdir -p "$dir"
  local tool
  for tool in actionlint shellcheck typos python3; do
    case " $* " in
      *" $tool "*) ;;
      *) cp "$stub/$tool" "$dir/$tool" ;;
    esac
  done
  for tool in cat dirname mktemp rm tr basename git; do
    case " $* " in
      *" $tool "*) ;;
      *) ln -s "$(command -v "$tool")" "$dir/$tool" ;;
    esac
  done
  ln -s "$BASH" "$dir/bash"
}
consumer=$tmp/consumer
mkdir -p "$consumer/.github/workflows" "$consumer/scripts" \
  "$consumer/src" "$consumer/sub/scripts"
printf 'name: ci\n' > "$consumer/.github/workflows/ci.yml"
printf '#!/bin/sh\necho ok\n' > "$consumer/scripts/a.sh"
printf '#!/bin/sh\necho ok\n' > "$consumer/sub/scripts/b.sh"
printf 'fn main() {}\n' > "$consumer/src/lib.rs"
printf '[default]\n' > "$consumer/typos.toml"
git -C "$consumer" init -q -b main
consumer_root=$(cd "$consumer" && pwd -P)
run_local() {
  (cd "$consumer" && STUB_LOG="$tmp/stub.log" \
    STUB_FAIL_DIR="$tmp/fail" PATH="$stub" \
    bash "$here/local-lint.sh" "$@")
}
reset_stubs() {
  : > "$tmp/stub.log"
  rm -f "$tmp"/fail/*
}
expect_status() {
  # expect_status <want: zero|nonzero> <label> <status>
  if [ "$1" = zero ] && [ "$3" -ne 0 ]; then
    fail "$2: status $3, output: $out"
  fi
  if [ "$1" = nonzero ] && [ "$3" -eq 0 ]; then
    fail "$2: status 0, output: $out"
  fi
}
out_contains() {
  case "$out" in
    *"$1"*) ;;
    *) fail "$2: output lacks '$1': $out" ;;
  esac
}
out_lacks() {
  case "$out" in
    *"$1"*) fail "$2: output carries '$1': $out" ;;
    *) ;;
  esac
}
log_contains() {
  grep -qF -e "$1" "$tmp/stub.log" \
    || fail "$2: stub log lacks '$1': $(cat "$tmp/stub.log")"
}
log_exact() {
  grep -qxF -e "$1" "$tmp/stub.log" \
    || fail "$2: stub log lacks exact line '$1': $(cat "$tmp/stub.log")"
}
log_lacks() {
  if grep -qF -e "$1" "$tmp/stub.log"; then
    fail "$2: stub log carries '$1': $(cat "$tmp/stub.log")"
  fi
}

# The default selection runs every local leg in the consumer
# checkout and reports the dependency-review skip by name.
reset_stubs
status=0; out=$(run_local 2>&1) || status=$?
expect_status zero "local-lint default" "$status"
log_contains "actionlint cwd=$consumer_root args=-pyflakes=" \
  "local-lint default"
log_contains 'unexpected key "queue" for "concurrency" section' \
  "local-lint default"
log_contains "shellcheck cwd=$consumer_root args=-- scripts/a.sh" \
  "local-lint default"
log_exact "typos cwd=$consumer_root args=" "local-lint default"
log_contains "check-narration-comments.py --self-test" \
  "local-lint default"
log_contains "check-narration-comments.py --all" \
  "local-lint default"
log_lacks "check-comment-length.py" "local-lint default"
log_contains "check-licenses.py" "local-lint default"
out_contains "dependency-review: not run locally" \
  "local-lint default"
out_contains "ok: dependency-review=skipped" "local-lint default"

# Enabling comment length forwards distinct caps and a
# non-default exempt path to the length checker in the
# narration scan mode, with the exact checker arguments: a
# cap or exemption dropped or defaulted in the local layer
# changes this line.
reset_stubs
status=0; out=$(run_local --checks narration \
  --narration-comment-length true --narration-scan all \
  --narration-comment-max-width 90 \
  --narration-comment-max-lines 12 \
  --narration-comment-max-words 34 \
  --narration-comment-width-exempt-paths src/help.rs 2>&1) \
  || status=$?
expect_status zero "local-lint comment length" "$status"
log_contains "check-comment-length.py --self-test" \
  "local-lint comment length"
grep -qE 'check-comment-length\.py --all --max-width=90 --max-lines=12 --max-words=34 --width-exempt-path=src/help\.rs$' \
  "$tmp/stub.log" \
  || fail "local-lint comment length: exact checker arguments: $(cat "$tmp/stub.log")"
# An explicitly empty exempt-paths environment value names
# no exempt path through local-lint: restoring the src/cli.rs
# default in the local layer would add the argument back.
reset_stubs
export INPUT_NARRATION_COMMENT_WIDTH_EXEMPT_PATHS=''
status=0; out=$(run_local --checks narration \
  --narration-comment-length true --narration-scan all \
  --narration-comment-max-width 90 \
  --narration-comment-max-lines 12 \
  --narration-comment-max-words 34 2>&1) || status=$?
unset INPUT_NARRATION_COMMENT_WIDTH_EXEMPT_PATHS
expect_status zero "local-lint empty exemptions" "$status"
grep -qE 'check-comment-length\.py --all --max-width=90 --max-lines=12 --max-words=34$' \
  "$tmp/stub.log" \
  || fail "local-lint empty exemptions: exact checker arguments: $(cat "$tmp/stub.log")"
log_lacks "--width-exempt-path" "local-lint empty exemptions"

# An invalid cap through local-lint is the same setup
# error: narration.sh validates enabled caps before either
# scan, so no checker runs and the leg fails by name.
reset_stubs
status=0; out=$(run_local --checks narration \
  --narration-comment-length true --narration-scan all \
  --narration-comment-max-width= 2>&1) || status=$?
expect_status nonzero "local-lint invalid cap" "$status"
out_contains "invalid comment-max-width input:" \
  "local-lint invalid cap"
log_lacks "check-narration-comments.py" "local-lint invalid cap"
log_lacks "check-comment-length.py" "local-lint invalid cap"

# A narrowed selection runs only the named check.
reset_stubs
status=0; out=$(run_local --checks typos 2>&1) || status=$?
expect_status zero "local-lint typos only" "$status"
log_exact "typos cwd=$consumer_root args=" "local-lint typos only"
log_lacks "actionlint cwd=" "local-lint typos only"
log_lacks "check-narration-comments.py" "local-lint typos only"
# The dependency-review validator stays skipped: its license
# helper never runs, and an invalid dependency-review input
# cannot fail a typos-only run.
log_lacks "check-licenses.py" "local-lint typos only"
reset_stubs
status=0
out=$(run_local --checks typos \
  --dependency-review-fail-on-severity bogus 2>&1) || status=$?
expect_status zero "local-lint typos only invalid dependency-review" \
  "$status"
log_lacks "check-licenses.py" \
  "local-lint typos only invalid dependency-review"

# The --flag=value parser form selects and forwards the same
# as the space-separated form.
reset_stubs
status=0
out=$(run_local --checks=typos --typos-files=src/lib.rs 2>&1) \
  || status=$?
expect_status zero "local-lint equals form" "$status"
log_contains "typos cwd=$consumer_root args=-- src/lib.rs" \
  "local-lint equals form"
log_lacks "actionlint cwd=" "local-lint equals form"

# Failing legs do not stop the rest, and the result names each
# failed leg.
reset_stubs
touch "$tmp/fail/actionlint" "$tmp/fail/typos"
status=0
out=$(run_local --checks actionlint,typos,narration 2>&1) \
  || status=$?
expect_status nonzero "local-lint aggregate" "$status"
out_contains "lint step failed: actionlint=failure" \
  "local-lint aggregate"
out_contains "lint step failed: typos=failure" \
  "local-lint aggregate"
out_contains "ok: narration=success" "local-lint aggregate"
log_contains "check-narration-comments.py --all" \
  "local-lint aggregate"
log_contains "shellcheck cwd=$consumer_root args=-- scripts/a.sh" \
  "local-lint aggregate"

# A shellcheck script failure alone fails the actionlint leg:
# actionlint itself succeeds and the shellcheck --version probe
# succeeds, so only shellcheck.sh losing its exit status could
# pass here. Later selected legs still run.
reset_stubs
touch "$tmp/fail/shellcheck"
status=0
out=$(run_local --checks actionlint,typos,narration 2>&1) \
  || status=$?
expect_status nonzero "local-lint shellcheck only failure" "$status"
out_contains "lint step failed: actionlint=failure" \
  "local-lint shellcheck only failure"
out_contains "ok: typos=success" \
  "local-lint shellcheck only failure"
out_contains "ok: narration=success" \
  "local-lint shellcheck only failure"
log_contains "shellcheck cwd=$consumer_root args=-- scripts/a.sh" \
  "local-lint shellcheck only failure"
log_exact "typos cwd=$consumer_root args=" \
  "local-lint shellcheck only failure"
log_contains "check-narration-comments.py --all" \
  "local-lint shellcheck only failure"
# The converse probe failure also fails the leg even when the
# matched scripts check clean.
reset_stubs
touch "$tmp/fail/shellcheck-version"
status=0
out=$(run_local --checks actionlint,typos 2>&1) || status=$?
expect_status nonzero "local-lint shellcheck version failure" \
  "$status"
out_contains "lint step failed: actionlint=failure" \
  "local-lint shellcheck version failure"
out_contains "ok: typos=success" \
  "local-lint shellcheck version failure"
log_contains "shellcheck cwd=$consumer_root args=-- scripts/a.sh" \
  "local-lint shellcheck version failure"

# A missing tool fails its leg naming the tool and the remedy,
# never a silent pass; shellcheck presence is asserted for the
# actionlint check even with the shellcheck step unselected.
# Each PATH is hermetic: the named tool is absent even on a
# runner image that installs it in /usr/bin.
stub_no_typos=$tmp/stub-no-typos
hermetic_bin "$stub_no_typos" typos
reset_stubs
status=0
out=$(cd "$consumer" && STUB_LOG="$tmp/stub.log" \
  STUB_FAIL_DIR="$tmp/fail" PATH="$stub_no_typos" \
  bash "$here/local-lint.sh" --checks typos 2>&1) || status=$?
expect_status nonzero "local-lint missing typos" "$status"
out_contains "typos is not installed" "local-lint missing typos"
out_contains "cargo install typos-cli" "local-lint missing typos"
out_contains "lint step failed: typos=failure" \
  "local-lint missing typos"
stub_no_shellcheck=$tmp/stub-no-shellcheck
hermetic_bin "$stub_no_shellcheck" shellcheck
reset_stubs
status=0
out=$(cd "$consumer" && STUB_LOG="$tmp/stub.log" \
  STUB_FAIL_DIR="$tmp/fail" PATH="$stub_no_shellcheck" \
  bash "$here/local-lint.sh" --checks actionlint \
    --shellcheck-globs '' 2>&1) || status=$?
expect_status nonzero "local-lint missing shellcheck" "$status"
out_contains "shellcheck is not installed" \
  "local-lint missing shellcheck"
out_contains "brew install shellcheck" \
  "local-lint missing shellcheck"
log_contains "actionlint cwd=$consumer_root" \
  "local-lint missing shellcheck"
stub_no_actionlint=$tmp/stub-no-actionlint
hermetic_bin "$stub_no_actionlint" actionlint
reset_stubs
status=0
out=$(cd "$consumer" && STUB_LOG="$tmp/stub.log" \
  STUB_FAIL_DIR="$tmp/fail" PATH="$stub_no_actionlint" \
  bash "$here/local-lint.sh" --checks actionlint 2>&1) \
  || status=$?
expect_status nonzero "local-lint missing actionlint" "$status"
out_contains "actionlint is not installed" \
  "local-lint missing actionlint"
out_contains "brew install actionlint" \
  "local-lint missing actionlint"
out_contains "lint step failed: actionlint=failure" \
  "local-lint missing actionlint"
log_contains "shellcheck cwd=$consumer_root args=-- scripts/a.sh" \
  "local-lint missing actionlint"
# python3 runs the dependency-review license validator and
# the narration checker: missing, each leg fails naming the
# remedy, and the dependency-review skip is still reported.
stub_no_python3=$tmp/stub-no-python3
hermetic_bin "$stub_no_python3" python3
reset_stubs
status=0
out=$(cd "$consumer" && STUB_LOG="$tmp/stub.log" \
  STUB_FAIL_DIR="$tmp/fail" PATH="$stub_no_python3" \
  bash "$here/local-lint.sh" --checks dependency-review \
    2>&1) || status=$?
expect_status nonzero "local-lint missing python3 validator" \
  "$status"
out_contains "python3 is not installed" \
  "local-lint missing python3 validator"
out_contains "brew install python" \
  "local-lint missing python3 validator"
out_contains "lint step failed: validate-dependency-review=failure" \
  "local-lint missing python3 validator"
out_contains "dependency-review: not run locally" \
  "local-lint missing python3 validator"
log_lacks "check-licenses.py" \
  "local-lint missing python3 validator"
reset_stubs
status=0
out=$(cd "$consumer" && STUB_LOG="$tmp/stub.log" \
  STUB_FAIL_DIR="$tmp/fail" PATH="$stub_no_python3" \
  bash "$here/local-lint.sh" --checks narration \
    --narration-scan all 2>&1) || status=$?
expect_status nonzero "local-lint missing python3 narration" \
  "$status"
out_contains "python3 is not installed" \
  "local-lint missing python3 narration"
out_contains "lint step failed: narration=failure" \
  "local-lint missing python3 narration"
log_lacks "check-narration-comments.py" \
  "local-lint missing python3 narration"
# git derives the checkout root and runs the narration diff:
# missing, the narration leg fails naming the remedy, and a
# root-resolving leg names it and treats the working
# directory as the root instead of silently resolving there.
stub_no_git=$tmp/stub-no-git
hermetic_bin "$stub_no_git" git
reset_stubs
status=0
out=$(cd "$consumer" && STUB_LOG="$tmp/stub.log" \
  STUB_FAIL_DIR="$tmp/fail" PATH="$stub_no_git" \
  bash "$here/local-lint.sh" --checks narration \
    --narration-scan all 2>&1) || status=$?
expect_status nonzero "local-lint missing git narration" \
  "$status"
out_contains "git is not installed" \
  "local-lint missing git narration"
out_contains "brew install git" \
  "local-lint missing git narration"
out_contains "lint step failed: narration=failure" \
  "local-lint missing git narration"
log_lacks "check-narration-comments.py" \
  "local-lint missing git narration"
reset_stubs
status=0
out=$(cd "$consumer" && STUB_LOG="$tmp/stub.log" \
  STUB_FAIL_DIR="$tmp/fail" PATH="$stub_no_git" \
  bash "$here/local-lint.sh" --checks typos \
    --working-directory sub 2>&1) || status=$?
expect_status zero "local-lint missing git typos" "$status"
out_contains "git is not installed" "local-lint missing git typos"
out_contains "treating the working directory as the checkout root" \
  "local-lint missing git typos"
log_exact "typos cwd=$consumer_root/sub args=" \
  "local-lint missing git typos"
# A git lookup that fails (git refusing the repository, not
# merely a missing git) preserves the diagnostic and reports
# the working-directory fallback instead of silently
# resolving typos config in the subdirectory.
stub_bad_git=$tmp/stub-bad-git
hermetic_bin "$stub_bad_git"
rm "$stub_bad_git/git"
cat > "$stub_bad_git/git" <<'STUB'
#!/usr/bin/env bash
echo "fatal: detected dubious ownership in repository" >&2
exit 128
STUB
chmod +x "$stub_bad_git/git"
reset_stubs
status=0
out=$(cd "$consumer" && STUB_LOG="$tmp/stub.log" \
  STUB_FAIL_DIR="$tmp/fail" PATH="$stub_bad_git" \
  bash "$here/local-lint.sh" --checks typos \
    --working-directory sub 2>&1) || status=$?
expect_status zero "local-lint git lookup failure" "$status"
out_contains "detected dubious ownership" \
  "local-lint git lookup failure"
out_contains "treating the working directory as the checkout root" \
  "local-lint git lookup failure"
log_exact "typos cwd=$consumer_root/sub args=" \
  "local-lint git lookup failure"
# dependency-review alone is a root-resolving leg too: the
# fallback diagnostic and the validator working directory
# bind under both a missing git and a failing lookup, so
# dropping it from checkout detection fails here.
reset_stubs
status=0
out=$(cd "$consumer" && STUB_LOG="$tmp/stub.log" \
  STUB_FAIL_DIR="$tmp/fail" PATH="$stub_no_git" \
  bash "$here/local-lint.sh" --checks dependency-review \
    --working-directory sub 2>&1) || status=$?
expect_status zero "local-lint missing git dependency-review" \
  "$status"
out_contains "git is not installed" \
  "local-lint missing git dependency-review"
out_contains "treating the working directory as the checkout root" \
  "local-lint missing git dependency-review"
out_contains "dependency-review: not run locally" \
  "local-lint missing git dependency-review"
log_contains "python3 cwd=$consumer_root/sub args=" \
  "local-lint missing git dependency-review"
log_contains "check-licenses.py" \
  "local-lint missing git dependency-review"
reset_stubs
status=0
out=$(cd "$consumer" && STUB_LOG="$tmp/stub.log" \
  STUB_FAIL_DIR="$tmp/fail" PATH="$stub_bad_git" \
  bash "$here/local-lint.sh" --checks dependency-review \
    --working-directory sub 2>&1) || status=$?
expect_status zero "local-lint git lookup dependency-review" \
  "$status"
out_contains "detected dubious ownership" \
  "local-lint git lookup dependency-review"
out_contains "treating the working directory as the checkout root" \
  "local-lint git lookup dependency-review"
out_contains "dependency-review: not run locally" \
  "local-lint git lookup dependency-review"
log_contains "python3 cwd=$consumer_root/sub args=" \
  "local-lint git lookup dependency-review"
log_contains "check-licenses.py" \
  "local-lint git lookup dependency-review"
# With no root-resolving leg selected the lookup does not run
# and its diagnostic does not print.
reset_stubs
status=0
out=$(cd "$consumer" && STUB_LOG="$tmp/stub.log" \
  STUB_FAIL_DIR="$tmp/fail" PATH="$stub_bad_git" \
  bash "$here/local-lint.sh" --checks actionlint \
    --shellcheck-globs '' --working-directory sub 2>&1) \
  || status=$?
expect_status zero "local-lint git lookup unselected" "$status"
out_lacks "dubious ownership" "local-lint git lookup unselected"
out_lacks "treating the working directory" \
  "local-lint git lookup unselected"

# dependency-review alone validates its inputs, reports the
# named skip, and passes on the local legs; an invalid input
# fails the validator leg and the skip is still reported.
reset_stubs
status=0
out=$(run_local --checks dependency-review \
  --dependency-review-fail-on-severity high \
  --dependency-review-comment-summary-in-pr always \
  --dependency-review-allow-licenses Apache-2.0 \
  --dependency-review-allow-dependencies-licenses \
    pkg:npm/example@1.0.0 \
  --dependency-review-config-file typos.toml 2>&1) \
  || status=$?
expect_status zero "local-lint dependency-review" "$status"
out_contains "dependency-review: not run locally" \
  "local-lint dependency-review"
log_contains "check-licenses.py" "local-lint dependency-review"
# Every dependency-review input reaches the validator
# environment under its own name: a swapped or dropped
# variable fails here, not only a missing validator run.
log_contains "INPUT_FAIL_ON_SEVERITY=high" \
  "local-lint dependency-review"
log_contains "INPUT_COMMENT_SUMMARY_IN_PR=always" \
  "local-lint dependency-review"
log_contains "INPUT_CONFIG_FILE=typos.toml" \
  "local-lint dependency-review"
log_contains "INPUT_ALLOW_LICENSES=Apache-2.0" \
  "local-lint dependency-review"
log_contains \
  "INPUT_ALLOW_DEPENDENCIES_LICENSES=pkg:npm/example@1.0.0" \
  "local-lint dependency-review"
reset_stubs
status=0
out=$(run_local --checks dependency-review \
  --dependency-review-fail-on-severity bogus 2>&1) || status=$?
expect_status nonzero "local-lint dependency-review invalid" \
  "$status"
out_contains "lint step failed: validate-dependency-review=failure" \
  "local-lint dependency-review invalid"
out_contains "dependency-review: not run locally" \
  "local-lint dependency-review invalid"
# The typos validator stays skipped in the reverse direction:
# an invalid typos-isolated value cannot fail a
# dependency-review-only run, while its own validator runs.
reset_stubs
status=0
out=$(run_local --checks dependency-review \
  --typos-isolated bogus 2>&1) || status=$?
expect_status zero "local-lint dependency-review only invalid typos" \
  "$status"
out_contains "ok: validate-dependency-review=success" \
  "local-lint dependency-review only invalid typos"
out_contains "dependency-review: not run locally" \
  "local-lint dependency-review only invalid typos"
log_contains "check-licenses.py" \
  "local-lint dependency-review only invalid typos"
log_lacks "typos cwd=" \
  "local-lint dependency-review only invalid typos"

# A validator failure does not stop the check it gates: the
# typos leg still runs and the result names the validator.
reset_stubs
status=0
out=$(run_local --checks typos --typos-config nope.toml 2>&1) \
  || status=$?
expect_status nonzero "local-lint typos config" "$status"
out_contains "lint step failed: validate-typos=failure" \
  "local-lint typos config"
log_contains "typos cwd=$consumer_root args=--config nope.toml" \
  "local-lint typos config"
# An invalid isolated value is the validator's failure alone:
# the typos leg still runs without --isolated, as the typos
# action runs it, instead of a second local failure
# suppressing the tool.
reset_stubs
status=0
out=$(run_local --checks typos --typos-isolated bogus 2>&1) \
  || status=$?
expect_status nonzero "local-lint typos isolated invalid" "$status"
out_contains "invalid isolated input: bogus" \
  "local-lint typos isolated invalid"
out_contains "lint step failed: validate-typos=failure" \
  "local-lint typos isolated invalid"
out_lacks "lint step failed: typos=failure" \
  "local-lint typos isolated invalid"
log_exact "typos cwd=$consumer_root args=" \
  "local-lint typos isolated invalid"
log_lacks "--isolated" "local-lint typos isolated invalid"

# Environment variables mirror the inputs and a flag wins over
# the environment.
reset_stubs
status=0
out=$(cd "$consumer" && STUB_LOG="$tmp/stub.log" \
  STUB_FAIL_DIR="$tmp/fail" PATH="$stub" \
  INPUT_CHECKS=typos INPUT_TYPOS_ISOLATED=true \
  INPUT_TYPOS_CONFIG=typos.toml INPUT_TYPOS_FILES='src/*.rs' \
  bash "$here/local-lint.sh" 2>&1) || status=$?
expect_status zero "local-lint env" "$status"
log_contains \
  "typos cwd=$consumer_root args=--isolated --config typos.toml -- src/lib.rs" \
  "local-lint env"
reset_stubs
status=0
out=$(cd "$consumer" && STUB_LOG="$tmp/stub.log" \
  STUB_FAIL_DIR="$tmp/fail" PATH="$stub" \
  INPUT_CHECKS=typos \
  bash "$here/local-lint.sh" --checks narration \
    --narration-scan all 2>&1) || status=$?
expect_status zero "local-lint flag over env" "$status"
log_contains "check-narration-comments.py --all" \
  "local-lint flag over env"
log_lacks "typos cwd=" "local-lint flag over env"

# A typos-files pattern matching no file reaches typos as a
# literal path, where the real tool fails naming the path.
# The stub exits successfully, so the first run is a literal
# forwarding assertion; with the stub failing, the leg
# result names typos.
reset_stubs
status=0
out=$(run_local --checks typos --typos-files 'nope/*.rs' 2>&1) \
  || status=$?
expect_status zero "local-lint typos literal" "$status"
log_contains "args=-- nope/*.rs" "local-lint typos literal"
reset_stubs
touch "$tmp/fail/typos"
status=0
out=$(run_local --checks typos --typos-files 'nope/*.rs' 2>&1) \
  || status=$?
expect_status nonzero "local-lint typos literal failure" "$status"
out_contains "lint step failed: typos=failure" \
  "local-lint typos literal failure"
log_contains "args=-- nope/*.rs" "local-lint typos literal failure"

# CRLF-separated typos-files resolve both paths, with no
# carriage return left on the first pattern.
reset_stubs
status=0
out=$(run_local --checks typos \
  --typos-files "$(printf 'src/lib.rs\r\nscripts/a.sh')" 2>&1) \
  || status=$?
expect_status zero "local-lint typos CRLF files" "$status"
log_contains "args=-- src/lib.rs scripts/a.sh" \
  "local-lint typos CRLF files"

# A leading-dash file matched by a glob reaches typos after
# --, as a path and never as an option.
printf 'notes\n' > "$consumer/-notes.rs"
reset_stubs
status=0
out=$(run_local --checks typos --typos-files '*.rs' 2>&1) \
  || status=$?
expect_status zero "local-lint typos leading dash" "$status"
log_contains "args=-- -notes.rs" "local-lint typos leading dash"
rm "$consumer/-notes.rs"

# The narration flags reach the checker: base, scan, paths,
# allowlist, and the self-test, each under its own name. A
# caller EVENT_BASE_SHA never leaks into the leg: with no
# narration-base the diff leg derives its base in the
# checkout, as the action derives it from the event.
reset_stubs
status=0
out=$(EVENT_BASE_SHA=leaked run_local --checks narration \
  --narration-scan both --narration-base abc123 \
  --narration-paths "$(printf 'src\nscripts')" \
  --narration-allowlist-file .narration-allowlist 2>&1) \
  || status=$?
expect_status zero "local-lint narration wiring" "$status"
log_contains "check-narration-comments.py --self-test" \
  "local-lint narration wiring"
log_contains \
  "--all --path=src --path=scripts --allowlist-file=.narration-allowlist" \
  "local-lint narration wiring"
log_contains \
  "--base=abc123 --path=src --path=scripts --allowlist-file=.narration-allowlist" \
  "local-lint narration wiring"
log_contains "INPUT_BASE=abc123" "local-lint narration wiring"
log_contains "INPUT_SCAN=both" "local-lint narration wiring"
log_contains "INPUT_ALLOWLIST_FILE=.narration-allowlist" \
  "local-lint narration wiring"
log_contains "INPUT_SELF_TEST=true" \
  "local-lint narration wiring"
log_lacks "leaked" "local-lint narration wiring"
grep -q 'EVENT_BASE_SHA=$' "$tmp/stub.log" \
  || fail "local-lint narration wiring: EVENT_BASE_SHA not empty: $(cat "$tmp/stub.log")"
reset_stubs
status=0
out=$(EVENT_BASE_SHA=leaked run_local --checks narration \
  --narration-scan diff 2>&1) || status=$?
expect_status zero "local-lint narration base leak" "$status"
log_lacks "--base=" "local-lint narration base leak"
log_lacks "leaked" "local-lint narration base leak"

# A blank typos-files fails its leg instead of checking the
# whole tree, and an empty working-directory exits 2 without
# running a leg: empty is the tree and the default, blank and
# empty values are typos in the caller's inputs.
reset_stubs
status=0
out=$(run_local --checks typos --typos-files '   ' 2>&1) \
  || status=$?
expect_status nonzero "local-lint typos blank files" "$status"
out_contains "typos-files is blank" \
  "local-lint typos blank files"
out_contains "lint step failed: typos=failure" \
  "local-lint typos blank files"
log_lacks "typos cwd=" "local-lint typos blank files"
reset_stubs
status=0
out=$(run_local --checks typos --working-directory '' 2>&1) \
  || status=$?
test "$status" -eq 2 \
  || fail "local-lint accepted empty working-directory: status $status: $out"
test ! -s "$tmp/stub.log" \
  || fail "local-lint ran a leg for empty working-directory"
# An existing file named as the working directory is not a
# missing path: exit 2 naming that, without running a leg.
reset_stubs
status=0
out=$(run_local --checks typos \
  --working-directory src/lib.rs 2>&1) || status=$?
test "$status" -eq 2 \
  || fail "local-lint accepted file working-directory: status $status: $out"
out_contains \
  "working directory is not a directory: src/lib.rs" \
  "local-lint file working directory"
out_lacks "does not exist" "local-lint file working directory"
test ! -s "$tmp/stub.log" \
  || fail "local-lint ran a leg for file working-directory"
# A working directory that exists but cannot be entered
# exits 2 naming the requested path, without running a leg
# against the launching checkout. Root enters regardless, so
# the case only binds a non-root runner.
if [ "$(id -u)" -ne 0 ]; then
  mkdir -p "$consumer/noenter/sub"
  chmod 000 "$consumer/noenter"
  reset_stubs
  status=0
  out=$(run_local --checks typos --working-directory noenter \
    2>&1) || status=$?
  chmod 700 "$consumer/noenter"
  test "$status" -eq 2 \
    || fail "local-lint accepted unenterable working-directory: status $status: $out"
  out_contains "cannot enter working directory: noenter" \
    "local-lint unenterable working directory"
  test ! -s "$tmp/stub.log" \
    || fail "local-lint ran a leg for unenterable working-directory"
  chmod 000 "$consumer/noenter"
  reset_stubs
  status=0
  out=$(run_local --checks typos \
    --working-directory noenter/sub 2>&1) || status=$?
  chmod 700 "$consumer/noenter"
  test "$status" -eq 2 \
    || fail "local-lint accepted nested unenterable working-directory: status $status: $out"
  out_contains "cannot enter working directory: noenter/sub" \
    "local-lint nested unenterable working directory"
fi

# A recursive typos-files glob expands under bash 4 globstar
# and fails its leg naming the pattern under bash 3.2, where
# ** would match a narrower set.
reset_stubs
status=0
out=$(run_local --checks typos --typos-files 'src/**/*.rs' \
  2>&1) || status=$?
if [ "${BASH_VERSINFO[0]}" -ge 4 ]; then
  expect_status zero "local-lint typos recursive glob" "$status"
  log_contains "args=-- src/lib.rs" \
    "local-lint typos recursive glob"
else
  expect_status nonzero "local-lint typos recursive glob" \
    "$status"
  out_contains "recursive glob needs bash 4 globstar" \
    "local-lint typos recursive glob"
  log_lacks "typos cwd=" "local-lint typos recursive glob"
fi

# The working directory scopes actionlint and narration; typos
# and both validators run at the checkout root. The config
# files exist only at the root and are named relatively, so a
# validator running under sub fails its leg. The typos-files
# glob likewise expands at the root: under sub it would reach
# typos as the literal pattern. The narration checker is the
# python3 stub here, so its logged working directory under sub
# is the narration leg's, and the dependency-review
# validator's python3 line is at the root.
printf 'allow-licenses: []\n' > "$consumer/dependency-review.yml"
reset_stubs
status=0
out=$(run_local \
  --checks actionlint,typos,narration,dependency-review \
  --working-directory sub --shellcheck-globs 'scripts/*.sh' \
  --typos-config typos.toml --typos-files 'src/*.rs' \
  --dependency-review-config-file dependency-review.yml \
  --narration-scan all 2>&1) || status=$?
expect_status zero "local-lint working directory" "$status"
log_contains "actionlint cwd=$consumer_root/sub" \
  "local-lint working directory"
log_contains "shellcheck cwd=$consumer_root/sub args=-- scripts/b.sh" \
  "local-lint working directory"
log_exact \
  "typos cwd=$consumer_root args=--config typos.toml -- src/lib.rs" \
  "local-lint working directory"
log_contains "python3 cwd=$consumer_root args=" \
  "local-lint working directory"
log_contains "check-licenses.py" \
  "local-lint working directory"
log_contains "INPUT_CONFIG_FILE=dependency-review.yml" \
  "local-lint working directory"
log_contains "python3 cwd=$consumer_root/sub args=" \
  "local-lint working directory"
log_contains "check-narration-comments.py --all" \
  "local-lint working directory"

# A shellcheck glob matching no file is a clean no-op.
reset_stubs
status=0
out=$(run_local --checks actionlint \
  --shellcheck-globs 'nope/*.sh' 2>&1) || status=$?
expect_status zero "local-lint shellcheck no match" "$status"
out_contains "matched no file, skipping: nope/*.sh" \
  "local-lint shellcheck no match"

# Bad selections and arguments exit 2 without running a leg.
for args in "--checks bogus" "--checks typos,typos" \
    "--bogus" "--checks" "--working-directory nope"; do
  reset_stubs
  status=0
  # The word splitting is the argument list under test.
  # shellcheck disable=SC2086
  out=$(run_local $args 2>&1) || status=$?
  test "$status" -eq 2 \
    || fail "local-lint accepted '$args': status $status: $out"
  test ! -s "$tmp/stub.log" \
    || fail "local-lint ran a leg for '$args'"
done
reset_stubs
status=0; out=$(run_local --checks '' 2>&1) || status=$?
test "$status" -eq 2 \
  || fail "local-lint accepted empty checks: status $status: $out"
status=0; out=$(run_local --help 2>&1) || status=$?
expect_status zero "local-lint help" "$status"
out_contains "dependency-review needs the GitHub" \
  "local-lint help"

# The narration leg runs the real checker: a storytelling
# comment fails naming the file, the allowlist exempts the
# exact path, and a clean tree passes.
real_consumer=$tmp/real-consumer
mkdir -p "$real_consumer/src"
git -C "$real_consumer" init -q -b main
git -C "$real_consumer" config user.name "Lint Test"
git -C "$real_consumer" config user.email "lint@example.invalid"
printf '// Previously this used to retry three times.\nfn main() {}\n' \
  > "$real_consumer/src/lib.rs"
git -C "$real_consumer" add src/lib.rs
git -C "$real_consumer" commit -q -m fixture
status=0
out=$(cd "$real_consumer" && bash "$here/local-lint.sh" \
  --checks narration --narration-scan all 2>&1) || status=$?
expect_status nonzero "local-lint narration real" "$status"
out_contains "src/lib.rs" "local-lint narration real"
out_contains "lint step failed: narration=failure" \
  "local-lint narration real"
printf 'src/lib.rs\n' > "$real_consumer/.narration-allowlist"
git -C "$real_consumer" add .narration-allowlist
git -C "$real_consumer" commit -q -m allowlist
status=0
out=$(cd "$real_consumer" && bash "$here/local-lint.sh" \
  --checks narration --narration-scan all \
  --narration-allowlist-file .narration-allowlist 2>&1) \
  || status=$?
expect_status zero "local-lint narration allowlist" "$status"
printf '// Retries are bounded.\nfn main() {}\n' \
  > "$real_consumer/src/lib.rs"
git -C "$real_consumer" add src/lib.rs
git -C "$real_consumer" commit -q -m clean
status=0
out=$(cd "$real_consumer" && bash "$here/local-lint.sh" \
  --checks narration --narration-scan all 2>&1) || status=$?
expect_status zero "local-lint narration clean" "$status"

# The local entrypoint mirrors the action contract, derived
# from the action itself: every input the action declares
# has a parser flag, an INPUT_* environment variable with
# the action default, and a step wiring it, and every parser
# flag is an action input. A new action input with no local
# flag, a help-only flag mention, or a changed default fails
# here instead of drifting.
action_inputs=$(awk '
  /^inputs:/ { in_inputs = 1; next }
  /^runs:/ { in_inputs = 0 }
  in_inputs && /^  [a-z0-9-]+:/ {
    name = $1; sub(/:$/, "", name); print name
  }
' "$action")
test -n "$action_inputs" || fail "no inputs parsed from lint action"
action_defaults=$(awk '
  /^inputs:/ { in_inputs = 1; next }
  /^runs:/ { in_inputs = 0 }
  in_inputs && /^  [a-z0-9-]+:/ {
    name = $1; sub(/:$/, "", name); next
  }
  in_inputs && /^    default:/ {
    value = $0; sub(/^    default: ?/, "", value)
    print name "\t" value
  }
' "$action")
test "$(printf '%s\n' "$action_inputs" | wc -l | tr -d ' ')" = \
  "$(printf '%s\n' "$action_defaults" | wc -l | tr -d ' ')" \
  || fail "lint action input without a default: $action_inputs"
# The space-separated and --flag=value arms are parsed
# separately, and the assignment case after them separately
# again: one combined flag list stays green when a flag drops
# out of a single arm, because the other arms still name it.
parser_case=$(awk '
    /^while \[ "\$#" -gt 0 \]/ { in_parser = 1 }
    in_parser { print }
    in_parser && /^  esac$/ { exit }
  ' "$here/local-lint.sh")
test -n "$parser_case" || fail "no parser case parsed from local-lint"
space_flags=$(printf '%s\n' "$parser_case" \
  | grep -v '=\*' \
  | grep -oE -- '--[a-z0-9][a-z0-9-]*' | sort -u) || true
equals_flags=$(printf '%s\n' "$parser_case" \
  | grep '=\*' \
  | grep -oE -- '--[a-z0-9][a-z0-9-]*=\*' \
  | sed 's/=\*$//' | sort -u) || true
assignment_flags=$(awk '
    /^while \[ "\$#" -gt 0 \]/ { in_parser = 1 }
    in_parser && /^  esac$/ { in_assign = 1; next }
    in_assign { print }
    in_assign && /^done$/ { exit }
  ' "$here/local-lint.sh" \
  | grep -oE '^    --[a-z0-9][a-z0-9-]*' \
  | sed 's/^ *//' | sort -u) || true
test -n "$space_flags" || fail "no space-form parser flags parsed"
test -n "$equals_flags" || fail "no equals-form parser flags parsed"
test -n "$assignment_flags" || fail "no assignment parser flags parsed"
strip_quotes() {
  local value=$1
  case "$value" in
    \'*\'|\"*\") value=${value#?}; value=${value%?} ;;
  esac
  printf '%s' "$value"
}
for input in $action_inputs; do
  grep -qx -- "--$input" <<< "$space_flags" \
    || fail "local-lint space-form parser has no flag for lint input: $input"
  grep -qx -- "--$input" <<< "$equals_flags" \
    || fail "local-lint equals-form parser has no flag for lint input: $input"
  grep -qx -- "--$input" <<< "$assignment_flags" \
    || fail "local-lint parser does not assign lint input: $input"
  grep -qF "inputs.$input" "$action" \
    || fail "lint action does not wire its input: $input"
  env_name=INPUT_$(printf '%s' "$input" | tr 'a-z-' 'A-Z_')
  local_init=$(grep -oE "\\$\\{$env_name-[^}]*\\}" \
    "$here/local-lint.sh" | head -n 1) || true
  test -n "$local_init" \
    || fail "local-lint has no $env_name default for lint input: $input"
  local_default=${local_init#"\${$env_name-"}
  local_default=${local_default%\}}
  action_default=$(printf '%s\n' "$action_defaults" \
    | awk -F '\t' -v name="$input" '$1 == name { print $2 }')
  test "$(strip_quotes "$local_default")" = \
    "$(strip_quotes "$action_default")" \
    || fail "local-lint $input default is '$local_default', action default is '$action_default'"
done
for flag in $space_flags; do
  test "$flag" = --help && continue
  grep -qx "${flag#--}" <<< "$action_inputs" \
    || fail "local-lint space-form parser flag is not a lint input: $flag"
done
for flag in $equals_flags; do
  grep -qx "${flag#--}" <<< "$action_inputs" \
    || fail "local-lint equals-form parser flag is not a lint input: $flag"
done
for flag in $assignment_flags; do
  grep -qx "${flag#--}" <<< "$action_inputs" \
    || fail "local-lint assignment flag is not a lint input: $flag"
done
# The unpinned-local-versions note names the CI pins, parsed
# from the action: a pin bump without the note fails here.
actionlint_version=$(sed -n \
  's/^        ACTIONLINT_VERSION: //p' "$action")
typos_version=$(sed -n \
  's/.*crate-ci\/typos@[^ ]* # v//p' "$action")
test -n "$actionlint_version" || fail "no actionlint pin parsed"
test -n "$typos_version" || fail "no typos pin parsed"
# The README checks scope to the local-lint documentation:
# the installer and portability sections elsewhere in the
# README carry the same strings and must not satisfy them.
readme_local=$(sed -n \
  '/^The same checks run locally/,/^### /p' \
  "$here/../README.md")
test -n "$readme_local" \
  || fail "no local-lint documentation parsed from README"
for needle in "actionlint $actionlint_version" \
    "typos $typos_version" "bash 4"; do
  grep -qF "$needle" "$here/local-lint.sh" \
    || fail "local-lint.sh does not name: $needle"
  grep -qF "$needle" <<< "$readme_local" \
    || fail "README local-lint documentation does not name: $needle"
done
grep -qF -e \
  "-ignore 'unexpected key \"queue\" for \"concurrency\" section\\. expected one of \"cancel-in-progress\", \"group\"'" \
  "$here/local-lint.sh" \
  || fail "local-lint queue ignore differs from the action"
grep -qF -e \
  "-ignore 'property \"(workflow_repository|workflow_sha)\" is not defined in object type \\{check_run_id: number; container:'" \
  "$here/local-lint.sh" \
  || fail "local-lint workflow property ignore differs"
grep -qF -e 'actionlint -pyflakes=' "$here/local-lint.sh" \
  || fail "local-lint does not disable pyflakes"

echo "lint tests passed"
