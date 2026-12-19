#!/usr/bin/env bash
# Validate rust-checks inputs that gate installer steps, then
# delegate toolchain, cache, sccache, and linker validation and
# environment writes to the setup-rust sibling script. The
# shared cache key gains a fragment naming the feature scope
# of the check arguments, so jobs with one scope share a
# generation and another scope does not collide.
set -euo pipefail

fail() { echo "::error::$*" >&2; exit 2; }

case "${TEST_RUNNER:-cargo}" in
  cargo|nextest) ;;
  *) fail "invalid test-runner input: ${TEST_RUNNER:-} (want cargo or nextest)" ;;
esac
case "${TIMINGS:-false}" in
  true|false) ;;
  *) fail "invalid timings input: ${TIMINGS:-}" ;;
esac
if [ -z "${ASSETS_GEN_BIN:-}" ]; then
  if [ -n "${ASSETS_PACKAGE:-}" ] || [ "${ASSETS_FEATURES-gen}" != gen ] \
    || [ "${ASSETS_DIRS-man completions}" != "man completions" ] \
    || [ "${ASSETS_MODE-output-dir}" != output-dir ] \
    || [ -n "${ASSETS_OUTPUT_DIR:-}" ]; then
    fail "assets inputs are set but assets-gen-bin is empty"
  fi
fi

action_path=$(printf '%s' "${ACTION_PATH:-.}" | tr '\134' '/')
setup_script="$action_path/../setup-rust/setup-rust.sh"
cache_key="$action_path/../setup-rust/cache-key.py"
for sibling in "$setup_script" "$cache_key"; do
  if [ ! -f "$sibling" ]; then
    fail "setup-rust sibling file not found: $sibling"
  fi
done

# Every compiling leg joins the fragment: a job whose only
# feature scope sits in an extra, doc, doctest, bench, package,
# or extra-test leg shares no generation with the default
# scope. fmt compiles nothing and stays out. An empty features
# input builds without --features and fragments as the default
# scope; only an unset input takes the gen default.
fragment_inputs=$(printf '%s\n' \
  "${CLIPPY_ARGS:-}" "${EXTRA_CLIPPY_ARGS:-}" \
  "${CHECK_ARGS:-}" "${EXTRA_CHECK_ARGS:-}" \
  "${DOC_ARGS:-}" "${EXTRA_DOC_ARGS:-}" \
  "${TEST_ARGS:-}" "${DOCTEST_ARGS:-}" \
  "${BENCH_ARGS:-}" "${PACKAGE_ARGS:-}" \
  "${EXTRA_TEST_ARGS:-}")
fragment_features=""
if [ -n "${GEN_BIN:-}" ]; then
  fragment_features="${GEN_FEATURES-gen}"
fi
if [ -n "${ASSETS_GEN_BIN:-}" ]; then
  fragment_features="$fragment_features,${ASSETS_FEATURES-gen}"
fi
fragment=$(CACHE_KEY_INPUTS="$fragment_inputs" \
  CACHE_KEY_FEATURES="$fragment_features" \
  python3 "$cache_key")
if [ "${CACHE:-true}" = true ]; then
  CACHE_KEY_EXTRA=$fragment bash "$setup_script"
else
  CACHE_KEY_EXTRA='' bash "$setup_script"
fi
