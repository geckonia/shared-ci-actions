#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fail() { echo "FAIL: $*" >&2; exit 1; }

# Every rust leg restores the cache and only main saves it,
# per job: a template-wide count passes with the cache moved
# to a job that builds nothing. The other jobs set no cache.
job_block() {
  awk -v job="  $1:" '
    $0 == job { in_job = 1; print; next }
    in_job && /^  [a-z]/ { exit }
    in_job { print }
  ' "$2"
}
# The cache inputs sit on the rust-checks step itself, not
# on another step of the job.
step_block() {
  awk -v job="  $1:" -v needle="$2" '
    $0 == job { in_job = 1; next }
    in_job && /^  [a-z]/ { exit }
    in_job && /^      - / {
      if (found) { printf "%s", block; exit }
      block = ""; found = 0
    }
    in_job { block = block $0 "\n"; if (index($0, needle)) found = 1 }
    END { if (found) printf "%s", block }
  ' "$3"
}
for job in test msrv rust-macos rust-windows; do
  block=$(step_block "$job" 'shared-ci-actions/rust-checks@' \
    "$here/rust-ci.yml")
  [ -n "$block" ] || fail "rust template $job has no rust-checks step"
  grep -qx '          cache: "true"' <<< "$block" \
    || fail "rust template $job rust-checks step does not set cache"
  grep -qx '          cache-save-if-main: "true"' <<< "$block" \
    || fail "rust template $job rust-checks step does not set cache-save-if-main"
done
for job in changes lint gate; do
  block=$(job_block "$job" "$here/rust-ci.yml")
  [ -n "$block" ] || fail "rust template has no $job job"
  if grep -q 'cache' <<< "$block"; then
    fail "rust template $job sets cache inputs"
  fi
done
block=$(job_block docker "$here/docker.yml")
[ -n "$block" ] || fail "docker template has no docker job"
grep -qx '          cache-scope: tool' <<< "$block" \
  || fail "docker template job does not set its cache scope"
# Neither template filters its trigger by path: the rust
# template gates heavy jobs on the paths-filter output, and
# a source change that breaks the image build builds on the
# pull request. paths and paths-ignore both filter.
for template in rust-ci.yml docker.yml codeql.yml; do
  if grep -Eq '^    paths(-ignore)?[[:space:]]*:' "$here/$template"; then
    fail "$template trigger is paths-filtered"
  fi
done
# Every shared-ci pin in a template names the same release: the
# template pins one release SHA for every action.
for template in rust-ci.yml docker.yml codeql.yml; do
  versions=$(grep -o 'shared-ci-actions/[^@]*@<full-commit-sha> # v[0-9.]*' \
    "$here/$template" | grep -o 'v[0-9.]*$' | sort -u)
  test "$versions" = "v3.0.0" \
    || fail "$template pin versions are not one v3.0.0: $versions"
done
# Each named pin is present: one version across the template
# still passes when a pin line disappears.
test "$(grep -c 'shared-ci-actions/paths-filter@<full-commit-sha> # v3.0.0' "$here/rust-ci.yml")" = "1" \
  || fail "rust template paths-filter pin"
test "$(grep -c 'shared-ci-actions/lint@<full-commit-sha> # v3.0.0' "$here/rust-ci.yml")" = "1" \
  || fail "rust template lint pin"
test "$(grep -c 'shared-ci-actions/rust-checks@<full-commit-sha> # v3.0.0' "$here/rust-ci.yml")" = "4" \
  || fail "rust template rust-checks pins"
test "$(grep -c 'shared-ci-actions/read-rust-version@<full-commit-sha> # v3.0.0' "$here/rust-ci.yml")" = "1" \
  || fail "rust template read-rust-version pin"
test "$(grep -c 'shared-ci-actions/gate@<full-commit-sha> # v3.0.0' "$here/rust-ci.yml")" = "1" \
  || fail "rust template gate pin"
test "$(grep -c 'shared-ci-actions/docker-build@<full-commit-sha> # v3.0.0' "$here/docker.yml")" = "1" \
  || fail "docker template docker-build pin"
test "$(grep -c 'actions/checkout@<full-commit-sha> # v7.0.1' "$here/rust-ci.yml")" = "6" \
  || fail "rust template checkout pins"
test "$(grep -c 'actions/checkout@<full-commit-sha> # v7.0.1' "$here/docker.yml")" = "1" \
  || fail "docker template checkout pin"

# The codeql template gates only the rust scan, only on a
# documentation-only pull request: the scan condition is the
# exact fail-closed form (a non-pull-request event, or any
# classification other than an explicit code=false, scans; the
# status function is !cancelled(), so a cancelled superseded
# run does not start the scan), the
# actions scan has no condition, and each gate job carries one
# required check name over its own scan result.
block=$(job_block scan-rust "$here/codeql.yml")
[ -n "$block" ] || fail "codeql template has no scan-rust job"
grep -qxF "      !cancelled() && (github.event_name != 'pull_request' ||" \
  <<< "$block" || fail "codeql scan-rust condition event side"
grep -qxF "      needs.changes.outputs.code != 'false')" \
  <<< "$block" || fail "codeql scan-rust condition code side"
grep -qx '    needs: changes' <<< "$block" \
  || fail "codeql scan-rust does not need changes"
block=$(job_block scan-actions "$here/codeql.yml")
[ -n "$block" ] || fail "codeql template has no scan-actions job"
if grep -qE '^    (if|needs):' <<< "$block"; then
  fail "codeql scan-actions is gated"
fi
gate_check() {
  block=$(job_block "$1" "$here/codeql.yml")
  [ -n "$block" ] || fail "codeql template has no $1 job"
  grep -qxF "    name: $2" <<< "$block" \
    || fail "codeql $1 name is not the required context"
  grep -qx "    needs: $3" <<< "$block" \
    || fail "codeql $1 does not need $3"
  grep -qxF '    if: always()' <<< "$block" \
    || fail "codeql $1 is not always-run"
  grep -qxF "          results: \${{ needs.$3.result }}" <<< "$block" \
    || fail "codeql $1 does not gate on $3 result"
}
gate_check gate-rust 'Analyze (rust, none)' scan-rust
gate_check gate-actions 'Analyze (actions, none)' scan-actions
# Push to main and the weekly schedule stay: dropping either
# trigger to save minutes fails here. The pull request trigger
# carries no branch or path filter.
grep -qx '  pull_request:' "$here/codeql.yml" \
  || fail "codeql template pull request trigger"
grep -qx '    branches: \[main\]' "$here/codeql.yml" \
  || fail "codeql template push trigger"
grep -qx '  schedule:' "$here/codeql.yml" \
  || fail "codeql template schedule trigger"
grep -qE '^    - cron: ' "$here/codeql.yml" \
  || fail "codeql template weekly cron"
# Cancellation is pull-request-only and push/scheduled runs get
# a per-run group, so they never cancel or queue behind a run.
grep -qxF "  cancel-in-progress: \${{ github.event_name == 'pull_request' }}" \
  "$here/codeql.yml" || fail "codeql template cancel condition"
grep -qxF "    github.event_name == 'pull_request' && 'pr' || github.run_id }}" \
  "$here/codeql.yml" || fail "codeql template concurrency group"
# The query suite is named on both scans and results upload:
# a downgraded suite or a suppressed upload fails here.
test "$(grep -c '          queries: security-and-quality' \
  "$here/codeql.yml")" = "2" || fail "codeql template query suites"
if grep -q 'upload:' "$here/codeql.yml"; then
  fail "codeql template sets upload"
fi
test "$(grep -c 'shared-ci-actions/paths-filter@<full-commit-sha> # v3.0.0' \
  "$here/codeql.yml")" = "1" || fail "codeql template paths-filter pin"
test "$(grep -c 'shared-ci-actions/codeql@<full-commit-sha> # v3.0.0' \
  "$here/codeql.yml")" = "2" || fail "codeql template codeql pins"
test "$(grep -c 'shared-ci-actions/gate@<full-commit-sha> # v3.0.0' \
  "$here/codeql.yml")" = "2" || fail "codeql template gate pins"
test "$(grep -c 'actions/checkout@<full-commit-sha> # v7.0.1' \
  "$here/codeql.yml")" = "3" || fail "codeql template checkout pins"
echo "templates tests passed"
