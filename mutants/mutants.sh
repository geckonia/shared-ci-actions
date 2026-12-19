#!/usr/bin/env bash
# One cargo-mutants shard. Shard membership is fixed by index
# before any shuffle, so the run is diffable week to week.
set -euo pipefail
fail() { echo "::error::$*" >&2; exit 1; }
[[ ${MUTANTS_VERSION:-} =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "version '${MUTANTS_VERSION:-}' is not X.Y.Z"
[[ ${MUTANTS_SHARD:-} =~ ^[0-9]+$ ]] || fail "shard '${MUTANTS_SHARD:-}' is not a number"
[[ ${MUTANTS_SHARDS:-} =~ ^[1-9][0-9]*$ ]] || fail "shards '${MUTANTS_SHARDS:-}' is not a positive number"
[ "${#MUTANTS_SHARD}" -le 9 ] && [ "${#MUTANTS_SHARDS}" -le 9 ] \
  || fail "shard/shards value too large"
[ "$MUTANTS_SHARD" -lt "$MUTANTS_SHARDS" ] || fail "shard $MUTANTS_SHARD is outside 0-$((MUTANTS_SHARDS - 1))"
cd "${WORKING_DIRECTORY:-.}"
cargo install cargo-mutants --locked --version "$MUTANTS_VERSION"
file_args=()
while IFS= read -r path; do
  path=${path#"${path%%[![:space:]]*}"}; path=${path%"${path##*[![:space:]]}"}
  [ -n "$path" ] || continue
  [ -f "$path" ] || fail "scope file $path not found"
  file_args+=(--file "$path")
done <<<"${MUTANTS_FILES:-}"
set -f
# Arguments split on whitespace by design: flags, not paths.
# shellcheck disable=SC2086
cargo mutants ${MUTANTS_ARGS---no-shuffle} \
  --shard "$MUTANTS_SHARD/$MUTANTS_SHARDS" "${file_args[@]}"
