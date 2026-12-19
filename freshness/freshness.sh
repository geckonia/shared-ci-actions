#!/usr/bin/env bash
# Freshness checks over a Cargo project. The caller checks out the
# repository and installs the Rust toolchain and cache; this script
# installs the pinned check tools and runs the selected checks.
# Tool versions are pinned here, in one place, with --locked: an
# unpinned cargo install floats to whatever is latest. A check
# failure fails the step; no check reports without failing.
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

# One install per tool, so a failure names the tool that failed.
# --force replaces a cached binary of another version with the pin.
if [ "$want_machete" -eq 1 ]; then
  cargo install cargo-machete@0.10.1 --locked --force
fi
if [ "$want_outdated" -eq 1 ]; then
  cargo install cargo-outdated@0.19.0 --locked --force
fi
if [ "$want_audit" -eq 1 ]; then
  cargo install cargo-audit@0.23.0 --locked --force
fi
if [ "$want_deny" -eq 1 ]; then
  cargo install cargo-deny@0.21.0 --locked --force
fi

if [ "$want_lockfile" -eq 1 ]; then
  echo "Lockfile is up to date"
  cargo metadata --locked --format-version 1 > /dev/null
fi
if [ "$want_machete" -eq 1 ]; then
  echo "No unused dependencies"
  "$(tool_path cargo-machete)"
fi
if [ "$want_outdated" -eq 1 ]; then
  echo "No outdated dependencies"
  "$(tool_path cargo-outdated)" --exit-code 1
fi
if [ "$want_audit" -eq 1 ]; then
  echo "No known advisories"
  "$(tool_path cargo-audit)" audit
fi
if [ "$want_deny" -eq 1 ]; then
  echo "Licenses, advisories, sources"
  "$(tool_path cargo-deny)" "${deny_args[@]}"
fi
