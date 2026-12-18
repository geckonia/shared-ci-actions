#!/usr/bin/env bash
# Tests for lockfile-crates.awk, the crate-list parser the
# lockfile-refresh workflow feeds from the Cargo.lock diff.
# Run: bash lockfile-crates/lockfile-crates-test.sh
# (also run in the `test` job in .github/workflows/ci.yml).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AWK_FILE="${SCRIPT_DIR}/lockfile-crates.awk"
SCRIPT_FILE="${SCRIPT_DIR}/lockfile-crates.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

failures=0
check() {
  local name="$1" input="$2" expected="$3"
  local expected_file="${TMP}/expected.out" actual_file="${TMP}/actual.out"
  # Compare via files, not strings: command substitution strips
  # trailing newlines, so a stray blank line in the parser output
  # would compare equal and hide.
  if [ -n "${expected}" ]; then printf '%s\n' "${expected}" > "${expected_file}"; else : > "${expected_file}"; fi
  # Guard the awk run: with `set -e` an awk failure (missing file,
  # syntax error) would abort the whole suite instead of failing
  # just this fixture.
  # awk stderr stays visible: a failed run must show why instead of
  # only the AWK_FAILED marker.
  if ! awk -f "${AWK_FILE}" "${input}" > "${actual_file}" 2>"${TMP}/awk.err"; then
    echo "awk failed for ${name}:" >&2
    cat "${TMP}/awk.err" >&2
    printf '%s\n' "AWK_FAILED" > "${actual_file}"
  fi
  if ! diff "${expected_file}" "${actual_file}" >/dev/null; then
    echo "FAIL: ${name}" >&2
    diff "${expected_file}" "${actual_file}" >&2 || true
    failures=1
  else
    echo "ok: ${name}"
  fi
}

# Version bump on one package, unchanged package next to it.
cat > "${TMP}/bump.diff" <<'EOF'
diff --git a/Cargo.lock b/Cargo.lock
--- a/Cargo.lock
+++ b/Cargo.lock
@@ -500,7 +500,7 @@
 [[package]]
 name = "foo"
-version = "1.0.0"
+version = "1.1.0"
 source = "registry+https://github.com/rust-lang/crates.io-index"
 checksum = "aaa"
 
 [[package]]
 name = "bar"
 version = "2.0.0"
 source = "registry+https://github.com/rust-lang/crates.io-index"
 checksum = "bbb"
EOF
check "version bump" "${TMP}/bump.diff" "- foo 1.0.0 -> 1.1.0"

# Two packages bumped in one diff: both lines, in order.
cat > "${TMP}/multi.diff" <<'EOF'
diff --git a/Cargo.lock b/Cargo.lock
--- a/Cargo.lock
+++ b/Cargo.lock
@@ -500,7 +500,7 @@
 [[package]]
 name = "foo"
-version = "1.0.0"
+version = "1.1.0"
 source = "registry+https://github.com/rust-lang/crates.io-index"
 checksum = "aaa"
 
 [[package]]
 name = "bar"
-version = "2.0.0"
+version = "2.1.0"
 source = "registry+https://github.com/rust-lang/crates.io-index"
 checksum = "bbb"
EOF
check "two packages bumped" "${TMP}/multi.diff" "- foo 1.0.0 -> 1.1.0
- bar 2.0.0 -> 2.1.0"

# Package added.
cat > "${TMP}/added.diff" <<'EOF'
diff --git a/Cargo.lock b/Cargo.lock
--- a/Cargo.lock
+++ b/Cargo.lock
@@ -600,0 +601,5 @@
+[[package]]
+name = "bar"
+version = "2.0.0"
+source = "registry+https://github.com/rust-lang/crates.io-index"
+checksum = "bbb"
EOF
check "package added" "${TMP}/added.diff" "- bar 2.0.0 (new)"

# Package dropped.
cat > "${TMP}/removed.diff" <<'EOF'
diff --git a/Cargo.lock b/Cargo.lock
--- a/Cargo.lock
+++ b/Cargo.lock
@@ -600,5 +600,0 @@
-[[package]]
-name = "baz"
-version = "3.0.0"
-source = "registry+https://github.com/rust-lang/crates.io-index"
-checksum = "ccc"
EOF
check "package removed" "${TMP}/removed.diff" "- baz 3.0.0 (removed)"

# Regression: a top-level `version = N` change (the lockfile format
# version, outside any [[package]] block) must not bleed into the
# next package as a bogus line: flush() must clear old/new on an
# empty name, or this fixture emits a spurious "- qux 3 -> 4" line
# before the real foo line.
cat > "${TMP}/stale.diff" <<'EOF'
diff --git a/Cargo.lock b/Cargo.lock
--- a/Cargo.lock
+++ b/Cargo.lock
@@ -1,3 +1,3 @@
-version = 3
+version = 4
 
 [[package]]
 name = "qux"
 version = "0.5.0"
 source = "registry+https://github.com/rust-lang/crates.io-index"
 checksum = "abc"
 
 [[package]]
 name = "foo"
-version = "1.0.0"
+version = "1.1.0"
 source = "registry+https://github.com/rust-lang/crates.io-index"
 checksum = "def"
EOF
check "top-level version change does not bleed" "${TMP}/stale.diff" "- foo 1.0.0 -> 1.1.0"

# A diff that changes no package: no output at all. (A hunk touching
# only the lockfile format version and context lines.)
cat > "${TMP}/empty.diff" <<'EOF'
diff --git a/Cargo.lock b/Cargo.lock
--- a/Cargo.lock
+++ b/Cargo.lock
@@ -1,3 +1,3 @@
-version = 3
+version = 4
 
 [[package]]
 name = "qux"
 version = "0.5.0"
 source = "registry+https://github.com/rust-lang/crates.io-index"
 checksum = "abc"
EOF
check "no package change" "${TMP}/empty.diff" ""

# Only a checksum changes inside a package block: the package
# reports as changed, so a lockfile change lists a line.
cat > "${TMP}/checksum.diff" <<'EOF'
diff --git a/Cargo.lock b/Cargo.lock
--- a/Cargo.lock
+++ b/Cargo.lock
@@ -500,7 +500,7 @@
 [[package]]
 name = "foo"
 version = "1.0.0"
 source = "registry+https://github.com/rust-lang/crates.io-index"
-checksum = "aaa"
+checksum = "bbb"
EOF
check "checksum-only change" "${TMP}/checksum.diff" "- foo 1.0.0 (changed)"

# A package removed and another added in the same place diffs as
# one block with a changed name line. Equal versions: the swap
# reports the removal and the addition.
cat > "${TMP}/swap-same.diff" <<'EOF'
diff --git a/Cargo.lock b/Cargo.lock
--- a/Cargo.lock
+++ b/Cargo.lock
@@ -3,12 +3,12 @@ name = "aaa"
 version = "1.0.0"
 
 [[package]]
-name = "ppp"
+name = "rrr"
 version = "1.0.0"
 
 [[package]]
 name = "zzz"
 version = "1.0.0"
EOF
check "adjacent swap, equal versions" "${TMP}/swap-same.diff" "- ppp 1.0.0 (removed)
- rrr 1.0.0 (new)"

# The same swap with different versions reports the removal and
# the addition, not a version bump of the new name.
cat > "${TMP}/swap-diff.diff" <<'EOF'
diff --git a/Cargo.lock b/Cargo.lock
--- a/Cargo.lock
+++ b/Cargo.lock
@@ -3,12 +3,12 @@ name = "aaa"
 version = "1.0.0"
 
 [[package]]
-name = "sss"
-version = "1.0.0"
+name = "ttt"
+version = "2.0.0"
 
 [[package]]
 name = "zzz"
 version = "1.0.0"
EOF
check "adjacent swap, different versions" "${TMP}/swap-diff.diff" "- sss 1.0.0 (removed)
- ttt 2.0.0 (new)"

# Only a source or a dependencies entry changes: the package
# reports as changed at its unchanged version.
cat > "${TMP}/source.diff" <<'EOF'
diff --git a/Cargo.lock b/Cargo.lock
--- a/Cargo.lock
+++ b/Cargo.lock
@@ -500,7 +500,7 @@
 [[package]]
 name = "foo"
 version = "1.0.0"
-source = "registry+https://github.com/rust-lang/crates.io-index"
+source = "git+https://example.invalid/foo#abc"
 checksum = "aaa"
EOF
check "source-only change" "${TMP}/source.diff" "- foo 1.0.0 (changed)"

cat > "${TMP}/deps.diff" <<'EOF'
diff --git a/Cargo.lock b/Cargo.lock
--- a/Cargo.lock
+++ b/Cargo.lock
@@ -500,7 +500,7 @@
 [[package]]
 name = "foo"
 version = "1.0.0"
 dependencies = [
- "bar",
+ "baz",
 ]
EOF
check "dependencies-only change" "${TMP}/deps.diff" "- foo 1.0.0 (changed)"

# A checksum change in the top-level metadata names no package.
cat > "${TMP}/metadata.diff" <<'EOF'
diff --git a/Cargo.lock b/Cargo.lock
--- a/Cargo.lock
+++ b/Cargo.lock
@@ -900,3 +900,3 @@
 [metadata]
-"checksum foo 1.0.0 (registry+https://github.com/rust-lang/crates.io-index)" = "aaa"
+"checksum foo 1.0.0 (registry+https://github.com/rust-lang/crates.io-index)" = "bbb"
EOF
check "metadata checksum change" "${TMP}/metadata.diff" ""

# A CRLF lockfile diff parses to clean lines with no carriage
# returns or stray quotes.
printf '%s\r\n' \
  'diff --git a/Cargo.lock b/Cargo.lock' \
  '@@ -1,5 +1,5 @@' \
  ' [[package]]' \
  ' name = "foo"' \
  '-version = "1.0.0"' \
  '+version = "1.1.0"' \
  ' [[package]]' \
  ' name = "bar"' \
  ' version = "2.0.0"' \
  > "${TMP}/crlf.diff"
check "CRLF lockfile" "${TMP}/crlf.diff" "- foo 1.0.0 -> 1.1.0"

# An added blank line between blocks changes no package.
cat > "${TMP}/blank.diff" <<'EOF'
diff --git a/Cargo.lock b/Cargo.lock
--- a/Cargo.lock
+++ b/Cargo.lock
@@ -500,7 +500,8 @@
 [[package]]
 name = "foo"
 version = "1.0.0"
 checksum = "aaa"
+
 [[package]]
 name = "bar"
 version = "2.0.0"
EOF
check "added blank line" "${TMP}/blank.diff" ""

# Script-level checks against real repositories.
make_lock_repo() {
  local repo="$1"
  mkdir -p "$repo"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.name Test
  git -C "$repo" config user.email test@example.invalid
}

script_fail() {
  echo "FAIL: $1" >&2
  failures=1
}

# Adjacent swaps through the script and a real git diff.
repo="${TMP}/repo-swap"
make_lock_repo "$repo"
printf '%s\n' '[[package]]' 'name = "aaa"' 'version = "1.0.0"' '' \
  '[[package]]' 'name = "ppp"' 'version = "1.0.0"' '' \
  '[[package]]' 'name = "sss"' 'version = "1.0.0"' '' \
  '[[package]]' 'name = "zzz"' 'version = "1.0.0"' > "$repo/Cargo.lock"
git -C "$repo" add -A
git -C "$repo" commit -q -m base
base=$(git -C "$repo" rev-parse HEAD)
printf '%s\n' '[[package]]' 'name = "aaa"' 'version = "1.0.0"' '' \
  '[[package]]' 'name = "rrr"' 'version = "1.0.0"' '' \
  '[[package]]' 'name = "ttt"' 'version = "2.0.0"' '' \
  '[[package]]' 'name = "zzz"' 'version = "1.0.0"' > "$repo/Cargo.lock"
git -C "$repo" commit -q -am swap
# A color-always git config decorates no diff the script parses.
git -C "$repo" config color.ui always
git -C "$repo" config color.diff always
if (cd "$repo" && INPUT_BASE="$base" INPUT_OUTPUT=updated.txt \
    bash "$SCRIPT_FILE"); then
  printf '%s\n' '- ppp 1.0.0 (removed)' '- rrr 1.0.0 (new)' \
    '- sss 1.0.0 (removed)' '- ttt 2.0.0 (new)' > "${TMP}/expected.out"
  diff "${TMP}/expected.out" "$repo/updated.txt" > /dev/null \
    || script_fail "script swap output: $(cat "$repo/updated.txt")"
else
  script_fail "script swap run failed"
fi

# A base naming an option, a base resolving to nothing, and an
# output naming the lockfile all fail.
for spec in "INPUT_BASE=--output=/tmp/x" "INPUT_BASE=missing-ref" \
    "INPUT_BASE=$base INPUT_OUTPUT=Cargo.lock" "INPUT_BASE=" \
    "INPUT_BASE=$base INPUT_OUTPUT="; do
  # The unquoted expansion splits the NAME=value list for env.
  # shellcheck disable=SC2086
  if (cd "$repo" && env $spec bash "$SCRIPT_FILE") > /dev/null 2>&1; then
    script_fail "script accepted: $spec"
  fi
done

# An output naming the lockfile through a symlinked parent, a
# dot-segment parent, or a symlink to the lockfile itself fails,
# and the lockfile survives.
ln -s . "$repo/link"
mkdir -p "$repo/sub"
ln -s Cargo.lock "$repo/lock-link"
for output in link/Cargo.lock sub/../Cargo.lock ./Cargo.lock \
    lock-link; do
  if (cd "$repo" && INPUT_BASE="$base" INPUT_OUTPUT="$output" \
      bash "$SCRIPT_FILE") > /dev/null 2>&1; then
    script_fail "output over the lockfile accepted: $output"
  fi
  grep -qx 'name = "zzz"' "$repo/Cargo.lock" \
    || script_fail "lockfile overwritten through: $output"
done

# No Cargo.lock at the base or HEAD fails instead of writing an
# empty list.
repo="${TMP}/repo-nolock"
make_lock_repo "$repo"
printf 'x\n' > "$repo/README.md"
git -C "$repo" add -A
git -C "$repo" commit -q -m base
base=$(git -C "$repo" rev-parse HEAD)
printf 'y\n' > "$repo/README.md"
git -C "$repo" commit -q -am change
if (cd "$repo" && INPUT_BASE="$base" INPUT_OUTPUT=updated.txt \
    bash "$SCRIPT_FILE") > /dev/null 2>&1; then
  script_fail "missing Cargo.lock accepted"
fi

# A lockfile added after the base lists every package as new; a
# lockfile deleted after the base lists every package as removed.
repo="${TMP}/repo-added"
make_lock_repo "$repo"
printf 'x\n' > "$repo/README.md"
git -C "$repo" add -A
git -C "$repo" commit -q -m base
base=$(git -C "$repo" rev-parse HEAD)
printf '%s\n' '[[package]]' 'name = "aaa"' 'version = "1.0.0"' \
  > "$repo/Cargo.lock"
git -C "$repo" add -A
git -C "$repo" commit -q -m lock
if (cd "$repo" && INPUT_BASE="$base" INPUT_OUTPUT=updated.txt \
    bash "$SCRIPT_FILE"); then
  grep -qx -- '- aaa 1.0.0 (new)' "$repo/updated.txt" \
    || script_fail "added lockfile output: $(cat "$repo/updated.txt")"
else
  script_fail "added lockfile run failed"
fi
git -C "$repo" rm -q Cargo.lock
git -C "$repo" commit -q -m unlock
if (cd "$repo" && INPUT_BASE=HEAD~1 INPUT_OUTPUT=updated.txt \
    bash "$SCRIPT_FILE"); then
  grep -qx -- '- aaa 1.0.0 (removed)' "$repo/updated.txt" \
    || script_fail "deleted lockfile output: $(cat "$repo/updated.txt")"
else
  script_fail "deleted lockfile run failed"
fi

# A dash-named output is a path, not an option.
repo="${TMP}/repo-added"
if (cd "$repo" && INPUT_BASE=HEAD~1 INPUT_OUTPUT=-updated.txt \
    bash "$SCRIPT_FILE"); then
  [ -f "$repo/-updated.txt" ] \
    || script_fail "dash output not written"
else
  script_fail "dash output rejected"
fi

if [ "${failures}" -ne 0 ]; then
  echo "lockfile-crates tests failed" >&2
  exit 1
fi
echo "all lockfile-crates tests passed"
