#!/usr/bin/env bash
# Pins repeated across composite actions hold one value: the
# toolchain, cache, and tool installer actions, each prebuilt
# tool version, and the actionlint, typos, and
# dependency-review pins the lint action repeats. A second
# value for one pin fails. Run from the repository root.
set -euo pipefail

fail() { echo "::error::$*" >&2; exit 1; }

check_single() { # label pattern files...
  local label=$1 pattern=$2; shift 2
  local values
  values=$(grep -rhoE "$pattern" "$@" 2>/dev/null | sort -u || true)
  local count
  count=$(printf '%s' "$values" | grep -c . || true)
  if [ "$count" -gt 1 ]; then
    fail "$label pin holds more than one value: $values"
  fi
  if [ "$count" -eq 1 ]; then
    echo "$label: $values"
  fi
}

# shellcheck disable=SC2086
action_files=$(printf '%s ' */action.yml)
# shellcheck disable=SC2086
check_single dtolnay/rust-toolchain 'dtolnay/rust-toolchain@[0-9a-f]{40}' $action_files
# shellcheck disable=SC2086
check_single Swatinem/rust-cache 'Swatinem/rust-cache@[0-9a-f]{40}' $action_files
# shellcheck disable=SC2086
check_single taiki-e/install-action 'taiki-e/install-action@[0-9a-f]{40}' $action_files
# shellcheck disable=SC2086
check_single actions/github-script 'actions/github-script@[0-9a-f]{40}' $action_files
# shellcheck disable=SC2086
check_single crate-ci/typos 'crate-ci/typos@[0-9a-f]{40}' $action_files
# shellcheck disable=SC2086
check_single actions/dependency-review-action \
  'actions/dependency-review-action@[0-9a-f]{40}' $action_files
# shellcheck disable=SC2086
check_single docker/build-push-action \
  'docker/build-push-action@[0-9a-f]{40}' $action_files
# shellcheck disable=SC2086
check_single docker/setup-buildx-action \
  'docker/setup-buildx-action@[0-9a-f]{40}' $action_files
for tool in cargo-audit cargo-deny cargo-machete cargo-nextest \
            sccache mold; do
  # shellcheck disable=SC2086
  check_single "$tool" "tool: $tool@[0-9]+\\.[0-9]+\\.[0-9]+" $action_files
done
# shellcheck disable=SC2086
check_single actionlint-version 'ACTIONLINT_VERSION: [0-9.]+' $action_files
# shellcheck disable=SC2086
check_single actionlint-sha256 'ACTIONLINT_SHA256: [0-9a-f]{64}' $action_files

# The rust-deny script pin and the freshness prebuilt pin name
# one cargo-deny version.
deny_script=$(sed -n 's/^version=//p' rust-deny/rust-deny.sh)
deny_tool=$(grep -rhoE 'tool: cargo-deny@[0-9.]+' freshness/action.yml \
  | sed 's/tool: cargo-deny@//')
if [ -n "$deny_script" ] && [ -n "$deny_tool" ] \
  && [ "$deny_script" != "$deny_tool" ]; then
  fail "cargo-deny pin differs: rust-deny $deny_script, freshness $deny_tool"
fi
echo "pin guard passed"
