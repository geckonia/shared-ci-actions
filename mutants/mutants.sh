#!/usr/bin/env bash
# One cargo-mutants shard. Shard membership is fixed by index
# before any shuffle, so the run is diffable week to week.
set -euo pipefail
fail() { echo "::error::$*" >&2; exit 1; }
[[ ${MUTANTS_VERSION:-} =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "version '${MUTANTS_VERSION:-}' is not X.Y.Z"
[[ ${MUTANTS_SHARD:-} =~ ^[0-9]+$ ]] || fail "shard '${MUTANTS_SHARD:-}' is not a number"
[[ ${MUTANTS_SHARDS:-} =~ ^[0-9]+$ ]] || fail "shards '${MUTANTS_SHARDS:-}' is not a positive number"
shard_num=$(printf '%s' "$MUTANTS_SHARD" | sed 's/^0*//'); shard_num=${shard_num:-0}
shards_num=$(printf '%s' "$MUTANTS_SHARDS" | sed 's/^0*//'); shards_num=${shards_num:-0}
[ "${#shard_num}" -le 9 ] && [ "${#shards_num}" -le 9 ] \
  || fail "shard/shards value too large"
MUTANTS_SHARD=$shard_num; MUTANTS_SHARDS=$shards_num
[ "$MUTANTS_SHARDS" -gt 0 ] || fail "shards is not a positive number"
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
