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
for template in rust-ci.yml docker.yml; do
  if grep -Eq '^    paths(-ignore)?[[:space:]]*:' "$here/$template"; then
    fail "$template trigger is paths-filtered"
  fi
done
# Every shared-ci pin in a template names the same release: the
# template pins one release SHA for every action.
for template in rust-ci.yml docker.yml; do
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
echo "templates tests passed"
