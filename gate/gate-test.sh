#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fail() { echo "FAIL: $*" >&2; exit 1; }
yaml_check() { python3 "$here/../yaml-guards/check.py" "$@"; }

# Separators are comma, space, tab, and newline, mixed; the
# exit code separates a failed needed job (1) from an input
# the gate cannot read (2).
assert_gate() {
  local code=0
  INPUT_RESULTS="$1" INPUT_INFRA_RESULTS='' \
    GITHUB_STEP_SUMMARY='' \
    bash "$here/gate.sh" > /dev/null 2>&1 || code=$?
  test "$code" = "$2" || fail "gate '$1': exit $code, want $2"
}
assert_gate 'success,skipped' 0
assert_gate 'skipped skipped' 0
assert_gate "$(printf 'success\nskipped')" 0
assert_gate "$(printf 'success\tskipped')" 0
assert_gate "$(printf 'success, skipped\n success')" 0
assert_gate 'failure' 1
assert_gate 'cancelled' 1
assert_gate 'abandoned' 1
assert_gate 'success,failure' 1
assert_gate 'success cancelled' 1
assert_gate '' 2
assert_gate 'bogus' 2
assert_gate 'success,bogus' 2
assert_gate 'SUCCESS' 2
assert_gate 'success;skipped' 2
# An infra leg whose checks ran and failed fails the gate
# even though continue-on-error made the job result success.
# A leg the runner never acquired and a leg the runner
# stopped pass with a warning. A success result with a
# skipped or empty outcome means the runner acquired the
# job but the checks never ran, and fails. A failure result
# means the leg was wired without continue-on-error and
# fails like a plain result. Impossible combinations exit
# 2 instead of passing silently.
assert_infra() {
  local code=0
  INPUT_RESULTS=success INPUT_INFRA_RESULTS="$1" \
    GITHUB_STEP_SUMMARY='' bash "$here/gate.sh" > /dev/null 2>&1 || code=$?
  test "$code" = "$2" || fail "gate infra '$1': exit $code, want $2"
}
assert_infra 'rust-macos=success:success' 0
assert_infra 'rust-macos=skipped:' 0
assert_infra 'rust-macos=cancelled:' 0
assert_infra 'rust-macos=abandoned:' 0
assert_infra 'rust-macos=abandoned:cancelled' 0
assert_infra 'rust-macos=abandoned:failure' 1
assert_infra 'rust-macos=success:cancelled' 0
assert_infra 'rust-macos=cancelled:cancelled' 0
assert_infra 'rust-macos=cancelled:skipped' 0
assert_infra 'rust-macos=cancelled:success' 0
assert_infra 'rust-macos=success:skipped' 1
assert_infra 'rust-macos=success:' 1
assert_infra 'rust-macos=skipped:success' 2
assert_infra 'rust-macos=skipped:cancelled' 2
assert_infra ',' 2
assert_infra 'rust-macos=success:failure' 1
assert_infra 'rust-macos=failure:failure' 1
assert_infra 'rust-macos=failure:' 1
assert_infra 'rust-macos=cancelled:failure' 1
assert_infra 'rust-macos=success:success,other=cancelled:' 0
# A warning leg never erases a failed checks outcome, in
# either order, and a skipped result with a skipped outcome
# is impossible: the checks step never ran under a skipped
# job, so its outcome is empty.
assert_infra 'rust-macos=success:failure,other=cancelled:' 1
assert_infra 'other=cancelled:,rust-macos=success:failure' 1
assert_infra 'rust-macos=skipped:skipped' 2
assert_infra 'rust-macos=skipped:failure' 2
assert_infra 'rust-macos=success:bogus' 2
assert_infra 'rust-macos=bogus:success' 2
assert_infra 'rust-macos' 2
assert_infra 'rust-macos=success' 2
assert_infra '=success:success' 2
assert_infra 'rust.macos=success:success' 2
assert_infra 'rust-macos=success:success,rust-macos=cancelled:' 2
assert_infra 'rust-macos=success:success:extra' 2
# The warning names the leg and reaches the step summary:
# a cancelled leg passing silently would read as a pass.
summary=$(mktemp)
out=$(INPUT_RESULTS=success \
  INPUT_INFRA_RESULTS='rust-macos=cancelled:' \
  GITHUB_STEP_SUMMARY="$summary" bash "$here/gate.sh")
case "$out" in
  *'::warning title=rust-macos did not run::'*) ;;
  *) fail "infra warning missing: $out" ;;
esac
grep -q 'rust-macos did not run' "$summary" \
  || fail "infra warning missing from step summary"
rm -f "$summary"
# Simulated legs never append to the runner summary the
# test itself runs under: the helpers clear it, and only
# the dedicated assertions set a temporary file. The plain
# helper also clears inherited infra results and the infra
# helper pins the plain results, so an exported failing
# value for either input cannot leak into a simulated leg.
ambient=$(mktemp)
( export INPUT_INFRA_RESULTS='mac=success:failure'
  GITHUB_STEP_SUMMARY="$ambient" assert_gate success 0 )
( export INPUT_RESULTS=failure
  GITHUB_STEP_SUMMARY="$ambient" \
    assert_infra 'rust-macos=cancelled:' 0 )
test ! -s "$ambient" \
  || fail "simulated infra leg wrote to the ambient summary"
rm -f "$ambient"
# A leg cancelled after its checks passed warns on both
# channels with that phrase, never as a leg that did not
# run: the checks did run and pass.
summary=$(mktemp)
out=$(INPUT_RESULTS=success \
  INPUT_INFRA_RESULTS='rust-macos=cancelled:success' \
  GITHUB_STEP_SUMMARY="$summary" bash "$here/gate.sh")
case "$out" in
  *'::warning title=rust-macos ended after checks passed::'*) ;;
  *) fail "cancelled-after-passed warning missing: $out" ;;
esac
grep -q 'rust-macos ended after checks passed' "$summary" \
  || fail "cancelled-after-passed warning missing from summary"
if grep -q 'did not run' "$summary"; then
  fail "cancelled-after-passed leg reads as did not run in summary"
fi
rm -f "$summary"
# A cancelled outcome on a success result is the runner
# stopping the leg mid-checks: did-not-run phrase on both
# channels, never cancelled-after-passed.
summary=$(mktemp)
out=$(INPUT_RESULTS=success \
  INPUT_INFRA_RESULTS='rust-macos=success:cancelled' \
  GITHUB_STEP_SUMMARY="$summary" bash "$here/gate.sh")
case "$out" in
  *'::warning title=rust-macos did not run::'*) ;;
  *) fail "success:cancelled warning missing: $out" ;;
esac
grep -q 'rust-macos did not run' "$summary" \
  || fail "success:cancelled warning missing from summary"
rm -f "$summary"
# The results input is required with no default, and the step
# receives it through the environment: a default would let a
# caller who wires nothing pass the required check, and a
# deleted env line fails every gate the same way.
action="$here/action.yml"
# Optionality and defaults are parsed per input: a quoted,
# spaced, or flow default key is the same default to GitHub
# and invisible to a plain-spelling count. Only the
# infra-results input may default, to empty: a caller with
# no infra leg wires nothing and the plain results decide.
yaml_check input "$action" results required=true default=none \
  || fail "results input is not required without a default"
yaml_check input "$action" infra-results required=false default= \
  || fail "infra-results input is not optional defaulting to empty"
yaml_check no-other-defaults "$action" infra-results \
  || fail "action defaults are not the one infra default"
# shellcheck disable=SC2016
for line in \
    '      shell: bash' \
    '      env:' \
    '        INPUT_RESULTS: ${{ inputs.results }}' \
    '        INPUT_INFRA_RESULTS: ${{ inputs.infra-results }}' \
    '        ACTION_PATH: ${{ github.action_path }}' \
    '        bash "$action_path/gate.sh"'; do
  grep -qxF "$line" "$action" || fail "action does not wire: $line"
done
# The composite step is the verdict: continue-on-error
# masks a gate failure and a condition skips it, either way
# leaving the required gate job green. Neither has a
# legitimate use in this action, in any YAML spelling.
yaml_check coe "$action" || fail "gate action is continue-on-error"
yaml_check no-step-key "$action" if \
  || fail "gate action carries a condition"
# The infra-leg fixtures keep their checks green: the
# designed failure and timeout sit under step-level
# continue-on-error, never job-level, which still leaves a
# red check conclusion on the PR. Removing the step
# continue-on-error reddens the fixture job and the verdict
# assertion; restoring the job form fails here.
ci="$here/../.github/workflows/ci.yml"
for leg in gate-infra-failure-leg gate-infra-timeout-leg; do
  yaml_check no-job-key "$ci" "$leg" continue-on-error \
    || fail "$leg is job-level continue-on-error"
done
yaml_check step "$ci" fixture-failure-checks coe=true \
  || fail "failure fixture checks are not continue-on-error"
yaml_check step "$ci" fixture-timeout-checks coe=true \
  || fail "timeout fixture checks are not continue-on-error"

echo "gate tests passed"
