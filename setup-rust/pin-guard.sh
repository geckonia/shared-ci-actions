#!/usr/bin/env bash
# Pins repeated across composite actions hold one value and
# exist: the toolchain, cache, installer, github-script,
# typos, dependency-review, attest-build-provenance, and
# codeql init/analyze action pins, each prebuilt tool version,
# and the actionlint version and digest. A second value, a
# pin vanishing entirely, or an incomplete copy (a mutable
# tag hiding behind the complete forms) fails. Script pins
# for the prebuilt check tools hold one value with the action
# installer pins, and the cargo-outdated script pin exists
# and names the install. Run from the repository root, or
# name the root.
set -euo pipefail

fail() { echo "::error::$*" >&2; exit 1; }

checker=$(cd "$(dirname "$0")/.." && pwd)/yaml-guards/check.py
cd "${1:-.}"

yaml_check() { python3 "$checker" "$@"; }

check_single() { # label pattern files...
  local label=$1 pattern=$2; shift 2
  local values total complete
  # Every occurrence counts, parsed: a quoted, spaced, flow,
  # or anchored copy is the same pin to GitHub and invisible
  # to a plain-spelling grep, so the occurrence count comes
  # from the parser and the complete-form count from the
  # text, version comment included where the pattern has one.
  case "$pattern" in
    'tool: '*)
      local tool=${pattern#tool: }
      tool=${tool%%@*}
      values=$(yaml_check tool-values "$tool" "$@")
      ;;
    *@*)
      local repo=${pattern%%@*}
      repo=${repo%%/\(*}
      values=$(yaml_check uses-refs "$repo" "$@")
      ;;
    *)
      values=$(yaml_check env-values "${pattern%%:*}" "$@")
      ;;
  esac
  # Empty lines are occurrences with no ref or value.
  if [ -z "$values" ]; then total=0; else
    total=$(printf '%s\n' "$values" | wc -l | tr -d ' ')
  fi
  if [ "$#" -eq 0 ]; then
    fail "$label pin: no action files"
  fi
  complete=$(grep -rhoE "$pattern" "$@" 2>/dev/null | wc -l | tr -d ' ' || true)
  if [ "$total" -ne "$complete" ]; then
    fail "$label pin has incomplete copies: $total occurrences, $complete complete"
  fi
  if [ -z "$values" ]; then
    fail "$label pin not found"
  fi
  values=$(printf '%s\n' "$values" | sort -u)
  local count
  count=$(printf '%s\n' "$values" | wc -l | tr -d ' ')
  if [ "$count" -eq 0 ]; then
    fail "$label pin not found"
  fi
  if [ "$count" -gt 1 ]; then
    fail "$label pin holds more than one value: $values"
  fi
  echo "$label: $values"
}

check_script_pin() { # label script variable action-file tool
  local label=$1 script=$2 variable=$3 action=$4 tool=$5
  local script_value action_value
  script_value=$(sed -n "s/^$variable=//p" "$script")
  action_value=$(yaml_check tool-values "$tool" "$action" | sort -u)
  if [ -z "$script_value" ] || [ -z "$action_value" ]; then
    fail "$label pin missing: script $script, action $action"
  fi
  case "$script_value" in
    *$'\n'*) fail "$label pin holds more than one value in $script: $script_value" ;;
  esac
  case "$action_value" in
    *$'\n'*) fail "$label pin holds more than one value in $action: $action_value" ;;
  esac
  if [ "$script_value" != "$action_value" ]; then
    fail "$label pin differs: $script $script_value, $action $action_value"
  fi
  echo "$label: $tool@$script_value"
}

action_files=$(find . -path ./.git -prune -o \
  \( -name action.yml -o -name action.yaml \) -print)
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
check_single actions/attest-build-provenance \
  'actions/attest-build-provenance@[0-9a-f]{40}' $action_files
# The codeql init and analyze steps are one pin pair: the SHA
# holds one value across both step names, parsed like the
# other action pins.
# shellcheck disable=SC2086
check_single github/codeql-action \
  'github/codeql-action/(init|analyze)@[0-9a-f]{40}' $action_files
for tool in cargo-audit cargo-deny cargo-machete cargo-nextest \
            sccache mold; do
  # shellcheck disable=SC2086
  check_single "$tool" "tool: $tool@[0-9]+\\.[0-9]+\\.[0-9]+" $action_files
done
# shellcheck disable=SC2086
check_single actionlint-version 'ACTIONLINT_VERSION: [0-9.]+' $action_files
# shellcheck disable=SC2086
check_single actionlint-sha256 'ACTIONLINT_SHA256: [0-9a-f]{64}' $action_files

# Script pins name the version the script asserts at run time;
# the action installer pin is the other copy.
check_script_pin freshness-cargo-machete \
  freshness/freshness.sh machete_version freshness/action.yml cargo-machete
check_script_pin freshness-cargo-audit \
  freshness/freshness.sh audit_version freshness/action.yml cargo-audit
check_script_pin freshness-cargo-deny \
  freshness/freshness.sh deny_version freshness/action.yml cargo-deny
check_script_pin rust-deny-cargo-deny \
  rust-deny/rust-deny.sh version freshness/action.yml cargo-deny
check_script_pin rust-deny-cargo-audit \
  rust-deny/rust-deny.sh audit_version rust-deny/action.yml cargo-audit

# cargo-outdated has no prebuilt installer pin: the script pin
# is the only copy, and the install names it.
outdated_pin=$(sed -n 's/^outdated_version=//p' freshness/freshness.sh)
if [ -z "$outdated_pin" ]; then
  fail "cargo-outdated pin not found in freshness/freshness.sh"
fi
case "$outdated_pin" in
  *$'\n'*) fail "cargo-outdated pin holds more than one value: $outdated_pin" ;;
esac
# shellcheck disable=SC2016
if ! grep -q 'cargo install "cargo-outdated@$outdated_version" --locked' \
    freshness/freshness.sh; then
  fail "cargo-outdated install does not name the pin variable"
fi
echo "cargo-outdated: cargo-outdated@$outdated_pin"

# lld is the one unpinned install, exempt by shape: the apt
# package tracks the runner image LLVM, and an apt version pin
# names one Ubuntu release and breaks the other Linux runners.
# The exemption is exactly the setup-rust and rust-checks lld
# installs; any other apt-get install, or either line changing
# or vanishing, fails.
# Parsed install lines from run and env values, apt and
# apt-get, continuations joined.
# shellcheck disable=SC2086
apt_lines=$(yaml_check install-lines $action_files)
apt_count=$(printf '%s' "$apt_lines" | grep -c . || true)
if [ "$apt_count" -ne 2 ]; then
  fail "apt-get install lines: want the two exempt lld installs, found $apt_count: $apt_lines"
fi
apt_other=$(printf '%s\n' "$apt_lines" \
  | grep -vE '^[[:space:]]*sudo apt-get install -y -qq lld[[:space:]]*$' || true)
if [ -n "$apt_other" ]; then
  fail "apt-get install outside the lld exemption: $apt_other"
fi
echo "lld: apt package, exempt by shape"
echo "pin guard passed"
