#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$tmp/repo/docs" "$tmp/repo/src" "$tmp/repo/.github/workflows"
cd "$tmp/repo"
git init -b main -q
git config user.name Test
git config user.email test@example.invalid
printf 'readme\n' > README.md
printf 'fn main() {}\n' > src/main.rs
git add -A; git commit -q -m base
base=$(git rev-parse HEAD)

classify() {
  GITHUB_OUTPUT="$tmp/out" INPUT_BASE="$base" \
    python3 "$here/paths-filter.py" > "$tmp/log" 2>&1 \
    || { cat "$tmp/log"; fail "classify"; }
  cat "$tmp/out"
}

printf 'more\n' >> README.md
printf 'guide\n' > docs/guide.md
git add -A; git commit -q -m docs
out=$(classify)
printf '%s\n' "$out" | grep -qx 'docs-only=true' || fail "docs diff: $out"
printf '%s\n' "$out" | grep -qx 'code=false' || fail "docs code: $out"
printf '%s\n' "$out" | grep -qx 'changed-count=2' || fail "docs count: $out"

printf 'name: ci\n' > .github/workflows/ci.yml
git add -A; git commit -q -m workflow
out=$(classify)
printf '%s\n' "$out" | grep -qx 'code=true' || fail "workflow is code: $out"

git rm -q .github/workflows/ci.yml
printf 'fn main() { println!("x"); }\n' > src/main.rs
git add -A; git commit -q -m code
out=$(classify)
printf '%s\n' "$out" | grep -qx 'docs-only=false' || fail "code diff: $out"

# A custom pattern set replaces the default set.
: > "$tmp/out"
GITHUB_OUTPUT="$tmp/out" INPUT_BASE="$base" \
  INPUT_IGNORE_PATTERNS='src/**' \
  python3 "$here/paths-filter.py" > /dev/null 2>&1 || fail "custom patterns"
grep -qx 'docs-only=false' "$tmp/out" || fail "custom set keeps README code"

# An all-zero base classifies as code; a missing base fails.
: > "$tmp/out"
GITHUB_OUTPUT="$tmp/out" INPUT_BASE=0000000000000000000000000000000000000000 \
  python3 "$here/paths-filter.py" > /dev/null 2>&1 || fail "zero base"
grep -qx 'code=true' "$tmp/out" || fail "zero base not code"
if INPUT_BASE=missing-ref python3 "$here/paths-filter.py" > /dev/null 2>&1; then
  fail "missing base accepted"
fi
echo "paths-filter tests passed"
