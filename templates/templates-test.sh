#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fail() { echo "FAIL: $*" >&2; exit 1; }
# Absence and count guards parse the YAML: a quoted, spaced,
# flow, anchored, or block-scalar spelling of the guarded key
# is the same key to GitHub and invisible to a plain grep.
yaml_check() { python3 "$here/../yaml-guards/check.py" "$@"; }

# Every rust leg restores the cache; the stable legs save
# only from main and the MSRV leg never saves, per job: a
# template-wide count passes with the cache moved to a job
# that builds nothing. The other jobs set no cache.
job_block() {
  awk -v job="  $1:" '
    $0 == job { in_job = 1; print; next }
    in_job && /^  [^ #]/ { exit }
    in_job { print }
  ' "$2"
}
# The cache inputs sit on the rust-checks step itself, not
# on another step of the job.
step_block() {
  awk -v job="  $1:" -v needle="$2" '
    $0 == job { in_job = 1; next }
    in_job && /^  [^ #]/ { exit }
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
yaml_check no-step-with "$here/rust-ci.yml" msrv \
  'shared-ci-actions/rust-checks' cache-save-if-main \
  || fail "rust template msrv rust-checks step saves the cache"
yaml_check no-cache-job "$here/rust-ci.yml" changes lint gate \
  || fail "rust template cache-free job sets cache inputs"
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
  yaml_check no-trigger-paths "$here/$template" \
    || fail "$template trigger is paths-filtered"
done
# The trigger set is exact in every template: an added
# trigger (pull_request_target runs with the base
# repository's secrets) passes positive trigger lines.
test "$(yaml_check triggers "$here/rust-ci.yml")" \
  = 'pull_request,push' || fail "rust template triggers"
test "$(yaml_check triggers "$here/docker.yml")" \
  = 'pull_request,push' || fail "docker template triggers"
test "$(yaml_check triggers "$here/codeql.yml")" \
  = 'pull_request,push,schedule' || fail "codeql template triggers"
# The job set is exact in every template and every uses
# value is the release placeholder: an added job or a
# mutable third-party pin is not enumerated by named pins.
test "$(yaml_check jobs "$here/rust-ci.yml")" \
  = 'changes,gate,lint,msrv,rust-macos,rust-windows,test' \
  || fail "rust template jobs"
test "$(yaml_check jobs "$here/docker.yml")" = 'docker' \
  || fail "docker template jobs"
test "$(yaml_check jobs "$here/codeql.yml")" \
  = 'analyze-actions,analyze-rust,changes' \
  || fail "codeql template jobs"
test "$(yaml_check jobs "$here/mutants.yml")" = 'mutants,report' \
  || fail "mutants template jobs"
test "$(yaml_check jobs "$here/cache-audit.yml")" = 'cache-audit' \
  || fail "cache-audit template jobs"
test "$(yaml_check jobs "$here/maintenance.yml")" = 'maintenance' \
  || fail "maintenance template jobs"
# Conditions and dependencies are enumerated exactly in
# every template: a check step conditional on the event
# skips on pull requests while the job and gate read
# success, and an added needs skips the job when the added
# dependency does not succeed.
yaml_check if-exact "$here/rust-ci.yml" \
  "job:test=needs.changes.outputs.code == 'true'" \
  "job:msrv=needs.changes.outputs.code == 'true' && !github.event.pull_request.draft" \
  "job:rust-macos=needs.changes.outputs.code == 'true' && !github.event.pull_request.draft" \
  "job:rust-windows=needs.changes.outputs.code == 'true' && !github.event.pull_request.draft" \
  'job:gate=always()' \
  'step:rust-macos:outcome=always()' \
  || fail "rust template conditions"
yaml_check needs-exact "$here/rust-ci.yml" \
  'test=changes' 'msrv=changes' 'rust-macos=changes' \
  'rust-windows=changes' \
  'gate=changes,lint,msrv,rust-macos,rust-windows,test' \
  || fail "rust template needs"
yaml_check if-exact "$here/docker.yml" \
  'job:docker=!github.event.pull_request.draft' \
  || fail "docker template conditions"
yaml_check needs-exact "$here/docker.yml" \
  || fail "docker template needs"
yaml_check if-exact "$here/codeql.yml" \
  "job:changes=github.event_name == 'pull_request' && !github.event.pull_request.draft" \
  'job:analyze-rust=!cancelled() && !github.event.pull_request.draft' \
  'job:analyze-actions=!github.event.pull_request.draft' \
  "step:analyze-rust:=github.event_name != 'pull_request' || needs.changes.outputs.code != 'false'" \
  "step:analyze-rust:=github.event_name != 'pull_request' || needs.changes.outputs.code != 'false'" \
  || fail "codeql template conditions"
yaml_check needs-exact "$here/codeql.yml" \
  'analyze-rust=changes' \
  || fail "codeql template needs"
yaml_check if-exact "$here/mutants.yml" \
  "job:report=always() && github.event_name == 'schedule'" \
  'step:mutants:=always()' 'step:mutants:=always()' \
  'step:mutants:=always()' \
  || fail "mutants template conditions"
yaml_check needs-exact "$here/mutants.yml" \
  'report=mutants' \
  || fail "mutants template needs"
yaml_check if-exact "$here/cache-audit.yml" \
  || fail "cache-audit template conditions"
yaml_check needs-exact "$here/cache-audit.yml" \
  || fail "cache-audit template needs"
yaml_check if-exact "$here/maintenance.yml" \
  || fail "maintenance template conditions"
yaml_check needs-exact "$here/maintenance.yml" \
  || fail "maintenance template needs"
for template in rust-ci.yml docker.yml codeql.yml mutants.yml cache-audit.yml maintenance.yml; do
  yaml_check template-uses "$here/$template" \
    || fail "$template uses is not the placeholder"
done
# Every shared-ci pin in a template names the same release: the
# template pins one release SHA for every action.
for template in rust-ci.yml docker.yml codeql.yml mutants.yml cache-audit.yml; do
  versions=$(grep -o 'shared-ci-actions/[^@]*@<full-commit-sha> # v[0-9.]*' \
    "$here/$template" | grep -o 'v[0-9.]*$' | sort -u)
  test "$versions" = "v3.0.0" \
    || fail "$template pin versions are not one v3.0.0: $versions"
done
versions=$(grep -o 'shared-ci-actions/[^@]*@<full-commit-sha> # v[0-9.]*' \
  "$here/maintenance.yml" | grep -o 'v[0-9.]*$' | sort -u)
test "$versions" = "v3.7.0" \
  || fail "maintenance.yml pin versions are not one v3.7.0: $versions"
# Each named pin is present: one version across the template
# still passes when a pin line disappears. The parser count
# matches the commented-line count, so a respelled extra copy
# without the version comment fails.
assert_pin() { # template uses count version
  local version_re=${4//./\\.}
  test "$(grep -cE "$2 # $version_re\$" "$here/$1")" = "$3" \
    || fail "$1 pin comment count: $2"
  test "$(yaml_check uses-count "$here/$1" "$2")" = "$3" \
    || fail "$1 pin count: $2"
  # Occurrences by repository, any ref: an extra copy at a
  # mutable ref is the incomplete-copy class, plain spelling
  # included.
  test "$(yaml_check uses-refs "${2%%@*}" "$here/$1" \
    | wc -l | tr -d ' ')" = "$3" \
    || fail "$1 pin occurrences: $2"
}
assert_pin rust-ci.yml 'geckonia/shared-ci-actions/paths-filter@<full-commit-sha>' 1 v3.0.0
assert_pin rust-ci.yml 'geckonia/shared-ci-actions/lint@<full-commit-sha>' 1 v3.0.0
assert_pin rust-ci.yml 'geckonia/shared-ci-actions/rust-checks@<full-commit-sha>' 4 v3.0.0
assert_pin rust-ci.yml 'geckonia/shared-ci-actions/read-rust-version@<full-commit-sha>' 1 v3.0.0
assert_pin rust-ci.yml 'geckonia/shared-ci-actions/gate@<full-commit-sha>' 1 v3.0.0
assert_pin rust-ci.yml 'geckonia/shared-ci-actions/rust-deny@<full-commit-sha>' 1 v3.0.0
assert_pin docker.yml 'geckonia/shared-ci-actions/docker-build@<full-commit-sha>' 1 v3.0.0
assert_pin rust-ci.yml 'actions/checkout@<full-commit-sha>' 6 v7.0.1
assert_pin docker.yml 'actions/checkout@<full-commit-sha>' 1 v7.0.1
# Every template pin is a placeholder the copying repository
# fills at one release: a real SHA here is tracked by no
# Dependabot entry and goes stale silently.
for template in rust-ci.yml docker.yml codeql.yml mutants.yml cache-audit.yml maintenance.yml; do
  yaml_check no-uses-sha "$here/$template" \
    || fail "$template carries a real pin SHA instead of the placeholder"
done
assert_pin maintenance.yml 'geckonia/shared-ci-actions/.github/workflows/maintenance.yml@<full-commit-sha>' 1 v3.7.0
assert_pin mutants.yml 'actions/upload-artifact@<full-commit-sha>' 2 v7.0.2
assert_pin mutants.yml 'actions/download-artifact@<full-commit-sha>' 1 v8.0.2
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
yaml_check no-value-contains "$here/mutants.yml" \
  "github.event_name != 'pull_request'" \
  || fail "mutants template rotates by event in one workflow"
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
for template in mutants.yml cache-audit.yml; do
  test "$(yaml_check triggers "$here/$template")" = 'schedule,workflow_dispatch' \
    || fail "$template triggers are not exactly schedule+workflow_dispatch"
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
# The maintenance template queues the same way, in a
# workflow-only group: a dispatch off any ref queues behind
# the scheduled run instead of racing its automation
# branches.
test "$(yaml_check triggers "$here/maintenance.yml")" = 'schedule,workflow_dispatch' \
  || fail "maintenance template triggers are not exactly schedule+workflow_dispatch"
# shellcheck disable=SC2016
for line in \
    '  schedule:' \
    '    - cron: "17 5 * * 1"' \
    '  workflow_dispatch:' \
    'permissions:' \
    '  contents: read' \
    'concurrency:' \
    '  group: ${{ github.workflow }}' \
    '  cancel-in-progress: false' \
    '  queue: max'; do
  grep -qxF "$line" "$here/maintenance.yml" \
    || fail "maintenance template does not wire: $line"
done
# Every enable-* opt-out is shown as a commented example:
# the toolchain-pin job defaults on and requires a
# dtolnay pin in the calling workflow files, so the
# opt-out shape is part of the template contract.
for line in \
    '      # enable-freshness: false' \
    '      # enable-lockfile-refresh: false' \
    '      # enable-toolchain-pin: false' \
    '      # enable-pin-bump: false' \
    '      # enable-command-bump: false'; do
  grep -qxF "$line" "$here/maintenance.yml" \
    || fail "maintenance template does not show opt-out: $line"
done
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
# The reusable call, the token-name, and the secret mapping
# sit on the maintenance job itself.
# shellcheck disable=SC2016
assert_job_lines maintenance maintenance.yml \
  '    uses: geckonia/shared-ci-actions/.github/workflows/maintenance.yml@<full-commit-sha> # v3.7.0' \
  '      token-name: LOCKFILE_REFRESH_PAT' \
  '    secrets:' \
  '      automation-token: ${{ secrets.LOCKFILE_REFRESH_PAT }}'
# The caller token-name names a real workflow_call input
# on the reusable workflow. The keys shown under with: are
# exactly the workflow_call inputs, the pins entry keys are
# exactly the name plus the keys forwarded into pin-bump,
# and the commented pins example, uncommented as a copying
# repository would, parses as the JSON array and passes
# the pin validator.
yaml_check input "$here/../.github/workflows/maintenance.yml" \
  token-name required=false default=LOCKFILE_REFRESH_PAT \
  || fail "maintenance workflow has no token-name input"
python3 - "$here/maintenance.yml" \
  "$here/../.github/workflows/maintenance.yml" \
  "$here/../pin-bump/action.yml" <<'PYEOF'
import json
import os
import pathlib
import re
import subprocess
import sys

import yaml

template = "templates/maintenance.yml"


def fail(message):
    raise SystemExit(f"{template}: {message}")


lines = pathlib.Path(sys.argv[1]).read_text().splitlines()
workflow = yaml.safe_load(pathlib.Path(sys.argv[2]).read_text())
trigger = workflow.get("on", workflow.get(True)) or {}
try:
    workflow_inputs = set(trigger["workflow_call"]["inputs"])
except (KeyError, TypeError):
    fail("maintenance workflow workflow_call inputs not found")
# Every workflow input is shown under with:, token-name for
# real and the rest as commented examples, and nothing else
# is: a renamed workflow input leaves a stale example, and
# a new input with no example is undiscoverable here.
shown_inputs = []
in_with = False
for line in lines:
    if line == "    with:":
        in_with = True
        continue
    if in_with:
        if line and not line.startswith("      "):
            break
        match = re.match(r"^      (?:# )?([a-z][a-z0-9-]*):", line)
        if match:
            shown_inputs.append(match.group(1))
# Each input shows once: a repeated example, or a prose
# comment starting with an input name beside its example,
# fails here instead of hiding in the set comparison below.
duplicates = sorted(
    {name for name in shown_inputs if shown_inputs.count(name) > 1}
)
if duplicates:
    fail(f"with: keys shown more than once: {duplicates}")
shown_inputs = set(shown_inputs)
if shown_inputs != workflow_inputs:
    fail(
        "with: keys differ from workflow_call inputs: "
        f"stale {sorted(shown_inputs - workflow_inputs)}, "
        f"missing {sorted(workflow_inputs - shown_inputs)}"
    )
start = next(
    (
        index
        for index, line in enumerate(lines)
        if line.strip() == "# pins: >-"
    ),
    None,
)
if start is None:
    fail("no commented pins example")
# Uncomment preserving indentation: the pins line sits at
# the with: level and its block-scalar continuations sit
# deeper, closing brackets on their own line included. A
# continuation dedented to the pins level ends the example
# here and truncates the scalar, exactly as it would for a
# copying repository, instead of being rejoined by hand.
example = []
pins_indent = None
for line in lines[start:]:
    match = re.match(r"^(\s*)# ?(.*)$", line)
    if not match:
        break
    uncommented = match.group(1) + match.group(2)
    if example and not uncommented.strip():
        example.append("")
        continue
    indent = len(uncommented) - len(uncommented.lstrip(" "))
    if pins_indent is None:
        pins_indent = indent
    elif indent <= pins_indent:
        break
    example.append(uncommented)
try:
    doc = yaml.safe_load(
        "jobs:\n  x:\n    with:\n" + "\n".join(example) + "\n"
    )
except yaml.YAMLError as error:
    fail(f"does not parse as YAML: {error}")
try:
    pins_value = doc["jobs"]["x"]["with"]["pins"]
except (KeyError, TypeError):
    fail(f"does not parse to a pins input: {doc!r}")
if not isinstance(pins_value, str):
    fail(f"pins is not a string: {pins_value!r}")
try:
    pins = json.loads(pins_value)
except json.JSONDecodeError as error:
    fail(f"pins is not valid JSON: {error}")
if not isinstance(pins, list) or len(pins) != 1:
    fail(f"pins is not a one-entry array: {pins!r}")
entry = pins[0]
if not isinstance(entry, dict):
    fail(f"pins entry is not an object: {entry!r}")
# The entry keys are the matrix metadata name plus the
# keys the workflow forwards from the matrix into the
# pin-bump action. Forwarded keys must still exist as
# action inputs and every required action input must be
# supplied, so dropping or renaming an action input fails
# here instead of leaving a stale entry key behind.
pin_bump = yaml.safe_load(pathlib.Path(sys.argv[3]).read_text())
try:
    action_inputs = pin_bump["inputs"]
    pin_step = next(
        step
        for step in workflow["jobs"]["pin-bump"]["steps"]
        if str(step.get("uses", "")).endswith("/pin-bump")
    )
    step_with = pin_step["with"]
except (KeyError, StopIteration, TypeError):
    fail("pin-bump action inputs or workflow step not found")
forwarded = {
    key
    for key, value in step_with.items()
    if isinstance(value, str)
    and value.strip() == "${{ matrix.%s }}" % key
}
if not forwarded <= set(action_inputs):
    fail(
        "forwarded keys are not pin-bump inputs: "
        f"{sorted(forwarded - set(action_inputs))}"
    )
required = {
    key
    for key, spec in action_inputs.items()
    if isinstance(spec, dict) and spec.get("required")
}
if not required <= set(step_with):
    fail(
        "required pin-bump inputs not supplied: "
        f"{sorted(required - set(step_with))}"
    )
allowed = {"name"} | forwarded
if not set(entry) <= allowed:
    fail(f"entry carries extra keys: {sorted(set(entry) - allowed)}")
for key in sorted(set(entry) - {"auto-merge"}):
    if not isinstance(entry[key], str):
        fail(f"entry {key} is not a string: {entry[key]!r}")
if "auto-merge" in entry and not isinstance(
    entry["auto-merge"], (bool, str)
):
    fail(f"entry auto-merge is not a boolean: {entry['auto-merge']!r}")
# Exercise the parsed example against the maintenance
# workflow pin validator itself, so a copied example meets
# the same rules: a whitespace-only paths or the
# lockfile-refresh branch passes a truthiness check here
# and fails there.
try:
    step = workflow["jobs"]["pin-bump"]["steps"][0]
except (KeyError, IndexError, TypeError):
    step = {}
if step.get("name") != "Validate the pin entry" or "run" not in step:
    fail("maintenance workflow pin validator step not found")
validator = step["run"]


def run_validator(candidate):
    env = dict(os.environ)
    for key, expression in step.get("env", {}).items():
        match = re.fullmatch(
            r"\$\{\{ matrix\.([a-z][a-z0-9-]*) \}\}",
            str(expression).strip(),
        )
        if match:
            value = candidate.get(match.group(1), "")
        elif key == "DEFAULT_BRANCH":
            value = "main"
        else:
            fail(f"pin validator env {key} not modelled: {expression}")
        if isinstance(value, bool):
            value = "true" if value else "false"
        env[key] = str(value)
    return subprocess.run(
        ["bash", "-s"],
        input=validator,
        env=env,
        capture_output=True,
        text=True,
    )


result = run_validator(entry)
if result.returncode != 0:
    fail(
        "fails pin validation: "
        + (result.stderr.strip() or result.stdout.strip())
    )
for label, mutated in (
    ("whitespace-only paths", {**entry, "paths": "  \n\t"}),
    ("branch lockfile-refresh", {**entry, "branch": "lockfile-refresh"}),
):
    if run_validator(mutated).returncode == 0:
        fail(f"pin validator accepted {label}")
PYEOF
# The ci maintenance job enables toolchain-pin explicitly
# and disables the other jobs, so the self-test leg cannot
# vacate to all-skipped green on a default flip;
# workflow-guards pins the defaults themselves.
assert_job_lines maintenance ../.github/workflows/ci.yml \
  '    uses: ./.github/workflows/maintenance.yml' \
  '      enable-freshness: false' \
  '      enable-lockfile-refresh: false' \
  '      enable-toolchain-pin: true' \
  '      enable-pin-bump: false' \
  '      enable-command-bump: false'
# The ci empty-pins job enables pin-bump alone with the
# '[ ]' spelling, so matrix expansion in the reusable
# workflow catches an empty-pins guard regression; flipping
# either wiring vacates that fixture to all-skipped green.
assert_job_lines maintenance-empty-pins ../.github/workflows/ci.yml \
  '    uses: ./.github/workflows/maintenance.yml' \
  '      enable-freshness: false' \
  '      enable-lockfile-refresh: false' \
  '      enable-toolchain-pin: false' \
  '      enable-pin-bump: true' \
  '      enable-command-bump: false' \
  "      pins: '[ ]'"
# shellcheck disable=SC2016
yaml_check concurrency "$here/mutants.yml" \
  '${{ github.workflow }}-${{ github.ref }}' \
  || fail "mutants template concurrency does not queue"
# shellcheck disable=SC2016
yaml_check concurrency "$here/cache-audit.yml" \
  '${{ github.workflow }}-${{ github.ref }}' \
  || fail "cache-audit template concurrency does not queue"
# shellcheck disable=SC2016
yaml_check concurrency "$here/maintenance.yml" \
  '${{ github.workflow }}' \
  || fail "maintenance template concurrency does not queue"
grep -qxF '  queue: max' "$here/../.github/workflows/cache-audit.yml" \
  || fail "cache-audit workflow does not wire:   queue: max"
test "$(yaml_check triggers "$here/../.github/workflows/cache-audit.yml")" = 'schedule,workflow_dispatch' \
  || fail "cache-audit workflow triggers are not exactly schedule+workflow_dispatch"
sha256_stdin() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | cut -d' ' -f1
  else
    shasum -a 256 | cut -d' ' -f1
  fi
}
# Structural backstop: the scheduled templates and the
# cache-audit workflow copy are pinned whole-file, so
# wiring moved between jobs, steps or blocks, or a
# top-level key inserted, fails even where no named
# assertion covers it. Regenerate after an intentional
# change: sha256sum templates/mutants.yml
test "$(sha256_stdin <"$here/mutants.yml")" \
  = 863e7b7720cfb9ab9852e5cd178b415823d2eb7c2c62364e5fa20eaf0530d180 \
  || fail "mutants template changed; update the pin if intentional"
test "$(sha256_stdin <"$here/cache-audit.yml")" \
  = 68aa0cf741c6a2e1bd16efc9dc4c18666e4180b9ddc094f7e6d203c7939ead86 \
  || fail "cache-audit template changed; update the pin if intentional"
test "$(sha256_stdin <"$here/maintenance.yml")" \
  = 95f9938dea5567271ba2484ea02e897bd4f21c333989231dd15916d51a8b4d8e \
  || fail "maintenance template changed; update the pin if intentional"
test "$(sha256_stdin <"$here/../.github/workflows/cache-audit.yml")" \
  = 610e891edee70e76c6bbc50c10c62ea049122b017765c79135453dd8e2b2d569 \
  || fail "cache-audit workflow changed; update the pin if intentional"
# Job wiring is asserted per job: the templates have no CI
# fixture, so this test is the only guard on the shape a
# copying repository gets. A flipped changes output or gate
# result passes the required check with every heavy job
# skipped.
assert_no_job_key() {
  yaml_check no-job-key "$here/$2" "$1" "$3" \
    || fail "$2 $1 must not carry: $3"
}
# Triggers, permissions, and concurrency carry the documented
# shape in both templates: cancellation is pull-request and
# branch pushes, main included, and scheduled, tag, and
# release runs get a per-run group so they never cancel,
# queue behind, or replace another run.
for template in rust-ci.yml docker.yml; do
  # shellcheck disable=SC2016
  for line in \
      '  push:' \
      '    branches: [main]' \
      '  pull_request:' \
      '    types: [opened, synchronize, reopened, ready_for_review]' \
      'permissions:' \
      '  contents: read' \
      'concurrency:' \
      '  group: >-' \
      "    \${{ github.workflow }}-\${{ github.ref }}\${{" \
      "    !(github.event_name == 'pull_request' ||" \
      "    (github.event_name == 'push' &&" \
      "    !startsWith(github.ref, 'refs/tags/'))) &&" \
      "    format('-{0}', github.run_id) || '' }}" \
      '  cancel-in-progress: >-' \
      "    \${{ github.event_name == 'pull_request' ||" \
      "    (github.event_name == 'push' &&" \
      "    !startsWith(github.ref, 'refs/tags/')) }}"; do
    grep -qxF "$line" "$here/$template" \
      || fail "$template does not wire: $line"
  done
done
# This repository's own workflows carry the same shapes: ci
# cancels superseded pull request and branch runs, main
# included, and the scheduled
# pin-bump job queues with queue: max instead of replacing a
# pending run.
# shellcheck disable=SC2016
for line in \
    'concurrency:' \
    '  group: >-' \
    "    \${{ github.workflow }}-\${{ github.ref }}\${{" \
    "    !(github.event_name == 'pull_request' ||" \
    "    (github.event_name == 'push' &&" \
    "    !startsWith(github.ref, 'refs/tags/'))) &&" \
    "    format('-{0}', github.run_id) || '' }}" \
    '  cancel-in-progress: >-' \
    "    \${{ github.event_name == 'pull_request' ||" \
    "    (github.event_name == 'push' &&" \
    "    !startsWith(github.ref, 'refs/tags/')) }}"; do
  grep -qxF "$line" "$here/../.github/workflows/ci.yml" \
    || fail "ci workflow does not wire: $line"
done
# shellcheck disable=SC2016
for line in \
    '    concurrency:' \
    '      group: maintenance-branch-${{ matrix.branch }}' \
    '      cancel-in-progress: false' \
    '      queue: max'; do
  grep -qxF "$line" "$here/../.github/workflows/pin-bump.yml" \
    || fail "pin-bump workflow does not wire: $line"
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
assert_no_job_key changes rust-ci.yml needs
assert_no_job_key changes rust-ci.yml if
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
assert_no_job_key lint rust-ci.yml needs
assert_no_job_key lint rust-ci.yml if
# Every heavy job needs changes and runs only on code; the
# secondary legs also skip draft pull requests.
assert_job_lines test rust-ci.yml \
  '    needs: changes' \
  "    if: needs.changes.outputs.code == 'true'" \
  '          persist-credentials: false'
for job in msrv rust-macos rust-windows; do
  assert_job_lines "$job" rust-ci.yml \
    '    needs: changes' \
    "    if: needs.changes.outputs.code == 'true' && !github.event.pull_request.draft" \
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
  yaml_check no-job "$here/rust-ci.yml" "$job" \
    || fail "rust template carries a separate $job job"
done
# shellcheck disable=SC2016
assert_job_lines msrv rust-ci.yml \
  '    runs-on: ubuntu-latest' \
  '    timeout-minutes: 20' \
  '      - id: toolchain' \
  '          toolchain: ${{ steps.toolchain.outputs.value }}' \
  '          checks: check,test'
# The macOS leg is continue-on-error with its checks outcome
# published for the gate: a runner that never acquires the
# job cancels it before any step, and only the gate verdict
# separates that from a checks failure. The outcome step
# always runs, so a cancellation after the checks finished
# still publishes their outcome.
# shellcheck disable=SC2016
assert_job_lines rust-macos rust-ci.yml \
  '    runs-on: macos-latest' \
  '    timeout-minutes: 30' \
  '    continue-on-error: true' \
  '    outputs:' \
  '      outcome: ${{ steps.outcome.outputs.value }}' \
  '        id: checks' \
  '          toolchain: stable' \
  '          components: clippy,rustfmt' \
  '          checks: clippy,test' \
  '      - id: outcome' \
  '        if: always()' \
  '          CHECKS_OUTCOME: ${{ steps.checks.outcome }}'
assert_job_lines rust-windows rust-ci.yml \
  '    runs-on: windows-latest' \
  '    timeout-minutes: 30' \
  '          toolchain: stable' \
  '          components: clippy,rustfmt' \
  '          checks: clippy,test'
# The gate needs every job, always runs, and aggregates the
# needs results; the macOS leg aggregates as an infra result
# carrying its checks outcome, never in the plain results
# where its cancellation would fail the gate. It checks out
# nothing.
# shellcheck disable=SC2016
assert_job_lines gate rust-ci.yml \
  "    name: \${{ github.event.pull_request.draft && 'gate (draft)' || 'gate' }}" \
  '    needs: [changes, lint, test, msrv, rust-macos, rust-windows]' \
  '    if: always()' \
  '    runs-on: ubuntu-latest' \
  '    timeout-minutes: 5' \
  '            ${{ needs.changes.result }},${{ needs.lint.result }},${{ needs.test.result }},${{ needs.msrv.result }},${{ needs.rust-windows.result }}' \
  '            rust-macos=${{ needs.rust-macos.result }}:${{ needs.rust-macos.outputs.outcome }}'
yaml_check no-value-contains "$here/rust-ci.yml" 'join(needs' \
  || fail "rust-ci.yml gate aggregates with join(needs)"
# Only the macOS leg is continue-on-error, publishing its
# checks outcome for the gate: anywhere else in a template
# it masks the failure in needs or in the workflow
# conclusion, at job level and at step level alike, in a
# listed job or a newly added one. A literal false
# condition disables a job or step the same way, the macOS
# leg included: its continue-on-error publishes the checks
# outcome, and a false condition on the leg itself skips the
# checks while the gate reads the empty outcome as an infra
# cancellation. The scheduled templates are pinned
# whole-file above, so only the false-condition scan covers
# them here; the mutants shard step is continue-on-error by
# design inside that pin.
for path in "$here"/*.yml "$here"/*.yaml; do
  [ -e "$path" ] || continue
  template=${path##*/}
  yaml_check no-false-if "$path" \
    || fail "$template carries a false condition"
  case "$template" in
    mutants.yml|cache-audit.yml) continue ;;
    rust-ci.yml)
      yaml_check coe "$path" --allow-job rust-macos \
        || fail "$template continue-on-error outside the macOS leg"
      ;;
    *)
      yaml_check coe "$path" \
        || fail "$template is continue-on-error"
      ;;
  esac
done
# The checks id sits on the rust-checks step itself and the
# outcome step publishes that outcome: either binding moved
# or hardcoded masks a checks failure behind a warning.
block=$(step_block rust-macos 'shared-ci-actions/rust-checks@' \
  "$here/rust-ci.yml")
grep -qx '        id: checks' <<< "$block" \
  || fail "rust template checks id is not on the rust-checks step"
block=$(step_block rust-macos 'id: outcome' "$here/rust-ci.yml")
# shellcheck disable=SC2016
for line in \
    '        if: always()' \
    '        env:' \
    '          CHECKS_OUTCOME: ${{ steps.checks.outcome }}' \
    '        run: echo "value=$CHECKS_OUTCOME" >> "$GITHUB_OUTPUT"'; do
  grep -qxF "$line" <<< "$block" \
    || fail "rust template outcome step does not wire: $line"
done
# The aggregated values sit inside the gate step itself: a
# job-wide match still passes with a value moved to another
# step, leaving the gate to read an empty input.
block=$(step_block gate 'shared-ci-actions/gate@' "$here/rust-ci.yml")
# shellcheck disable=SC2016
for line in \
    '        with:' \
    '          results: >-' \
    '            ${{ needs.changes.result }},${{ needs.lint.result }},${{ needs.test.result }},${{ needs.msrv.result }},${{ needs.rust-windows.result }}' \
    '          infra-results: >-' \
    '            rust-macos=${{ needs.rust-macos.result }}:${{ needs.rust-macos.outputs.outcome }}'; do
  grep -qxF "$line" <<< "$block" \
    || fail "rust template gate step does not wire: $line"
done
# A condition on the gate step skips the verdict while the
# job still succeeds, masking every needed failure behind
# the required check.
yaml_check no-step-uses-key "$here/rust-ci.yml" gate \
  'shared-ci-actions/gate' if \
  || fail "rust template gate step carries a condition"
yaml_check no-job-uses "$here/rust-ci.yml" gate 'actions/checkout' \
  || fail "rust-ci.yml gate checks out"
# The docker job builds the smoke image: context, tags, scope,
# load, and no push, on the docker-build step itself.
# shellcheck disable=SC2016
assert_job_lines docker docker.yml \
  '    name: ${{ github.event.pull_request.draft && '\''docker (draft)'\'' || '\''docker'\'' }}' \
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
for template in rust-ci.yml docker.yml codeql.yml; do
  inputs=$(yaml_check template-inputs "$here/$template")
  [ -n "$inputs" ] || fail "$template passes no action inputs"
  while read -r action key; do
    grep -qxF "$key" \
      <<< "$(yaml_check action-inputs "$here/../$action/action.yml")" \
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
# run does not start the scan), both scan jobs skip draft
# pull requests, and each scan carries its language, build mode,
# query suite, and the security-events write permission the
# upload needs.
# shellcheck disable=SC2016
assert_job_lines changes codeql.yml \
  "    if: github.event_name == 'pull_request' && !github.event.pull_request.draft" \
  '    runs-on: ubuntu-latest' \
  '    timeout-minutes: 5' \
  '    outputs:' \
  '      code: ${{ steps.filter.outputs.code }}' \
  '          persist-credentials: false' \
  '          fetch-depth: 0' \
  '      - id: filter'
assert_no_job_key changes codeql.yml needs
assert_no_job_key changes codeql.yml permissions
# shellcheck disable=SC2016
assert_job_lines analyze-rust codeql.yml \
  '    name: ${{ github.event.pull_request.draft && '\''Analyze (rust, none) (draft)'\'' || '\''Analyze (rust, none)'\'' }}' \
  '    needs: changes' \
  '    if: ${{ !cancelled() && !github.event.pull_request.draft }}' \
  '    runs-on: ubuntu-latest' \
  '    timeout-minutes: 30' \
  '    permissions:' \
  '      security-events: write' \
  '      contents: read' \
  '          persist-credentials: false' \
  '          language: rust' \
  '          build-mode: none' \
  '          queries: security-and-quality'
# shellcheck disable=SC2016
assert_job_lines analyze-actions codeql.yml \
  '    name: ${{ github.event.pull_request.draft && '\''Analyze (actions, none) (draft)'\'' || '\''Analyze (actions, none)'\'' }}' \
  '    if: ${{ !github.event.pull_request.draft }}' \
  '    runs-on: ubuntu-latest' \
  '    timeout-minutes: 30' \
  '    permissions:' \
  '      security-events: write' \
  '      contents: read' \
  '          persist-credentials: false' \
  '          language: actions' \
  '          build-mode: none' \
  '          queries: security-and-quality'
assert_no_job_key analyze-actions codeql.yml needs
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
yaml_check no-job "$here/codeql.yml" gate \
  || fail "codeql template carries a gate job"
yaml_check no-uses "$here/codeql.yml" 'shared-ci-actions/gate' \
  || fail "codeql template pins the gate action"
# Triggers, permissions, and concurrency carry the documented
# shape: push to main and the weekly schedule stay, the pull
# request trigger carries no branch or path filter, the
# top-level permission is contents read, cancellation is
# pull-request and branch pushes, main included, and
# scheduled, tag, and release runs get a per-run group so
# they never cancel, queue behind, or replace another run.
for line in \
    'name: CodeQL' \
    'on:' \
    '  pull_request:' \
    '    types: [opened, synchronize, reopened, ready_for_review]' \
    '  push:' \
    '    branches: [main]' \
    '  schedule:' \
    '    - cron: "0 5 * * 1"' \
    'permissions:' \
    '  contents: read' \
    'concurrency:' \
    '  group: >-' \
    "    \${{ github.workflow }}-\${{ github.ref }}\${{" \
    "    !(github.event_name == 'pull_request' ||" \
    "    (github.event_name == 'push' &&" \
    "    !startsWith(github.ref, 'refs/tags/'))) &&" \
    "    format('-{0}', github.run_id) || '' }}" \
    '  cancel-in-progress: >-' \
    "    \${{ github.event_name == 'pull_request' ||" \
    "    (github.event_name == 'push' &&" \
    "    !startsWith(github.ref, 'refs/tags/')) }}"; do
  grep -qxF "$line" "$here/codeql.yml" \
    || fail "codeql template does not wire: $line"
done
# The query suite is named on both scans and results upload:
# a downgraded suite or a suppressed upload fails here.
test "$(yaml_check with-count "$here/codeql.yml" queries \
  security-and-quality)" = "2" || fail "codeql template query suites"
yaml_check no-with-key "$here/codeql.yml" upload \
  || fail "codeql template sets upload"
assert_pin codeql.yml 'geckonia/shared-ci-actions/paths-filter@<full-commit-sha>' 1 v3.0.0
assert_pin codeql.yml 'geckonia/shared-ci-actions/codeql@<full-commit-sha>' 2 v3.0.0
assert_pin codeql.yml 'actions/checkout@<full-commit-sha>' 3 v7.0.1
echo "templates tests passed"
