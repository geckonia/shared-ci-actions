#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$tmp/repo/docs" "$tmp/repo/crate/docs" "$tmp/repo/src" \
  "$tmp/repo/.github/workflows"
cd "$tmp/repo"
git init -b main -q
git config user.name Test
git config user.email test@example.invalid
printf 'readme\n' > README.md
printf 'fn main() {}\n' > src/main.rs
git add -A; git commit -q -m base
base=$(git rev-parse HEAD)

classify() {
  # Truncate first: the classifier appends to GITHUB_OUTPUT, so
  # a stale line from the previous case must not pass this one.
  : > "$tmp/out"
  GITHUB_OUTPUT="$tmp/out" INPUT_BASE="$base" \
    python3 "$here/paths-filter.py" > "$tmp/log" 2>&1 \
    || { cat "$tmp/log"; fail "classify"; }
  cat "$tmp/out"
}

printf 'more\n' >> README.md
printf 'guide\n' > docs/guide.md
printf 'guide\n' > crate/docs/guide.md
git add -A; git commit -q -m docs
out=$(classify)
grep -qx 'docs-only=true' <<< "$out" || fail "docs diff: $out"
grep -qx 'code=false' <<< "$out" || fail "docs code: $out"
grep -qx 'changed-count=3' <<< "$out" || fail "docs count: $out"

# A custom pattern set replaces the default set. The diff
# above is docs-only under the defaults, so ignoring the
# override fails here instead of passing on the code diff.
: > "$tmp/out"
GITHUB_OUTPUT="$tmp/out" INPUT_BASE="$base" \
  INPUT_IGNORE_PATTERNS='src/**' \
  python3 "$here/paths-filter.py" > /dev/null 2>&1 || fail "custom patterns"
grep -qx 'docs-only=false' "$tmp/out" || fail "custom set keeps docs code"
grep -qx 'code=true' "$tmp/out" || fail "custom set code"
# A recursive custom pattern covers root and nested docs.
: > "$tmp/out"
GITHUB_OUTPUT="$tmp/out" INPUT_BASE="$base" \
  INPUT_IGNORE_PATTERNS="$(printf '**/docs/**\n*.md')" \
  python3 "$here/paths-filter.py" > /dev/null 2>&1 \
  || fail "recursive custom patterns"
grep -qx 'docs-only=true' "$tmp/out" \
  || fail "recursive pattern misses nested docs: $(cat "$tmp/out")"

printf 'name: ci\n' > .github/workflows/ci.yml
git add -A; git commit -q -m workflow
out=$(classify)
grep -qx 'code=true' <<< "$out" || fail "workflow is code: $out"

git rm -q .github/workflows/ci.yml
printf 'fn main() { println!("x"); }\n' > src/main.rs
git add -A; git commit -q -m code
out=$(classify)
grep -qx 'docs-only=false' <<< "$out" || fail "code diff: $out"

# A segment merely containing the name is not a docs
# directory: mydocs and docs2 classify as code.
mkdir -p crate/mydocs crate/docs2
printf 'data\n' > crate/mydocs/data.txt
printf 'data\n' > crate/docs2/data.txt
git add -A; git commit -q -m not-docs
: > "$tmp/out"
GITHUB_OUTPUT="$tmp/out" INPUT_BASE='HEAD~1' \
  python3 "$here/paths-filter.py" > /dev/null 2>&1 || fail "not-docs classify"
grep -qx 'code=true' "$tmp/out" \
  || fail "mydocs/docs2 not code: $(cat "$tmp/out")"

# A directory name never classifies: a nested Rust module
# under src/docs and an unlisted file type under docs are
# code, so the gated job runs instead of skipping a source
# change behind the gate.
mkdir -p src/docs
printf 'pub fn value() -> u8 { 2 }\n' > src/docs/mod.rs
git add -A; git commit -q -m nested-docs-module
: > "$tmp/out"
GITHUB_OUTPUT="$tmp/out" INPUT_BASE='HEAD~1' \
  python3 "$here/paths-filter.py" > /dev/null 2>&1 \
  || fail "nested docs module classify"
grep -qx 'code=true' "$tmp/out" \
  || fail "src/docs/mod.rs not code: $(cat "$tmp/out")"
grep -qx 'docs-only=false' "$tmp/out" \
  || fail "src/docs/mod.rs docs-only: $(cat "$tmp/out")"
printf 'guide\n' > crate/docs/guide.txt
git add -A; git commit -q -m docs-txt
: > "$tmp/out"
GITHUB_OUTPUT="$tmp/out" INPUT_BASE='HEAD~1' \
  python3 "$here/paths-filter.py" > /dev/null 2>&1 \
  || fail "docs txt classify"
grep -qx 'code=true' "$tmp/out" \
  || fail "crate/docs/guide.txt not code: $(cat "$tmp/out")"

# Issue templates classify by type in their directory: an
# issue form is documentation, a source file there is code.
mkdir -p .github/ISSUE_TEMPLATE
printf 'name: bug\n' > .github/ISSUE_TEMPLATE/bug.yml
git add -A; git commit -q -m issue-form
: > "$tmp/out"
GITHUB_OUTPUT="$tmp/out" INPUT_BASE='HEAD~1' \
  python3 "$here/paths-filter.py" > /dev/null 2>&1 \
  || fail "issue form classify"
grep -qx 'docs-only=true' "$tmp/out" \
  || fail "issue form not docs: $(cat "$tmp/out")"
printf 'fn evil() {}\n' > .github/ISSUE_TEMPLATE/evil.rs
git add -A; git commit -q -m issue-template-source
: > "$tmp/out"
GITHUB_OUTPUT="$tmp/out" INPUT_BASE='HEAD~1' \
  python3 "$here/paths-filter.py" > /dev/null 2>&1 \
  || fail "issue template source classify"
grep -qx 'code=true' "$tmp/out" \
  || fail "ISSUE_TEMPLATE/evil.rs not code: $(cat "$tmp/out")"

# License and notice names classify only in known forms.
# Each prefixed source file commits alone, so one family
# reverting to a prefix pattern cannot hide behind another
# file in the same diff; a named license is documentation.
printf 'pub fn value() -> u8 { 3 }\n' > src/LICENSE-foo.rs
git add -A; git commit -q -m prefixed-license-source
: > "$tmp/out"
GITHUB_OUTPUT="$tmp/out" INPUT_BASE='HEAD~1' \
  python3 "$here/paths-filter.py" > /dev/null 2>&1 \
  || fail "prefixed license source classify"
grep -qx 'code=true' "$tmp/out" \
  || fail "src/LICENSE-foo.rs not code: $(cat "$tmp/out")"
printf 'x = 1\n' > src/NOTICE-handler.py
git add -A; git commit -q -m prefixed-notice-source
: > "$tmp/out"
GITHUB_OUTPUT="$tmp/out" INPUT_BASE='HEAD~1' \
  python3 "$here/paths-filter.py" > /dev/null 2>&1 \
  || fail "prefixed notice source classify"
grep -qx 'code=true' "$tmp/out" \
  || fail "src/NOTICE-handler.py not code: $(cat "$tmp/out")"
printf 'pub fn value() -> u8 { 4 }\n' > src/COPYING-helper.rs
git add -A; git commit -q -m prefixed-copying-source
: > "$tmp/out"
GITHUB_OUTPUT="$tmp/out" INPUT_BASE='HEAD~1' \
  python3 "$here/paths-filter.py" > /dev/null 2>&1 \
  || fail "prefixed copying source classify"
grep -qx 'code=true' "$tmp/out" \
  || fail "src/COPYING-helper.rs not code: $(cat "$tmp/out")"
printf 'license text\n' > LICENSE-MIT
git add -A; git commit -q -m license-mit
: > "$tmp/out"
GITHUB_OUTPUT="$tmp/out" INPUT_BASE='HEAD~1' \
  python3 "$here/paths-filter.py" > /dev/null 2>&1 \
  || fail "license classify"
grep -qx 'docs-only=true' "$tmp/out" \
  || fail "LICENSE-MIT not docs: $(cat "$tmp/out")"

# An all-zero base classifies as code; a missing base fails.
: > "$tmp/out"
GITHUB_OUTPUT="$tmp/out" INPUT_BASE=0000000000000000000000000000000000000000 \
  python3 "$here/paths-filter.py" > /dev/null 2>&1 || fail "zero base"
grep -qx 'code=true' "$tmp/out" || fail "zero base not code"
if INPUT_BASE=missing-ref python3 "$here/paths-filter.py" > /dev/null 2>&1; then
  fail "missing base accepted"
fi

# An empty diff classifies as code: all() of no files must not
# skip every heavy job.
: > "$tmp/out"
GITHUB_OUTPUT="$tmp/out" INPUT_BASE="$(git rev-parse HEAD)" \
  python3 "$here/paths-filter.py" > /dev/null 2>&1 || fail "empty diff"
grep -qx 'code=true' "$tmp/out" || fail "empty diff not code: $(cat "$tmp/out")"
grep -qx 'docs-only=false' "$tmp/out" || fail "empty diff docs-only"
grep -qx 'changed-count=0' "$tmp/out" || fail "empty diff count"

# Both sides of a rename or copy classify: renaming or copying a
# code file to a documentation name is code, renaming docs to
# docs stays docs-only.
mkdir -p "$tmp/repo2/src"
cd "$tmp/repo2"
git init -b main -q
git config user.name Test
git config user.email test@example.invalid
printf 'fn main() {}\n' > src/main.rs
printf 'guide\n' > guide.md
git add -A; git commit -q -m base
git mv src/main.rs notes.md
git commit -q -m rename-code-to-docs
: > "$tmp/out"
GITHUB_OUTPUT="$tmp/out" INPUT_BASE='HEAD~1' \
  python3 "$here/paths-filter.py" > /dev/null 2>&1 || fail "rename classify"
grep -qx 'code=true' "$tmp/out" || fail "code-to-docs rename not code: $(cat "$tmp/out")"
git mv guide.md handbook.md
git commit -q -m rename-docs-to-docs
: > "$tmp/out"
GITHUB_OUTPUT="$tmp/out" INPUT_BASE='HEAD~1' \
  python3 "$here/paths-filter.py" > /dev/null 2>&1 || fail "docs rename classify"
grep -qx 'docs-only=true' "$tmp/out" || fail "docs-to-docs rename not docs: $(cat "$tmp/out")"
printf 'fn lib() {}\n' > src/lib.rs
git add -A; git commit -q -m add-code
cp src/lib.rs copied.md
git add -A; git commit -q -m copy-code-to-docs
: > "$tmp/out"
GITHUB_OUTPUT="$tmp/out" INPUT_BASE='HEAD~1' \
  python3 "$here/paths-filter.py" > /dev/null 2>&1 || fail "copy classify"
grep -qx 'code=true' "$tmp/out" || fail "code-to-docs copy not code: $(cat "$tmp/out")"

# An option-like base fails and writes nothing.
if INPUT_BASE="--output=$tmp/pwn" python3 "$here/paths-filter.py" > /dev/null 2>&1; then
  fail "option-like base accepted"
fi
[ ! -e "$tmp/pwn" ] || fail "option-like base wrote $tmp/pwn"
[ ! -e "$tmp/pwn...HEAD" ] || fail "option-like base wrote $tmp/pwn...HEAD"

# Input defaults, output values, and step wiring are asserted
# where they sit: a widened ignore default or a flipped code
# output skips every heavy job behind the gate, and the
# classifier tests above drive the script, not the action.
action="$here/action.yml"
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
assert_default base '""'
assert_default ignore-patterns '""'
assert_default working-directory .
# shellcheck disable=SC2016
for line in \
    '    value: ${{ steps.filter.outputs.docs-only }}' \
    '    value: ${{ steps.filter.outputs.code }}' \
    '    value: ${{ steps.filter.outputs.changed-count }}' \
    '      id: filter' \
    '      working-directory: ${{ inputs.working-directory }}' \
    '        INPUT_BASE: ${{ inputs.base }}' \
    '        INPUT_IGNORE_PATTERNS: ${{ inputs.ignore-patterns }}' \
    '        EVENT_BASE_SHA: ${{ github.event.pull_request.base.sha || github.event.before }}' \
    '        ACTION_PATH: ${{ github.action_path }}' \
    '        python3 "$action_path/paths-filter.py"'; do
  grep -qxF "$line" "$action" || fail "action does not wire: $line"
done

# A mixed diff is code: one documentation file does not carry a
# source change past the gate, and an unlisted extension is
# code, never documentation by default.
printf 'more\n' >> handbook.md
printf 'fn other() {}\n' > src/other.rs
git add -A; git commit -q -m mixed
: > "$tmp/out"
GITHUB_OUTPUT="$tmp/out" INPUT_BASE='HEAD~1' \
  python3 "$here/paths-filter.py" > /dev/null 2>&1 \
  || fail "mixed classify"
out=$(cat "$tmp/out")
grep -qx 'docs-only=false' <<< "$out" || fail "mixed diff: $out"
grep -qx 'code=true' <<< "$out" || fail "mixed code: $out"
printf 'data\n' > notes.xyz
git add -A; git commit -q -m unknown
: > "$tmp/out"
GITHUB_OUTPUT="$tmp/out" INPUT_BASE='HEAD~1' \
  python3 "$here/paths-filter.py" > /dev/null 2>&1 \
  || fail "unknown classify"
grep -qx 'code=true' "$tmp/out" \
  || fail "unknown path not code: $(cat "$tmp/out")"

echo "paths-filter tests passed"
