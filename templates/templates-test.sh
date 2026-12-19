#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fail() { echo "FAIL: $*" >&2; exit 1; }

# Every rust leg restores the cache and only main saves it.
test "$(grep -c 'cache: "true"' "$here/rust-ci.yml")" = "4" \
  || fail "rust template legs do not all set cache"
test "$(grep -c 'cache-save-if-main: "true"' "$here/rust-ci.yml")" = "4" \
  || fail "rust template legs do not all set cache-save-if-main"
# A source change that breaks the image build builds on the
# pull request: no paths filter on the docker template trigger.
if grep -q '^    paths:' "$here/docker.yml"; then
  fail "docker template pull_request trigger is paths-filtered"
fi
# Every shared-ci pin in a template names the same release: the
# template pins one release SHA for every action.
for template in rust-ci.yml docker.yml; do
  versions=$(grep -o 'shared-ci-actions/[^@]*@<full-commit-sha> # v[0-9.]*' \
    "$here/$template" | grep -o 'v[0-9.]*$' | sort -u)
  test "$versions" = "v3.0.0" \
    || fail "$template pin versions are not one v3.0.0: $versions"
done
echo "templates tests passed"
