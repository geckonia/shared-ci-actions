#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fail() { echo "FAIL: $*" >&2; exit 1; }

# Every rust leg restores the cache; the stable legs save
# only from main and the MSRV leg never saves, per job: a
# template-wide count passes with the cache moved to a job
# that builds nothing. The other jobs set no cache.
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
for job in test rust-macos rust-windows; do
  block=$(step_block "$job" 'shared-ci-actions/rust-checks@' \
    "$here/rust-ci.yml")
  [ -n "$block" ] || fail "rust template $job has no rust-checks step"
  grep -qx '          cache: "true"' <<< "$block" \
    || fail "rust template $job rust-checks step does not set cache"
  grep -qx '          cache-save-if-main: "true"' <<< "$block" \
    || fail "rust template $job rust-checks step does not set cache-save-if-main"
done
block=$(step_block msrv 'shared-ci-actions/rust-checks@' \
  "$here/rust-ci.yml")
[ -n "$block" ] || fail "rust template msrv has no rust-checks step"
grep -qx '          cache: "true"' <<< "$block" \
  || fail "rust template msrv rust-checks step does not set cache"
grep -qx '          cache-restore-only: "true"' <<< "$block" \
  || fail "rust template msrv rust-checks step does not set cache-restore-only"
if grep -qx '          cache-save-if-main: "true"' <<< "$block"; then
  fail "rust template msrv rust-checks step saves the cache"
fi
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
grep -qx '          load: "true"' <<< "$block" \
  || fail "docker template job does not load the image for smoke steps"
grep -qx '          cache-save-if-main: "true"' <<< "$block" \
  || fail "docker template job does not set cache-save-if-main"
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
for template in rust-ci.yml docker.yml codeql.yml mutants.yml cache-audit.yml; do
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
test "$(grep -c 'shared-ci-actions/rust-deny@<full-commit-sha> # v3.0.0' "$here/rust-ci.yml")" = "1" \
  || fail "rust template rust-deny pin"
test "$(grep -c 'shared-ci-actions/docker-build@<full-commit-sha> # v3.0.0' "$here/docker.yml")" = "1" \
  || fail "docker template docker-build pin"
test "$(grep -c 'actions/checkout@<full-commit-sha> # v7.0.1' "$here/rust-ci.yml")" = "6" \
  || fail "rust template checkout pins"
test "$(grep -c 'actions/checkout@<full-commit-sha> # v7.0.1' "$here/docker.yml")" = "1" \
  || fail "docker template checkout pin"
# Every template pin is a placeholder the copying repository
# fills at one release: a real SHA here is tracked by no
# Dependabot entry and goes stale silently.
for template in rust-ci.yml docker.yml codeql.yml mutants.yml cache-audit.yml; do
  if grep -Eq 'uses: [^ ]+@[0-9a-f]{40}' "$here/$template"; then
    fail "$template carries a real pin SHA instead of the placeholder"
  fi
done
test "$(grep -c 'actions/upload-artifact@<full-commit-sha> # v7.0.2' "$here/mutants.yml")" = "2" \
  || fail "mutants template upload-artifact pins"
test "$(grep -c 'actions/download-artifact@<full-commit-sha> # v8.0.2' "$here/mutants.yml")" = "1" \
  || fail "mutants template download-artifact pin"
# The mutants matrix is concurrency-capped: the organisation
# has 20 hosted runners in total, so an uncapped matrix eats
# every runner and starves pull-request CI. Two parallel
# shards, eight shards, and the per-shard caps are one budget;
# raising any one without the others breaks it.
# shellcheck disable=SC2016
for line in \
    '      max-parallel: 2' \
    '    timeout-minutes: 60' \
    '        shard: [0, 1, 2, 3, 4, 5, 6, 7]' \
    '          shards: "8"' \
    '          max-shards: "8"' \
    '          max-mutants: "12"' \
    '          budget-minutes: "45"' \
    '          rotate-slice: "true"' \
    '          rotation: ${{ github.run_number }}' \
    '          SHARD: ${{ matrix.shard }}' \
    '          CAUGHT: ${{ steps.mutants.outputs.caught }}' \
    '          MISSED: ${{ steps.mutants.outputs.missed }}' \
    '          TIMEOUT: ${{ steps.mutants.outputs.timeout }}' \
    '          UNVIABLE: ${{ steps.mutants.outputs.unviable }}' \
    '          RESULT: ${{ steps.mutants.outputs.result }}' \
    '          ROTATION: ${{ steps.mutants.outputs.rotation }}' \
    '          WINDOW: ${{ steps.mutants.outputs.window }}' \
    '          cache: "false"'; do
  grep -qxF "$line" "$here/mutants.yml" \
    || fail "mutants template does not wire: $line"
done
# The counts writer is exercised, not grepped: a writer that
# always emits rotation=/window= passes both greps, and the
# empty keys make the report reject whole-scope counts.
counts_tmp=$(mktemp -d)
trap 'rm -rf "$counts_tmp"' EXIT
awk '
  /- name: Write shard counts/ { in_step = 1 }
  in_step && /^        run: \|/ { in_run = 1; next }
  in_run && /^      - / { exit }
  in_run { sub(/^          /, ""); print }
' "$here/mutants.yml" >"$counts_tmp/write-counts.sh"
[ -s "$counts_tmp/write-counts.sh" ] \
  || fail "mutants template counts writer not found"
run_counts_writer() {
  (cd "$counts_tmp" && SHARD=3 CAUGHT=1 MISSED=2 TIMEOUT=0 \
    UNVIABLE=4 RESULT=survivors ROTATION="$1" WINDOW="$2" \
    bash write-counts.sh)
}
run_counts_writer '' ''
printf 'caught=1\nmissed=2\ntimeout=0\nunviable=4\nresult=survivors\n' \
  >"$counts_tmp/want-counts.txt"
cmp "$counts_tmp/want-counts.txt" "$counts_tmp/mutants-counts-3.txt" \
  || fail "mutants template whole-scope counts content"
run_counts_writer 0 '0,1/2'
printf 'rotation=0\nwindow=0,1/2\n' >>"$counts_tmp/want-counts.txt"
cmp "$counts_tmp/want-counts.txt" "$counts_tmp/mutants-counts-3.txt" \
  || fail "mutants template slice counts content"
# The counts env and always() sit on the counts step
# itself: whole-file lines moved to the upload step leave
# the real counts file empty, and a dropped always()
# writes no counts for a failing shard.
counts_step=$(awk '
  /- name: Write shard counts/ { in_step = 1 }
  in_step && /^      - / && !/- name: Write shard counts/ { exit }
  in_step { print }
' "$here/mutants.yml")
[ -n "$counts_step" ] || fail "mutants template has no counts step"
# shellcheck disable=SC2016 # literal template expressions
for line in \
    '        if: always()' \
    '          SHARD: ${{ matrix.shard }}' \
    '          CAUGHT: ${{ steps.mutants.outputs.caught }}' \
    '          MISSED: ${{ steps.mutants.outputs.missed }}' \
    '          TIMEOUT: ${{ steps.mutants.outputs.timeout }}' \
    '          UNVIABLE: ${{ steps.mutants.outputs.unviable }}' \
    '          RESULT: ${{ steps.mutants.outputs.result }}' \
    '          ROTATION: ${{ steps.mutants.outputs.rotation }}' \
    '          WINDOW: ${{ steps.mutants.outputs.window }}'; do
  grep -qxF "$line" <<<"$counts_step" \
    || fail "mutants template counts step does not wire: $line"
done
# The pull-request variant is a separate workflow: a
# non-rotating trigger on the scheduled workflow consumes
# run numbers and repeats windows.
grep -qF 'Pull request variant: a separate workflow file' \
  "$here/mutants.yml" \
  || fail "mutants template pull-request variant is not separate"
if grep -qF "github.event_name != 'pull_request'" "$here/mutants.yml"; then
  fail "mutants template rotates by event in one workflow"
fi
# Scheduled templates queue rather than replace: schedule and
# dispatch share one group on main, and cancel-in-progress
# false alone lets a second dispatch replace a pending
# scheduled run. queue: max keeps every queued run. The
# cache-audit workflow in this repository is a copy of its
# template and carries the same queue.
# The trigger set is exact: requiring schedule and dispatch
# to be present still passes with pull_request added, and a
# pull-request run consumes rotation numbers without
# rotating. Both scheduled templates carry the same set.
on_keys() {
  awk '
    /^on:/ { in_on = 1; next }
    in_on && /^#/ { next }
    in_on && /^[^ ]/ { exit }
    in_on && /^  [\x27\x22]?[a-z_]+[\x27\x22]? *:/ {
      sub(/:.*/, ""); gsub(/[\x27\x22 ]/, ""); print
    }
  ' "$1" | sort | paste -sd, -
}
for template in mutants.yml cache-audit.yml; do
  test "$(on_keys "$here/$template")" = 'schedule,workflow_dispatch' \
    || fail "$template triggers are not exactly schedule+workflow_dispatch: $(on_keys "$here/$template")"
  # shellcheck disable=SC2016
  for line in \
      '  schedule:' \
      '  workflow_dispatch:' \
      'concurrency:' \
      '  group: ${{ github.workflow }}-${{ github.ref }}' \
      '  cancel-in-progress: false' \
      '  queue: max'; do
    grep -qxF "$line" "$here/$template" \
      || fail "$template does not wire: $line"
  done
done
grep -qxF '  queue: max' "$here/../.github/workflows/cache-audit.yml" \
  || fail "cache-audit workflow does not wire:   queue: max"
test "$(on_keys "$here/../.github/workflows/cache-audit.yml")" = 'schedule,workflow_dispatch' \
  || fail "cache-audit workflow triggers are not exactly schedule+workflow_dispatch"
sha256_stdin() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | cut -d' ' -f1
  else
    shasum -a 256 | cut -d' ' -f1
  fi
}
# Structural backstop: both scheduled templates and the
# cache-audit workflow copy are pinned whole-file, so
# wiring moved between jobs, steps or blocks, or a
# top-level key inserted, fails even where no named
# assertion covers it. Regenerate after an intentional
# change: sha256sum templates/mutants.yml
test "$(sha256_stdin <"$here/mutants.yml")" \
  = 1e413195d06706691ad8933131c8eff8adbf7cee893018bfc761f0739f973a73 \
  || fail "mutants template changed; update the pin if intentional"
test "$(sha256_stdin <"$here/cache-audit.yml")" \
  = 68aa0cf741c6a2e1bd16efc9dc4c18666e4180b9ddc094f7e6d203c7939ead86 \
  || fail "cache-audit template changed; update the pin if intentional"
test "$(sha256_stdin <"$here/../.github/workflows/cache-audit.yml")" \
  = 610e891edee70e76c6bbc50c10c62ea049122b017765c79135453dd8e2b2d569 \
  || fail "cache-audit workflow changed; update the pin if intentional"
# Job wiring is asserted per job: the templates have no CI
# fixture, so this test is the only guard on the shape a
# copying repository gets. A flipped changes output or gate
# result passes the required check with every heavy job
# skipped.
assert_job_lines() {
  local job=$1 template=$2
  shift 2
  local block line
  block=$(job_block "$job" "$here/$template")
  [ -n "$block" ] || fail "$template has no $job job"
  for line in "$@"; do
    grep -qxF "$line" <<< "$block" \
      || fail "$template $job does not wire: $line"
  done
}
assert_no_job_line() {
  local block
  block=$(job_block "$1" "$here/$2")
  if grep -q "$3" <<< "$block"; then
    fail "$2 $1 must not carry: $3"
  fi
}
# Triggers, permissions, and concurrency carry the documented
# shape in both templates.
for template in rust-ci.yml docker.yml; do
  # shellcheck disable=SC2016
  for line in \
      '  push:' \
      '    branches: [main]' \
      '  pull_request:' \
      'permissions:' \
      '  contents: read' \
      'concurrency:' \
      '  group: ${{ github.workflow }}-${{ github.ref }}' \
      "  cancel-in-progress: \${{ github.event_name == 'pull_request' || (github.event_name == 'push' && github.ref == 'refs/heads/main') }}"; do
    grep -qxF "$line" "$here/$template" \
      || fail "$template does not wire: $line"
  done
done
grep -qx 'name: ci' "$here/rust-ci.yml" || fail "rust template name"
grep -qx 'name: docker' "$here/docker.yml" || fail "docker template name"
# The changes job publishes the filter code output from a
# full-history checkout and gates on nothing.
# shellcheck disable=SC2016
assert_job_lines changes rust-ci.yml \
  '    runs-on: ubuntu-latest' \
  '    timeout-minutes: 5' \
  '    outputs:' \
  '      code: ${{ steps.filter.outputs.code }}' \
  '      - id: filter' \
  '          persist-credentials: false' \
  '          fetch-depth: 0'
assert_no_job_line changes rust-ci.yml '^    needs:'
assert_no_job_line changes rust-ci.yml '^    if:'
# The lint job is unconditional, holds the pull-request write
# permission dependency review needs, and checks out full
# history for the narration scan.
assert_job_lines lint rust-ci.yml \
  '    runs-on: ubuntu-latest' \
  '    timeout-minutes: 10' \
  '    permissions:' \
  '      contents: read' \
  '      pull-requests: write' \
  '          persist-credentials: false' \
  '          fetch-depth: 0' \
  '          shellcheck-globs: "scripts/*.sh"'
assert_no_job_line lint rust-ci.yml '^    needs:'
assert_no_job_line lint rust-ci.yml '^    if:'
# Every heavy job needs changes and runs only on code.
for job in test msrv rust-macos rust-windows; do
  assert_job_lines "$job" rust-ci.yml \
    '    needs: changes' \
    "    if: needs.changes.outputs.code == 'true'" \
    '          persist-credentials: false'
done
assert_job_lines test rust-ci.yml \
  '    runs-on: ubuntu-latest' \
  '    timeout-minutes: 30' \
  '          toolchain: stable' \
  '          components: clippy,rustfmt' \
  '          checks: fmt,clippy,test,doc' \
  '          assets-gen-bin: example-gen'
# Deny and assets run in the test job, not as separate jobs:
# the deny step sits in the test job and no deny or assets
# job exists beside it.
block=$(step_block test 'shared-ci-actions/rust-deny@' \
  "$here/rust-ci.yml")
[ -n "$block" ] || fail "rust template test has no rust-deny step"
for job in deny assets-drift; do
  if grep -qx "  $job:" "$here/rust-ci.yml"; then
    fail "rust template carries a separate $job job"
  fi
done
# shellcheck disable=SC2016
assert_job_lines msrv rust-ci.yml \
  '    runs-on: ubuntu-latest' \
  '    timeout-minutes: 20' \
  '      - id: toolchain' \
  '          toolchain: ${{ steps.toolchain.outputs.value }}' \
  '          checks: check,test'
assert_job_lines rust-macos rust-ci.yml \
  '    runs-on: macos-latest' \
  '    timeout-minutes: 30' \
  '          toolchain: stable' \
  '          components: clippy,rustfmt' \
  '          checks: clippy,test'
assert_job_lines rust-windows rust-ci.yml \
  '    runs-on: windows-latest' \
  '    timeout-minutes: 30' \
  '          toolchain: stable' \
  '          components: clippy,rustfmt' \
  '          checks: clippy,test'
# The gate needs every job, always runs, and aggregates the
# needs results; it checks out nothing.
# shellcheck disable=SC2016
assert_job_lines gate rust-ci.yml \
  '    needs: [changes, lint, test, msrv, rust-macos, rust-windows]' \
  '    if: always()' \
  '    runs-on: ubuntu-latest' \
  '    timeout-minutes: 5' \
  "          results: \${{ join(needs.*.result, ',') }}"
assert_no_job_line gate rust-ci.yml 'actions/checkout@'
# The docker job builds the smoke image: context, tags, scope,
# load, and no push, on the docker-build step itself.
assert_job_lines docker docker.yml \
  '    runs-on: ubuntu-latest' \
  '    timeout-minutes: 30' \
  '          persist-credentials: false'
block=$(step_block docker 'shared-ci-actions/docker-build@' \
  "$here/docker.yml")
[ -n "$block" ] || fail "docker template has no docker-build step"
for line in \
    '          context: .' \
    '          tags: example/tool:smoke' \
    '          cache-scope: tool' \
    '          cache-save-if-main: "true"' \
    '          load: "true"' \
    '          push: "false"'; do
  grep -qxF "$line" <<< "$block" \
    || fail "docker template step does not wire: $line"
done
# Every input a template passes exists on the action it names:
# an unknown input only warns, so a renamed or not-yet-landed
# input silently stops applying in the copying repository.
template_inputs() {
  awk '
    /^      - uses: geckonia\/shared-ci-actions\// {
      action = $3
      sub(/^geckonia\/shared-ci-actions\//, "", action)
      sub(/@.*/, "", action)
      in_with = 0
      next
    }
    /^      - / { action = ""; in_with = 0 }
    action != "" && /^        with:$/ { in_with = 1; next }
    in_with && /^          [a-z][a-z-]*:/ {
      key = $1
      sub(/:$/, "", key)
      print action, key
      next
    }
    in_with && !/^          / { in_with = 0 }
  ' "$1"
}
for template in rust-ci.yml docker.yml codeql.yml; do
  inputs=$(template_inputs "$here/$template")
  [ -n "$inputs" ] || fail "$template passes no action inputs"
  while read -r action key; do
    grep -qx "  $key:" "$here/../$action/action.yml" \
      || fail "$template passes unknown $action input: $key"
  done <<< "$inputs"
done

# The codeql template gates only the rust scan, only on a
# documentation-only pull request. Job wiring is asserted per
# job like the rust and docker templates: the changes job
# classifies pull requests only and publishes the filter code
# output from a full-history checkout, the scan condition is
# the exact fail-closed form (a non-pull-request event, or any
# classification other than an explicit code=false, scans; the
# status function is !cancelled(), so a cancelled superseded
# run does not start the scan), the actions job has no
# condition, and each scan carries its language, build mode,
# query suite, and the security-events write permission the
# upload needs.
# shellcheck disable=SC2016
assert_job_lines changes codeql.yml \
  "    if: github.event_name == 'pull_request'" \
  '    runs-on: ubuntu-latest' \
  '    timeout-minutes: 5' \
  '    outputs:' \
  '      code: ${{ steps.filter.outputs.code }}' \
  '          persist-credentials: false' \
  '          fetch-depth: 0' \
  '      - id: filter'
assert_no_job_line changes codeql.yml '^    needs:'
assert_no_job_line changes codeql.yml '^    permissions:'
assert_job_lines analyze-rust codeql.yml \
  '    name: Analyze (rust, none)' \
  '    needs: changes' \
  '    if: >-' \
  "      !cancelled() && (github.event_name != 'pull_request' ||" \
  "      needs.changes.outputs.code != 'false')" \
  '    runs-on: ubuntu-latest' \
  '    timeout-minutes: 30' \
  '    permissions:' \
  '      security-events: write' \
  '      contents: read' \
  '          persist-credentials: false' \
  '          language: rust' \
  '          build-mode: none' \
  '          queries: security-and-quality'
assert_job_lines analyze-actions codeql.yml \
  '    name: Analyze (actions, none)' \
  '    runs-on: ubuntu-latest' \
  '    timeout-minutes: 30' \
  '    permissions:' \
  '      security-events: write' \
  '      contents: read' \
  '          persist-credentials: false' \
  '          language: actions' \
  '          build-mode: none' \
  '          queries: security-and-quality'
assert_no_job_line analyze-actions codeql.yml '^    if:'
assert_no_job_line analyze-actions codeql.yml '^    needs:'
# The scan inputs sit on the codeql step itself and the
# classification inputs on their own steps, not on another
# step of the job.
block=$(step_block changes 'actions/checkout@' "$here/codeql.yml")
[ -n "$block" ] || fail "codeql template changes has no checkout step"
for line in \
    '          persist-credentials: false' \
    '          fetch-depth: 0'; do
  grep -qxF "$line" <<< "$block" \
    || fail "codeql template changes checkout step does not wire: $line"
done
block=$(step_block changes 'shared-ci-actions/paths-filter@' \
  "$here/codeql.yml")
[ -n "$block" ] || fail "codeql template changes has no paths-filter step"
grep -qxF '      - id: filter' <<< "$block" \
  || fail "codeql template paths-filter step does not carry the filter id"
for job in analyze-rust analyze-actions; do
  block=$(step_block "$job" 'shared-ci-actions/codeql@' \
    "$here/codeql.yml")
  [ -n "$block" ] || fail "codeql template $job has no codeql step"
  for line in \
      '          build-mode: none' \
      '          queries: security-and-quality'; do
    grep -qxF "$line" <<< "$block" \
      || fail "codeql template $job codeql step does not wire: $line"
  done
done
block=$(step_block analyze-rust 'shared-ci-actions/codeql@' \
  "$here/codeql.yml")
grep -qxF '          language: rust' <<< "$block" \
  || fail "codeql template analyze-rust codeql step does not wire language"
block=$(step_block analyze-actions 'shared-ci-actions/codeql@' \
  "$here/codeql.yml")
grep -qxF '          language: actions' <<< "$block" \
  || fail "codeql template analyze-actions codeql step does not wire language"
# The analyze jobs carry the required check names directly:
# no gate job sits behind either scan.
if grep -Eq '^  gate' "$here/codeql.yml"; then
  fail "codeql template carries a gate job"
fi
if grep -q 'shared-ci-actions/gate@' "$here/codeql.yml"; then
  fail "codeql template pins the gate action"
fi
# Triggers, permissions, and concurrency carry the documented
# shape: push to main and the weekly schedule stay, the pull
# request trigger carries no branch or path filter, the
# top-level permission is contents read, cancellation is
# pull-request and main-push, and scheduled/tag runs get a
# per-run group so they never cancel or queue behind a run.
for line in \
    'name: CodeQL' \
    'on:' \
    '  pull_request:' \
    '  push:' \
    '    branches: [main]' \
    '  schedule:' \
    '    - cron: "0 5 * * 1"' \
    'permissions:' \
    '  contents: read' \
    'concurrency:' \
    '  group: >-'; do
  grep -qxF "$line" "$here/codeql.yml" \
    || fail "codeql template does not wire: $line"
done
# shellcheck disable=SC2016
grep -qxF '    ${{ github.workflow }}-${{ github.ref }}-${{' \
  "$here/codeql.yml" || fail "codeql template concurrency group"
grep -qxF "    (github.event_name == 'pull_request' || (github.event_name == 'push' && github.ref == 'refs/heads/main')) && 'shared' || github.run_id }}" \
  "$here/codeql.yml" || fail "codeql template concurrency group"
grep -qxF "  cancel-in-progress: \${{ github.event_name == 'pull_request' || (github.event_name == 'push' && github.ref == 'refs/heads/main') }}" \
  "$here/codeql.yml" || fail "codeql template cancel condition"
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
test "$(grep -c 'actions/checkout@<full-commit-sha> # v7.0.1' \
  "$here/codeql.yml")" = "3" || fail "codeql template checkout pins"
echo "templates tests passed"
