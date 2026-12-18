#!/usr/bin/env bash
# Freshness checks over a Cargo project. The caller checks out the
# repository and installs the Rust toolchain and cache; this script
# installs the pinned check tools and runs the selected checks.
# Tool versions are pinned here, in one place, with --locked: an
# unpinned cargo install floats to whatever is latest. A check
# failure fails the step; no check reports without failing.
set -euo pipefail

checks_input="${INPUT_CHECKS:-}"
normalized=$(printf '%s' "$checks_input" | tr ',\n\t' '   ')
read -r -a requested <<< "$normalized"
if [ "${#requested[@]}" -eq 0 ]; then
  echo "checks input is empty" >&2
  exit 2
fi

deny_args_input=$(printf '%s' "${INPUT_DENY_ARGS:-check}" | tr ',\n\t' '   ')
read -r -a deny_args <<< "$deny_args_input"
if [ "${#deny_args[@]}" -eq 0 ]; then
  echo "deny-args input is empty" >&2
  exit 2
fi
for arg in "${deny_args[@]}"; do
  if ! [[ "$arg" =~ ^[A-Za-z0-9_-]+$ ]]; then
    echo "invalid deny-args entry: $arg" >&2
    exit 2
  fi
done

declare -A selected=()
for check in "${requested[@]}"; do
  case "$check" in
    lockfile|machete|outdated|audit|deny) ;;
    *)
      echo "unknown freshness check: $check" >&2
      exit 2
      ;;
  esac
  if [ -n "${selected[$check]:-}" ]; then
    echo "repeated freshness check: $check" >&2
    exit 2
  fi
  selected[$check]=1
done

# One install per tool, so a failure names the tool that failed.
if [ -n "${selected[machete]:-}" ]; then
  cargo install cargo-machete@0.10.1 --locked
fi
if [ -n "${selected[outdated]:-}" ]; then
  cargo install cargo-outdated@0.19.0 --locked
fi
if [ -n "${selected[audit]:-}" ]; then
  cargo install cargo-audit@0.23.0 --locked
fi
if [ -n "${selected[deny]:-}" ]; then
  cargo install cargo-deny@0.21.0 --locked
fi

if [ -n "${selected[lockfile]:-}" ]; then
  echo "Lockfile is up to date"
  cargo metadata --locked --format-version 1 > /dev/null
fi
if [ -n "${selected[machete]:-}" ]; then
  echo "No unused dependencies"
  cargo machete
fi
if [ -n "${selected[outdated]:-}" ]; then
  echo "No outdated dependencies"
  cargo outdated --exit-code 1
fi
if [ -n "${selected[audit]:-}" ]; then
  echo "No known advisories"
  cargo audit
fi
if [ -n "${selected[deny]:-}" ]; then
  echo "Licenses, advisories, sources"
  cargo deny "${deny_args[@]}"
fi
