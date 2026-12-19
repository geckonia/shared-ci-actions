#!/usr/bin/env bash
# Run the narration checker in the scan mode the inputs name.
# The checker script sits beside this script; the lint action
# runs this script through its sibling path.
set -euo pipefail
case "${INPUT_SCAN:-both}" in
  diff|all|both) ;;
  *)
    echo "invalid scan input: ${INPUT_SCAN:-} (want diff, all, or both)" >&2
    exit 2
    ;;
esac
case "${INPUT_SELF_TEST:-true}" in
  true|false) ;;
  *)
    echo "invalid self-test input: ${INPUT_SELF_TEST:-} (want true or false)" >&2
    exit 2
    ;;
esac
args=()
while IFS= read -r entry; do
  entry="${entry#"${entry%%[![:space:]]*}"}"
  entry="${entry%"${entry##*[![:space:]]}"}"
  if [ -n "$entry" ]; then
    args+=(--path="$entry")
  fi
done <<< "${INPUT_PATHS:-}"
if [ -n "${INPUT_ALLOWLIST_FILE:-}" ]; then
  args+=(--allowlist-file="$INPUT_ALLOWLIST_FILE")
fi
script_dir=$(cd "$(dirname "$0")" && pwd)
checker="$script_dir/scripts/check-narration-comments.py"
if [ ! -f "$checker" ]; then
  echo "narration checker not found: $checker" >&2
  exit 2
fi
if [ "${INPUT_SELF_TEST:-true}" = "true" ]; then
  python3 "$checker" --self-test
fi
if [ "${INPUT_SCAN:-both}" = "all" ] || [ "${INPUT_SCAN:-both}" = "both" ]; then
  python3 "$checker" --all ${args[@]+"${args[@]}"}
fi
if [ "${INPUT_SCAN:-both}" = "diff" ] || [ "${INPUT_SCAN:-both}" = "both" ]; then
  base="${INPUT_BASE:-}"
  if [ -z "$base" ]; then
    base="${EVENT_BASE_SHA:-}"
  fi
  if [ -n "$base" ]; then
    python3 "$checker" --base="$base" ${args[@]+"${args[@]}"}
  else
    python3 "$checker" ${args[@]+"${args[@]}"}
  fi
fi
