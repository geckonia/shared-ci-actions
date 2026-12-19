#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fail() { echo "FAIL: $*" >&2; exit 1; }

# An explicitly empty scan or self-test is a caller typo, not
# the default: the actions forward the raw input value.
for bad in "INPUT_SCAN=" "INPUT_SCAN=bogus" "INPUT_SELF_TEST=" \
    "INPUT_SELF_TEST=yes"; do
  # shellcheck disable=SC2086
  if env $bad bash "$here/narration.sh" > /dev/null 2>&1; then
    fail "accepted: $bad"
  fi
done
echo "narration tests passed"
