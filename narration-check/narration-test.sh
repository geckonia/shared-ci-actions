#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# Every run below names the inputs it exercises; ambient
# INPUT_* from the caller must not leak into the rest.
unset INPUT_SCAN INPUT_SELF_TEST INPUT_BASE EVENT_BASE_SHA \
  INPUT_PATHS INPUT_ALLOWLIST_FILE INPUT_COMMENT_LENGTH \
  INPUT_COMMENT_MAX_WIDTH INPUT_COMMENT_MAX_LINES \
  INPUT_COMMENT_MAX_WORDS INPUT_COMMENT_WIDTH_EXEMPT_PATHS

# Defaults: scan both, self-test on, and empty base, paths,
# and allowlist, in the standalone action and in lint.
input_default() {
  awk -v input="  $2:" '
    $0 == input { in_input = 1; next }
    in_input && /^  [a-z]/ { exit }
    in_input && /^    default:/ {
      sub(/^    default: ?/, ""); print; exit
    }
  ' "$1"
}
assert_default() {
  local got
  got=$(input_default "$1" "$2")
  test "$got" = "$3" || fail "$1 $2 default is '$got', want '$3'"
}
assert_default "$here/action.yml" base '""'
assert_default "$here/action.yml" scan both
assert_default "$here/action.yml" paths '""'
assert_default "$here/action.yml" allowlist-file '""'
assert_default "$here/action.yml" working-directory .
assert_default "$here/action.yml" self-test '"true"'
assert_default "$here/action.yml" comment-length '"false"'
assert_default "$here/action.yml" comment-max-width '"100"'
assert_default "$here/action.yml" comment-max-lines '"40"'
assert_default "$here/action.yml" comment-max-words '"300"'
assert_default "$here/action.yml" comment-width-exempt-paths src/cli.rs
assert_default "$here/../lint/action.yml" narration-base '""'
assert_default "$here/../lint/action.yml" narration-scan both
assert_default "$here/../lint/action.yml" narration-paths '""'
assert_default "$here/../lint/action.yml" narration-allowlist-file '""'
assert_default "$here/../lint/action.yml" narration-comment-length '"false"'
assert_default "$here/../lint/action.yml" narration-comment-max-width '"100"'
assert_default "$here/../lint/action.yml" narration-comment-max-lines '"40"'
assert_default "$here/../lint/action.yml" narration-comment-max-words '"300"'
assert_default "$here/../lint/action.yml" narration-comment-width-exempt-paths src/cli.rs

# Unset inputs take those defaults in the script: self-test,
# tree scan, and diff scan all run. A stub python3 records
# the checker calls without scanning anything.
mkdir -p "$tmp/bin"
# shellcheck disable=SC2016
printf '%s\n' '#!/usr/bin/env bash' \
  'printf "%s\n" "$*" >> "$PYTHON_LOG"' > "$tmp/bin/python3"
chmod +x "$tmp/bin/python3"
export PYTHON_LOG="$tmp/python.log"
: > "$PYTHON_LOG"
env -u INPUT_SCAN -u INPUT_SELF_TEST -u INPUT_BASE \
  -u EVENT_BASE_SHA -u INPUT_PATHS -u INPUT_ALLOWLIST_FILE \
  -u INPUT_COMMENT_LENGTH -u INPUT_COMMENT_MAX_WIDTH \
  -u INPUT_COMMENT_MAX_LINES -u INPUT_COMMENT_MAX_WORDS \
  -u INPUT_COMMENT_WIDTH_EXEMPT_PATHS \
  PATH="$tmp/bin:$PATH" bash "$here/narration.sh" > /dev/null \
  || fail "narration defaults run"
test "$(wc -l < "$PYTHON_LOG" | tr -d ' ')" = "3" \
  || fail "default checker calls: $(cat "$PYTHON_LOG")"
grep -q 'check-narration-comments\.py --self-test$' "$PYTHON_LOG" \
  || fail "default run skips the self-test"
grep -q 'check-narration-comments\.py --all$' "$PYTHON_LOG" \
  || fail "default run skips the tree scan"
grep -qx '.*check-narration-comments\.py' "$PYTHON_LOG" \
  || fail "default run skips the diff scan"
if grep -q 'check-comment-length\.py' "$PYTHON_LOG"; then
  fail "default run enables comment length"
fi
# Enabled comment length runs its checker in the same scan
# mode, with the caps and exempt paths the inputs name.
: > "$PYTHON_LOG"
INPUT_SCAN=both INPUT_SELF_TEST=true INPUT_BASE=abc123 \
  INPUT_PATHS='src
crates' INPUT_ALLOWLIST_FILE=allow.txt \
  INPUT_COMMENT_LENGTH=true INPUT_COMMENT_MAX_WIDTH=90 \
  INPUT_COMMENT_MAX_LINES=12 INPUT_COMMENT_MAX_WORDS=34 \
  INPUT_COMMENT_WIDTH_EXEMPT_PATHS='src/cli.rs
src/cli_remote.rs' \
  PATH="$tmp/bin:$PATH" bash "$here/narration.sh" > /dev/null \
  || fail "narration comment-length run"
test "$(wc -l < "$PYTHON_LOG" | tr -d ' ')" = "6" \
  || fail "comment-length checker calls: $(cat "$PYTHON_LOG")"
grep -q 'check-comment-length\.py --self-test$' "$PYTHON_LOG" \
  || fail "comment-length run skips the self-test"
# Scope filters reach both checkers exactly; caps and
# exemptions reach only the length checker.
grep -q 'check-narration-comments\.py --all --path=src --path=crates --allowlist-file=allow\.txt$' "$PYTHON_LOG" \
  || fail "narration tree scan scope: $(cat "$PYTHON_LOG")"
grep -q 'check-narration-comments\.py --base=abc123 --path=src --path=crates --allowlist-file=allow\.txt$' "$PYTHON_LOG" \
  || fail "narration diff scan scope: $(cat "$PYTHON_LOG")"
grep -q 'check-comment-length\.py --all --path=src --path=crates --allowlist-file=allow\.txt --max-width=90 --max-lines=12 --max-words=34 --width-exempt-path=src/cli\.rs --width-exempt-path=src/cli_remote\.rs$' "$PYTHON_LOG" \
  || fail "comment-length run skips the tree scan: $(cat "$PYTHON_LOG")"
grep -q 'check-comment-length\.py --base=abc123 --path=src --path=crates --allowlist-file=allow\.txt --max-width=90 --max-lines=12 --max-words=34 --width-exempt-path=src/cli\.rs --width-exempt-path=src/cli_remote\.rs$' "$PYTHON_LOG" \
  || fail "comment-length diff scan scope: $(cat "$PYTHON_LOG")"
# Unset exemptions take the src/cli.rs default; explicitly
# empty exemptions name no exempt path. Empty is not unset.
: > "$PYTHON_LOG"
env -u INPUT_COMMENT_WIDTH_EXEMPT_PATHS \
  INPUT_SCAN=all INPUT_SELF_TEST=false \
  INPUT_COMMENT_LENGTH=true \
  PATH="$tmp/bin:$PATH" bash "$here/narration.sh" > /dev/null \
  || fail "narration unset-exemptions run"
grep -q 'check-comment-length\.py --all --max-width=100 --max-lines=40 --max-words=300 --width-exempt-path=src/cli\.rs$' "$PYTHON_LOG" \
  || fail "unset exemptions lose the default: $(cat "$PYTHON_LOG")"
: > "$PYTHON_LOG"
INPUT_SCAN=all INPUT_SELF_TEST=false \
  INPUT_COMMENT_LENGTH=true INPUT_COMMENT_WIDTH_EXEMPT_PATHS='' \
  PATH="$tmp/bin:$PATH" bash "$here/narration.sh" > /dev/null \
  || fail "narration empty-exemptions run"
grep -q 'check-comment-length\.py --all --max-width=100 --max-lines=40 --max-words=300$' "$PYTHON_LOG" \
  || fail "empty exemptions gain a default: $(cat "$PYTHON_LOG")"
# An enabled diff scan with no base input and no event base
# passes neither --all nor --base to either checker: each
# selects its own default base, and the length checker still
# receives the caps and exemptions.
: > "$PYTHON_LOG"
env -u INPUT_BASE -u EVENT_BASE_SHA \
  INPUT_SCAN=diff INPUT_SELF_TEST=false \
  INPUT_COMMENT_LENGTH=true INPUT_COMMENT_MAX_WIDTH=90 \
  INPUT_COMMENT_MAX_LINES=12 INPUT_COMMENT_MAX_WORDS=34 \
  INPUT_COMMENT_WIDTH_EXEMPT_PATHS='src/help.rs' \
  PATH="$tmp/bin:$PATH" bash "$here/narration.sh" > /dev/null \
  || fail "narration diff no-base run"
test "$(wc -l < "$PYTHON_LOG" | tr -d ' ')" = "2" \
  || fail "diff no-base checker calls: $(cat "$PYTHON_LOG")"
grep -qx '.*check-narration-comments\.py' "$PYTHON_LOG" \
  || fail "diff no-base narration call: $(cat "$PYTHON_LOG")"
grep -q 'check-comment-length\.py --max-width=90 --max-lines=12 --max-words=34 --width-exempt-path=src/help\.rs$' "$PYTHON_LOG" \
  || fail "diff no-base length call: $(cat "$PYTHON_LOG")"
if grep -q -- '--all\|--base=' "$PYTHON_LOG"; then
  fail "diff no-base scan names a base: $(cat "$PYTHON_LOG")"
fi
# A missing length checker is a setup error (exit 2)
# validated before the narration scan starts, so a
# narration finding cannot mask it as a lint failure.
mkdir -p "$tmp/missing/scripts"
cp "$here/narration.sh" "$tmp/missing/narration.sh"
printf '%s\n' 'import pathlib, sys' \
  'pathlib.Path(sys.argv[0]).with_name("ran").write_text("ran")' \
  'sys.exit(1)' > "$tmp/missing/scripts/check-narration-comments.py"
set +e
INPUT_SCAN=all INPUT_SELF_TEST=false INPUT_COMMENT_LENGTH=true \
  bash "$tmp/missing/narration.sh" > /dev/null 2> "$tmp/missing.err"
missing_status=$?
set -e
test "$missing_status" = "2" \
  || fail "missing length checker exits $missing_status, want 2"
grep -q 'comment-length checker not found' "$tmp/missing.err" \
  || fail "missing length checker unnamed: $(cat "$tmp/missing.err")"
test ! -e "$tmp/missing/scripts/ran" \
  || fail "narration scan ran before length checker validation"

# Invalid caps through the wrapper are setup errors
# (exit 2) validated before either scan: the narration
# checker here would report a finding (exit 1), and that
# lint failure must not mask the bad input. The marker
# proves the narration scan never ran.
mkdir -p "$tmp/invalid/scripts"
cp "$here/narration.sh" "$tmp/invalid/narration.sh"
cp "$here/scripts/check-comment-length.py" \
  "$tmp/invalid/scripts/check-comment-length.py"
printf '%s\n' 'import pathlib, sys' \
  'pathlib.Path(sys.argv[0]).with_name("ran").write_text("ran")' \
  'sys.exit(1)' > "$tmp/invalid/scripts/check-narration-comments.py"
for bad_cap in "INPUT_COMMENT_MAX_WIDTH=" \
    "INPUT_COMMENT_MAX_LINES=0" \
    "INPUT_COMMENT_MAX_WORDS=abc" \
    "INPUT_COMMENT_MAX_WIDTH=-1"; do
  rm -f "$tmp/invalid/scripts/ran"
  set +e
  # shellcheck disable=SC2086
  env INPUT_SCAN=all INPUT_SELF_TEST=false \
    INPUT_COMMENT_LENGTH=true $bad_cap \
    bash "$tmp/invalid/narration.sh" \
    > /dev/null 2> "$tmp/invalid.err"
  invalid_status=$?
  set -e
  test "$invalid_status" = "2" \
    || fail "invalid cap $bad_cap exits $invalid_status, want 2"
  grep -q 'invalid comment-max-' "$tmp/invalid.err" \
    || fail "invalid cap $bad_cap unnamed: $(cat "$tmp/invalid.err")"
  test ! -e "$tmp/invalid/scripts/ran" \
    || fail "narration scan ran before cap validation: $bad_cap"
done
# A narration finding does not stop the enabled length
# check: its diagnostics and setup errors still surface,
# and a setup error takes precedence over the finding.
mkdir -p "$tmp/combined/scripts"
cp "$here/narration.sh" "$tmp/combined/narration.sh"
cp "$here/scripts/check-comment-length.py" \
  "$tmp/combined/scripts/check-comment-length.py"
printf '%s\n' 'import sys' \
  'print("narration finding", file=sys.stderr)' \
  'sys.exit(1)' > "$tmp/combined/scripts/check-narration-comments.py"
set +e
INPUT_SCAN=all INPUT_SELF_TEST=true \
  INPUT_COMMENT_LENGTH=true \
  INPUT_COMMENT_WIDTH_EXEMPT_PATHS='../bad.rs' \
  bash "$tmp/combined/narration.sh" \
  > "$tmp/combined.out" 2> "$tmp/combined.err"
combined_status=$?
set -e
test "$combined_status" = "2" \
  || fail "narration finding plus length setup error exits $combined_status, want 2"
grep -q 'narration finding' "$tmp/combined.err" \
  || fail "combined run loses narration diagnostic: $(cat "$tmp/combined.err")"
grep -q 'invalid --width-exempt-path entry: ../bad.rs' \
  "$tmp/combined.err" \
  || fail "combined run loses length setup error: $(cat "$tmp/combined.err")"
# A length finding is likewise preserved beside the
# narration finding, and a clean length scan does not
# clear the narration failure.
printf '%s\n' 'import sys' \
  'print("length finding", file=sys.stderr)' \
  'sys.exit(1)' > "$tmp/combined/scripts/check-comment-length.py"
set +e
INPUT_SCAN=all INPUT_SELF_TEST=false \
  INPUT_COMMENT_LENGTH=true \
  bash "$tmp/combined/narration.sh" \
  > "$tmp/combined.out" 2> "$tmp/combined.err"
combined_status=$?
set -e
test "$combined_status" = "1" \
  || fail "narration plus length findings exit $combined_status, want 1"
grep -q 'narration finding' "$tmp/combined.err" \
  || fail "combined findings lose narration diagnostic: $(cat "$tmp/combined.err")"
grep -q 'length finding' "$tmp/combined.err" \
  || fail "combined findings lose length diagnostic: $(cat "$tmp/combined.err")"
printf '%s\n' 'print("comment length: clean")' \
  > "$tmp/combined/scripts/check-comment-length.py"
set +e
INPUT_SCAN=all INPUT_SELF_TEST=false \
  INPUT_COMMENT_LENGTH=true \
  bash "$tmp/combined/narration.sh" \
  > "$tmp/combined.out" 2> "$tmp/combined.err"
combined_status=$?
set -e
test "$combined_status" = "1" \
  || fail "narration finding plus clean length exits $combined_status, want 1"
grep -q 'narration finding' "$tmp/combined.err" \
  || fail "clean length scan loses narration diagnostic: $(cat "$tmp/combined.err")"
grep -q 'comment length: clean' "$tmp/combined.out" \
  || fail "clean length scan did not run: $(cat "$tmp/combined.out")"
printf '%s\n' 'import sys' \
  'print("narration setup error", file=sys.stderr)' \
  'sys.exit(2)' > "$tmp/combined/scripts/check-narration-comments.py"
printf '%s\n' 'import sys' \
  'print("length finding", file=sys.stderr)' \
  'sys.exit(1)' > "$tmp/combined/scripts/check-comment-length.py"
set +e
INPUT_SCAN=all INPUT_SELF_TEST=false \
  INPUT_COMMENT_LENGTH=true \
  bash "$tmp/combined/narration.sh" \
  > "$tmp/combined.out" 2> "$tmp/combined.err"
combined_status=$?
set -e
test "$combined_status" = "2" \
  || fail "narration setup error plus length finding exits $combined_status, want 2"
grep -q 'narration setup error' "$tmp/combined.err" \
  || fail "reverse combined run loses narration setup error: $(cat "$tmp/combined.err")"
grep -q 'length finding' "$tmp/combined.err" \
  || fail "reverse combined run loses length diagnostic: $(cat "$tmp/combined.err")"
# Signed and zero-padded caps are positive integers and
# reach the length checker as given.
: > "$PYTHON_LOG"
INPUT_SCAN=all INPUT_SELF_TEST=false \
  INPUT_COMMENT_LENGTH=true INPUT_COMMENT_MAX_WIDTH=+90 \
  INPUT_COMMENT_MAX_LINES=012 INPUT_COMMENT_MAX_WORDS=034 \
  PATH="$tmp/bin:$PATH" bash "$here/narration.sh" > /dev/null \
  || fail "signed or zero-padded cap rejected"
grep -q 'check-comment-length\.py --all --max-width=+90 --max-lines=012 --max-words=034 --width-exempt-path=src/cli\.rs$' "$PYTHON_LOG" \
  || fail "signed or zero-padded caps not forwarded: $(cat "$PYTHON_LOG")"
# Caps bind only when length checking is enabled: a bad cap
# with the check off is not the wrapper's error.
: > "$PYTHON_LOG"
INPUT_SCAN=all INPUT_SELF_TEST=false \
  INPUT_COMMENT_LENGTH=false INPUT_COMMENT_MAX_WIDTH='' \
  PATH="$tmp/bin:$PATH" bash "$here/narration.sh" > /dev/null \
  || fail "disabled comment length validates caps"
if grep -q 'check-comment-length\.py' "$PYTHON_LOG"; then
  fail "disabled comment length runs the length checker"
fi
: > "$PYTHON_LOG"
INPUT_SCAN=diff INPUT_SELF_TEST=false INPUT_BASE=abc123 \
  PATH="$tmp/bin:$PATH" bash "$here/narration.sh" > /dev/null \
  || fail "narration diff run"
test "$(wc -l < "$PYTHON_LOG" | tr -d ' ')" = "1" \
  || fail "diff checker calls: $(cat "$PYTHON_LOG")"
grep -q 'check-narration-comments\.py --base=abc123$' "$PYTHON_LOG" \
  || fail "diff run does not pass the base"
: > "$PYTHON_LOG"
INPUT_SCAN=all INPUT_SELF_TEST=false \
  PATH="$tmp/bin:$PATH" bash "$here/narration.sh" > /dev/null \
  || fail "narration all run"
test "$(wc -l < "$PYTHON_LOG" | tr -d ' ')" = "1" \
  || fail "all checker calls: $(cat "$PYTHON_LOG")"
grep -q 'check-narration-comments\.py --all$' "$PYTHON_LOG" \
  || fail "all run does not scan the tree"

# An explicitly empty scan or self-test is a caller typo, not
# the default: the actions forward the raw input value.
for bad in "INPUT_SCAN=" "INPUT_SCAN=bogus" "INPUT_SELF_TEST=" \
    "INPUT_SELF_TEST=yes" "INPUT_COMMENT_LENGTH=" \
    "INPUT_COMMENT_LENGTH=yes"; do
  # shellcheck disable=SC2086
  if env $bad bash "$here/narration.sh" > /dev/null 2>&1; then
    fail "accepted: $bad"
  fi
done
# The standalone step receives every input through the
# environment: a deleted env line silently takes the script
# default, so a caller scan or path scope stops applying.
action="$here/action.yml"
# shellcheck disable=SC2016
for line in \
    '      shell: bash' \
    '      working-directory: ${{ inputs.working-directory }}' \
    '        INPUT_BASE: ${{ inputs.base }}' \
    '        INPUT_SCAN: ${{ inputs.scan }}' \
    '        INPUT_PATHS: ${{ inputs.paths }}' \
    '        INPUT_ALLOWLIST_FILE: ${{ inputs.allowlist-file }}' \
    '        INPUT_SELF_TEST: ${{ inputs.self-test }}' \
    '        INPUT_COMMENT_LENGTH: ${{ inputs.comment-length }}' \
    '        INPUT_COMMENT_MAX_WIDTH: ${{ inputs.comment-max-width }}' \
    '        INPUT_COMMENT_MAX_LINES: ${{ inputs.comment-max-lines }}' \
    '        INPUT_COMMENT_MAX_WORDS: ${{ inputs.comment-max-words }}' \
    '        INPUT_COMMENT_WIDTH_EXEMPT_PATHS: ${{ inputs.comment-width-exempt-paths }}' \
    '        EVENT_BASE_SHA: ${{ github.event.pull_request.base.sha || github.event.before }}' \
    '        ACTION_PATH: ${{ github.action_path }}' \
    '        bash "$action_path/narration.sh"'; do
  grep -qxF "$line" "$action" || fail "action does not wire: $line"
done

echo "narration tests passed"
