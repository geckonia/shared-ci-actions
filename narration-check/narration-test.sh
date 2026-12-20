#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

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
assert_default "$here/../lint/action.yml" narration-base '""'
assert_default "$here/../lint/action.yml" narration-scan both
assert_default "$here/../lint/action.yml" narration-paths '""'
assert_default "$here/../lint/action.yml" narration-allowlist-file '""'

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
  PATH="$tmp/bin:$PATH" bash "$here/narration.sh" > /dev/null \
  || fail "narration defaults run"
test "$(wc -l < "$PYTHON_LOG" | tr -d ' ')" = "3" \
  || fail "default checker calls: $(cat "$PYTHON_LOG")"
grep -q 'check-narration-comments.py --self-test$' "$PYTHON_LOG" \
  || fail "default run skips the self-test"
grep -q 'check-narration-comments.py --all$' "$PYTHON_LOG" \
  || fail "default run skips the tree scan"
grep -qx '.*check-narration-comments.py' "$PYTHON_LOG" \
  || fail "default run skips the diff scan"
: > "$PYTHON_LOG"
INPUT_SCAN=diff INPUT_SELF_TEST=false INPUT_BASE=abc123 \
  PATH="$tmp/bin:$PATH" bash "$here/narration.sh" > /dev/null \
  || fail "narration diff run"
test "$(wc -l < "$PYTHON_LOG" | tr -d ' ')" = "1" \
  || fail "diff checker calls: $(cat "$PYTHON_LOG")"
grep -q 'check-narration-comments.py --base=abc123$' "$PYTHON_LOG" \
  || fail "diff run does not pass the base"
: > "$PYTHON_LOG"
INPUT_SCAN=all INPUT_SELF_TEST=false \
  PATH="$tmp/bin:$PATH" bash "$here/narration.sh" > /dev/null \
  || fail "narration all run"
test "$(wc -l < "$PYTHON_LOG" | tr -d ' ')" = "1" \
  || fail "all checker calls: $(cat "$PYTHON_LOG")"
grep -q 'check-narration-comments.py --all$' "$PYTHON_LOG" \
  || fail "all run does not scan the tree"

# An explicitly empty scan or self-test is a caller typo, not
# the default: the actions forward the raw input value.
for bad in "INPUT_SCAN=" "INPUT_SCAN=bogus" "INPUT_SELF_TEST=" \
    "INPUT_SELF_TEST=yes"; do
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
    '        EVENT_BASE_SHA: ${{ github.event.pull_request.base.sha || github.event.before }}' \
    '        ACTION_PATH: ${{ github.action_path }}' \
    '        bash "$action_path/narration.sh"'; do
  grep -qxF "$line" "$action" || fail "action does not wire: $line"
done

echo "narration tests passed"
