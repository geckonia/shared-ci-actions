#!/usr/bin/env bash
# Run the shared Rust check set in a fixed order. The caller
# installs the toolchain and cache; per-check argument inputs carry
# the consuming repository scope and features.
set -euo pipefail

fail() { echo "::error::$*" >&2; exit 1; }
checks=${CHECKS:-}
[ -n "$checks" ] || fail "checks is empty"
case "$checks" in *[!a-z,]*) fail "checks '$checks' is not a comma-separated check list" ;; esac
case "$checks" in ,*|*,|*,,*) fail "checks '$checks' holds an empty entry" ;; esac

seen=" "
old_ifs=$IFS; IFS=,
# shellcheck disable=SC2206
list=($checks)
IFS=$old_ifs
for check in "${list[@]}"; do
  case "$check" in
    fmt|clippy|test|check|doc|doctest|bench) ;;
    "") fail "checks '$checks' holds an empty entry" ;;
    *) fail "unknown check '$check' (known: fmt,clippy,test,check,doc,doctest,bench)" ;;
  esac
  case "$seen" in *" $check "*) fail "check '$check' is repeated" ;; esac
  seen="$seen$check "
done

cd "${WORKING_DIRECTORY:-.}"
run_check() { # gate subcommand args...
  local gate=$1 name=$2; shift 2
  case "$seen" in *" $gate "*) ;; *) return 0 ;; esac
  echo "::group::cargo $name $*"
  # Arguments split on whitespace by design: inputs name cargo
  # flags, never paths with spaces. Globbing is off so a flag
  # value cannot expand to file names.
  local rc=0
  set -f
  # shellcheck disable=SC2086,SC2048
  cargo $name $* || rc=$?
  set +f
  echo "::endgroup::"
  return "$rc"
}
# Fixed order, whatever order the input lists.
run_check fmt fmt "${FMT_ARGS---all -- --check}"
run_check clippy clippy "${CLIPPY_ARGS---workspace --all-targets --locked -- -D warnings}"
run_check check check "${CHECK_ARGS---workspace --all-targets --locked}"
run_check doc doc "${DOC_ARGS---workspace --no-deps --document-private-items --locked}"
run_check test test "${TEST_ARGS---workspace --all-targets --locked}"
run_check doctest test "${DOCTEST_ARGS---workspace --doc --locked}"
run_check bench bench "${BENCH_ARGS---workspace --locked --no-run}"
