#!/usr/bin/env bash
# Freshness checks over a Cargo project. The caller checks out
# the repository and installs the Rust toolchain and cache. The
# action installs cargo-machete, cargo-audit, and cargo-deny as
# pinned prebuilt binaries; cargo-outdated has no prebuilt
# manifest in the installer, so this script installs its pin
# with --locked and skips the install when the pinned binary is
# present. The lockfile check also holds each own-crate
# Cargo.toml requirement to the Cargo.lock version through the
# sibling toml-lock.py. A check failure fails the step; no check
# reports without failing.
#
# The check tools run by their installed binary path, never as
# `cargo <tool>`: a repository .cargo/config.toml alias named audit,
# machete, outdated, or deny shadows the external subcommand and
# replaces the check with an arbitrary command. Built-in cargo
# commands (install, metadata) cannot be shadowed by an alias.
set -euo pipefail

checks_input="${INPUT_CHECKS:-}"
normalized=$(printf '%s' "$checks_input" | tr ',\n\t' '   ')
read -r -a requested <<< "$normalized"
if [ "${#requested[@]}" -eq 0 ]; then
  echo "checks input is empty" >&2
  exit 2
fi

# An explicitly empty deny-args is an error; only an unset variable
# takes the default.
deny_args_input=$(printf '%s' "${INPUT_DENY_ARGS-check}" | tr ',\n\t' '   ')
read -r -a deny_args <<< "$deny_args_input"
if [ "${#deny_args[@]}" -eq 0 ]; then
  echo "deny-args input is empty" >&2
  exit 2
fi
# deny-args names the cargo-deny check categories only. Options such
# as --allow weaken the policy the check enforces, and other
# cargo-deny subcommands check nothing.
if [ "${deny_args[0]}" != "check" ]; then
  echo "invalid deny-args input: ${deny_args[*]} (want check [advisories|bans|licenses|sources|all])" >&2
  exit 2
fi
deny_categories=" "
for arg in ${deny_args[@]+"${deny_args[@]:1}"}; do
  case "$arg" in
    advisories|bans|licenses|sources|all) ;;
    *)
      echo "invalid deny-args entry: $arg (want advisories, bans, licenses, sources, or all)" >&2
      exit 2
      ;;
  esac
  case "$deny_categories" in
    *" $arg "*)
      echo "repeated deny-args entry: $arg" >&2
      exit 2
      ;;
  esac
  deny_categories="$deny_categories$arg "
done
case "$deny_categories" in
  *" all "*)
    if [ "${#deny_args[@]}" -ne 2 ]; then
      echo "invalid deny-args input: ${deny_args[*]} (all stands alone)" >&2
      exit 2
    fi
    ;;
esac

want_lockfile=0
want_machete=0
want_outdated=0
want_audit=0
want_deny=0
for check in "${requested[@]}"; do
  case "$check" in
    lockfile) seen=$want_lockfile; want_lockfile=1 ;;
    machete) seen=$want_machete; want_machete=1 ;;
    outdated) seen=$want_outdated; want_outdated=1 ;;
    audit) seen=$want_audit; want_audit=1 ;;
    deny) seen=$want_deny; want_deny=1 ;;
    *)
      echo "unknown freshness check: $check" >&2
      exit 2
      ;;
  esac
  if [ "$seen" -eq 1 ]; then
    echo "repeated freshness check: $check" >&2
    exit 2
  fi
done

# The .exe suffix is the Windows installed name. On another OS a
# stale .exe in CARGO_HOME/bin is not the installed tool and
# running it would replace the check.
tool_suffix=""
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) tool_suffix=".exe" ;;
esac
cargo_home="${CARGO_HOME:-$HOME/.cargo}"
if [ -n "$tool_suffix" ]; then
  # A Windows CARGO_HOME spells its separators with backslashes
  # and its root as a drive or UNC share: C:\Users\...\.cargo is
  # absolute, not a relative path under the working directory.
  cargo_home="${cargo_home//\\//}"
fi
case "$cargo_home" in
  /*|[A-Za-z]:/*) ;;
  # A drive-relative CARGO_HOME is relative to the drive's
  # working directory, here the working directory itself.
  *) cargo_home="$PWD/$cargo_home" ;;
esac
tool_path() {
  printf '%s\n' "$cargo_home/bin/$1$tool_suffix"
}

# Tool pins: the prebuilt pins hold one value with the action
# installer pins, held by the pin guard.
machete_version=0.10.1
audit_version=0.23.0
deny_version=0.21.0
outdated_version=0.19.0

case "${FRESHNESS_VALIDATE_ONLY:-}" in
  ""|0|1) ;;
  *)
    echo "invalid FRESHNESS_VALIDATE_ONLY value (want 0 or 1)" >&2
    exit 2
    ;;
esac
if [ "${FRESHNESS_VALIDATE_ONLY:-}" = 1 ]; then
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    for pair in "machete $want_machete" "audit $want_audit" "deny $want_deny"; do
      # shellcheck disable=SC2086
      set -- $pair
      if [ "$2" -eq 1 ]; then value=true; else value=false; fi
      printf '%s=%s\n' "$1" "$value" >> "$GITHUB_OUTPUT"
    done
  fi
  exit 0
fi

# The prebuilt tools must be present at their pins: a missing
# binary is a failed install step, not a check to skip, and a
# stale binary at the installed path is not the pinned check.
for pair in "machete $want_machete cargo-machete $machete_version" \
            "audit $want_audit cargo-audit $audit_version" \
            "deny $want_deny cargo-deny $deny_version"; do
  # shellcheck disable=SC2086
  set -- $pair
  if [ "$2" -eq 1 ]; then
    tool_bin=$(tool_path "$3")
    if [ ! -x "$tool_bin" ]; then
      echo "$3 is not installed at $tool_bin" >&2
      exit 2
    fi
    tool_actual=$("$tool_bin" --version 2>/dev/null || true)
    case "$tool_actual" in
      "$4"|*" $4"|*" $4 "*) ;;
      *)
        echo "$3 version is not the pin $4: ${tool_actual:-no version output}" >&2
        exit 2
        ;;
    esac
  fi
done
if [ "$want_outdated" -eq 1 ]; then
  outdated_bin=$(tool_path cargo-outdated)
  outdated_actual=""
  if [ -x "$outdated_bin" ]; then
    outdated_actual=$("$outdated_bin" outdated --version 2>/dev/null || true)
  fi
  case "$outdated_actual" in
    "$outdated_version"|*" $outdated_version"|*" $outdated_version "*) ;;
    *) cargo install "cargo-outdated@$outdated_version" --locked ;;
  esac
fi

if [ "$want_lockfile" -eq 1 ]; then
  script_dir=$(cd "$(dirname "$0")" && pwd)
  if [ ! -f "$script_dir/toml-lock.py" ]; then
    echo "toml-lock.py is missing beside freshness.sh: $script_dir/toml-lock.py" >&2
    exit 2
  fi
  # toml-lock.py parses TOML with the standard-library tomllib,
  # so the interpreter must be Python 3.11 or newer.
  python_bin=""
  for candidate in python3 python; do
    if "$candidate" -c 'import sys; sys.exit(sys.version_info < (3, 11))' > /dev/null 2>&1; then
      python_bin=$candidate
      break
    fi
  done
  if [ -z "$python_bin" ]; then
    echo "freshness lockfile check needs Python 3.11 or newer as python3 or python on PATH" >&2
    exit 2
  fi
  echo "Lockfile is up to date"
  cargo metadata --locked --format-version 1 > /dev/null
  "$python_bin" "$script_dir/toml-lock.py" check .
fi
if [ "$want_machete" -eq 1 ]; then
  echo "No unused dependencies"
  "$(tool_path cargo-machete)"
fi
if [ "$want_outdated" -eq 1 ]; then
  echo "No outdated dependencies"
  "$(tool_path cargo-outdated)" outdated --exit-code 1
fi
if [ "$want_audit" -eq 1 ]; then
  echo "No known advisories"
  "$(tool_path cargo-audit)" audit
fi
if [ "$want_deny" -eq 1 ]; then
  echo "Licenses, advisories, sources"
  "$(tool_path cargo-deny)" "${deny_args[@]}"
fi
