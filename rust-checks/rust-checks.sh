#!/usr/bin/env bash
# Run the shared Rust check set in a fixed order. Toolchain and
# cache install in the action when the inputs ask; per-check
# argument inputs carry the consuming repository scope and
# features. Extra clippy, check, and doc argument inputs run a
# second scoped pass for a feature-gated generator; gen-bin runs
# the generator tests; extra-test-args lines run further cargo
# test argument lists.
set -euo pipefail
# No globbing anywhere: argument and feature splits name flags
# and features, never file names.
set -f

fail() { echo "::error::$*" >&2; exit 1; }
case "${TEST_RUNNER:-cargo}" in
  cargo|nextest) ;;
  *) fail "invalid test-runner input: ${TEST_RUNNER:-} (want cargo or nextest)" ;;
esac
case "${TIMINGS:-false}" in
  true|false) ;;
  *) fail "invalid timings input: ${TIMINGS:-}" ;;
esac
if [ "${TEST_RUNNER:-cargo}" = nextest ]; then
  case " ${TEST_ARGS---workspace --all-targets --locked} " in
    *" -- "*|*" --doc "*)
      fail "test-args for nextest must not name --doc or libtest arguments after --"
      ;;
  esac
fi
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
    fmt|clippy|test|check|doc|doctest|bench|package) ;;
    "") fail "checks '$checks' holds an empty entry" ;;
    *) fail "unknown check '$check' (known: fmt,clippy,test,check,doc,doctest,bench,package)" ;;
  esac
  case "$seen" in *" $check "*) fail "check '$check' is repeated" ;; esac
  seen="$seen$check "
done

# Generator and extra-test inputs validate before cargo runs, so
# an invalid name or shell syntax fails instead of narrowing or
# widening the legs silently.
if [ -z "${GEN_BIN:-}" ] && { [ -n "${GEN_PACKAGE:-}" ] || [ "${GEN_FEATURES-gen}" != gen ]; }; then
  fail "gen-package/gen-features are set but gen-bin is empty"
fi
if [ -n "${GEN_BIN:-}" ] && [ -z "${GEN_FEATURES-gen}" ]; then
  fail "gen-features is empty"
fi
for pair in "gen-bin ${GEN_BIN:-}" "gen-package ${GEN_PACKAGE:-}"; do
    # shellcheck disable=SC2086
  set -- $pair
  if [ "$#" -gt 2 ]; then
    fail "$1 names one value"
  fi
  if [ "$#" -eq 2 ]; then
    case "$2" in
      -*|*/*|*..*|*[!A-Za-z0-9_.+-]*|'') fail "invalid $1 entry: $2" ;;
    esac
  fi
done
case "${GEN_FEATURES-gen}" in
  ,*|*,|*,,*) fail "invalid gen-features entry: ${GEN_FEATURES-gen}" ;;
esac
old_ifs=$IFS; IFS=,
# shellcheck disable=SC2206
gen_feature_list=(${GEN_FEATURES-gen})
IFS=$old_ifs
for feature in "${gen_feature_list[@]}"; do
  if ! [[ "$feature" =~ ^[A-Za-z0-9][A-Za-z0-9_+.-]*(\?/[A-Za-z0-9][A-Za-z0-9_+.-]*|[/:][A-Za-z0-9][A-Za-z0-9_+.-]*)?$ ]]; then
    fail "invalid gen-features entry: $feature"
  fi
done
extra_lines=${EXTRA_TEST_ARGS:-}
if [ -n "$extra_lines" ]; then
  case "$extra_lines" in *[![:space:]]*) ;; *) fail "extra-test-args is whitespace only" ;; esac
fi
if [ -n "$extra_lines" ]; then
  printf '%s\n' "$extra_lines" | while IFS= read -r line; do
    line=${line%$'\r'}
    case "$line" in
      *[![:space:]A-Za-z0-9_./:=@%+,-]*)
        echo "::error::invalid extra-test-args line: $line" >&2
        exit 1
        ;;
    esac
  done
fi

# Set-but-ungated legs fail instead of silently not running, and
# gen/extra-test legs belong to the test check.
for pair in "clippy EXTRA_CLIPPY_ARGS" "check EXTRA_CHECK_ARGS" "doc EXTRA_DOC_ARGS"; do
  # shellcheck disable=SC2086
  set -- $pair
  eval "value=\${$2:-}"
  if [ -n "$value" ]; then
    case "$seen" in
      *" $1 "*) ;;
      *) fail "$2 is set but the $1 check is not selected" ;;
    esac
    case "$value" in
      *[![:space:]]*) ;;
      *) fail "$2 is whitespace only" ;;
    esac
  fi
done
if [ -n "${GEN_BIN:-}" ] || [ -n "$extra_lines" ]; then
  case "$seen" in
    *" test "*) ;;
    *) fail "gen-bin/extra-test-args need the test check selected" ;;
  esac
fi
for var in FMT_ARGS CLIPPY_ARGS EXTRA_CLIPPY_ARGS CHECK_ARGS EXTRA_CHECK_ARGS \
           DOC_ARGS EXTRA_DOC_ARGS TEST_ARGS DOCTEST_ARGS BENCH_ARGS PACKAGE_ARGS; do
  eval "value=\${$var-unset}"
  if [ "$value" != unset ]; then
    eval "$var=\${value%$'\r'}"
  fi
done
cd "${WORKING_DIRECTORY:-.}"
timings_args() { # args-string -> args with --timings in cargo position
  local args=$1
  if [ "${TIMINGS:-false}" != true ]; then
    printf '%s' "$args"
    return 0
  fi
  # Word by word: a trailing or leading bare -- is the separator
  # token itself, and a --timings after it names a libtest
  # argument, not the cargo flag. Globbing is off, so a flag
  # value cannot expand to file names.
  local words word out="" inserted=0
  # shellcheck disable=SC2206
  words=($args)
  for word in ${words[@]+"${words[@]}"}; do
    if [ "$inserted" -eq 0 ]; then
      case "$word" in
        --timings|--timings=*) inserted=1 ;;
        --) out="${out:+$out }--timings"; inserted=1 ;;
      esac
    fi
    out="${out:+$out }$word"
  done
  if [ "$inserted" -eq 0 ]; then
    out="${out:+$out }--timings"
  fi
  printf '%s' "$out"
}
run_check() { # gate subcommand args...
  local gate=$1 name=$2; shift 2
  case "$seen" in *" $gate "*) ;; *) return 0 ;; esac
  local args="$*"
  # fmt and package reject --timings; every other leg accepts it.
  case "$gate" in
    clippy|check|doc|test|doctest|bench) args=$(timings_args "$args") ;;
  esac
  local label="cargo $name $args"
  if [ "$gate" = test ] && [ "${TEST_RUNNER:-cargo}" = nextest ]; then
    label="cargo nextest run $args"
  fi
  echo "::group::$label"
  # Arguments split on whitespace by design: inputs name cargo
  # flags, never paths with spaces. Globbing is off so a flag
  # value cannot expand to file names.
  local rc=0 start=$SECONDS
  set -f
  if [ "$gate" = test ] && [ "${TEST_RUNNER:-cargo}" = nextest ]; then
    # shellcheck disable=SC2086
    cargo nextest run $args || rc=$?
  else
    # shellcheck disable=SC2086
    cargo $name $args || rc=$?
  fi
  echo "::endgroup::"
  echo "$label took $((SECONDS - start))s"
  return "$rc"
}
run_extra() { # gate subcommand args-string
  local gate=$1 name=$2 args=$3
  case "$seen" in *" $gate "*) ;; *) return 0 ;; esac
  [ -n "$args" ] || return 0
  args=$(timings_args "$args")
  echo "::group::cargo $name $args"
  local rc=0 start=$SECONDS
  set -f
  # shellcheck disable=SC2086
  cargo $name $args || rc=$?
  echo "::endgroup::"
  echo "cargo $name $args took $((SECONDS - start))s"
  return "$rc"
}
# Fixed order, whatever order the input lists.
run_check fmt fmt "${FMT_ARGS---all -- --check}"
run_check clippy clippy "${CLIPPY_ARGS---workspace --all-targets --locked -- -D warnings}"
run_extra clippy clippy "${EXTRA_CLIPPY_ARGS:-}"
run_check check check "${CHECK_ARGS---workspace --all-targets --locked}"
run_extra check check "${EXTRA_CHECK_ARGS:-}"
# Rustdoc warnings are not errors without the escalation.
# Caller RUSTDOCFLAGS stay; the escalation appends.
RUSTDOCFLAGS="${RUSTDOCFLAGS:+$RUSTDOCFLAGS }-D warnings" \
  run_check doc doc "${DOC_ARGS---workspace --no-deps --document-private-items --locked}"
RUSTDOCFLAGS="${RUSTDOCFLAGS:+$RUSTDOCFLAGS }-D warnings" \
  run_extra doc doc "${EXTRA_DOC_ARGS:-}"
run_check test test "${TEST_ARGS---workspace --all-targets --locked}"
if [ -n "${GEN_BIN:-}" ]; then
  gen_pkg=""
  if [ -n "${GEN_PACKAGE:-}" ]; then
    gen_pkg="-p $GEN_PACKAGE"
  fi
  gen_timings=""
  if [ "${TIMINGS:-false}" = true ]; then
    gen_timings=" --timings"
  fi
  echo "::group::cargo test --locked $gen_pkg --features ${GEN_FEATURES-gen}$gen_timings --bin $GEN_BIN"
  # shellcheck disable=SC2086
  cargo test --locked $gen_pkg --features "${GEN_FEATURES-gen}"$gen_timings --bin "$GEN_BIN"
  echo "::endgroup::"
fi
if [ -n "$extra_lines" ]; then
  printf '%s\n' "$extra_lines" | while IFS= read -r line; do
    line=${line%$'\r'}
    case "$line" in *[![:space:]]*) ;; *) continue ;; esac
    if [ -n "$line" ]; then
      extra_args=$(timings_args "--locked $line")
      echo "::group::cargo test $extra_args"
      set -f
      # shellcheck disable=SC2086
      cargo test $extra_args
      echo "::endgroup::"
    fi
  done
fi
run_check doctest test "${DOCTEST_ARGS---workspace --doc --locked}"
run_check bench bench "${BENCH_ARGS---workspace --locked --no-run}"
run_check package package "${PACKAGE_ARGS---workspace --locked}"
