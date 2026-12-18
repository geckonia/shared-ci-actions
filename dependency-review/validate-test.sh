#!/usr/bin/env bash
# Tests for validate.sh.
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
printf 'fail-on-severity: high\n' > "$tmp/config.yml"

valid() {
  INPUT_FAIL_ON_SEVERITY="$1" INPUT_COMMENT_SUMMARY_IN_PR="$2" \
    INPUT_CONFIG_FILE="$3" INPUT_ALLOW_LICENSES="${4:-}" \
    INPUT_ALLOW_DEPENDENCIES_LICENSES="${5:-}" \
    bash "$script_dir/validate.sh"
}
invalid() {
  if valid "$@" 2> /dev/null; then
    echo "FAIL: accepted severity=$1 comment=$2 config=$3 licenses=${4:-} dependencies=${5:-}" >&2
    exit 1
  fi
}

valid high on-failure ""
valid low always "$tmp/config.yml"
valid critical never ""
# Empty severity and comment leave the config-file value, or the
# upstream default, in force.
valid "" "" ""
valid "" "" "$tmp/config.yml"
valid high "" "" "Apache-2.0, MIT"
valid high "" "" "Apache-2.0 WITH LLVM-exception, BSD-3-Clause"
valid high "" "" "" "pkg:githubactions/Swatinem/rust-cache"
valid high "" "" "" "pkg:cargo/serde@1.0.0, pkg:npm/express"
valid high "" "" "" "pkg:cargo/foo@1.0?arch=x&os=y"
valid high "" "" "" "pkg:cargo/foo@1.0?arch=x&os=y#sub/path"
invalid high "" "" "" "pkg:cargo/foo@1.0?arch=x;os=y"
# A colon in a package URL version or qualifier value is valid,
# as are LicenseRef and DocumentRef license entries.
valid high "" "" "" "pkg:docker/myimage@sha256:0123456789abcdef"
valid high "" "" "" \
  "pkg:cargo/foo@1.0?repository_url=https://example.invalid/foo"
valid high "" "" "DocumentRef-x:LicenseRef-y"
valid high "" "" "LicenseRef-foo, MIT+"
valid high "" "" "(MIT OR Apache-2.0) AND BSD-3-Clause"
# An unbalanced or operator-trailing license expression, a
# lowercase operator, and a malformed package URL fail.
invalid high "" "" "(MIT"
invalid high "" "" "MIT AND"
invalid high "" "" "MIT and Apache-2.0"
invalid high "" "" "MIT Apache-2.0"
invalid high "" "" "MIT WITH"
invalid high "" "" "" "pkg:cargo/foo@"
invalid high "" "" "" "pkg:serde"
invalid high "" "" "" "pkg:cargo//foo"
invalid severe on-failure ""
invalid high sometimes ""
invalid high on-failure "$tmp/missing.yml"
invalid high on-failure "$tmp"
invalid high "" "" "MIT,,Apache-2.0"
invalid high "" "" "MIT,"
invalid high "" "" ",MIT"
invalid high "" "" "MIT; rm -rf"
invalid high "" "" "" "serde"
invalid high "" "" "" "pkg:cargo/serde,"
invalid high "" "" "" "https://example.invalid/serde"

echo "dependency-review validate tests passed"
