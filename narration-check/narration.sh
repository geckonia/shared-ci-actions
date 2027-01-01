#!/usr/bin/env bash
# Run the narration checker in the scan mode the inputs name,
# then the comment-length checker in the same mode when the
# comment-length input enables it. The checker scripts sit
# beside this script; the lint action runs this script through
# its sibling path. An explicitly empty scan, self-test, or
# comment-length fails: the actions forward the raw input
# value, where empty is not the default. An unset variable
# takes the action default, for standalone runs. Caps and
# width-exempt paths reach the length checker only; an empty
# width-exempt list names no exempt path. Enabled caps are
# positive integers, validated before either scan starts: a
# bad cap is a setup error (exit 2). Both enabled checkers
# run even when one reports findings; a setup error from
# either takes precedence over ordinary findings (exit 1).
set -euo pipefail
scan="${INPUT_SCAN-both}"
case "$scan" in
  diff|all|both) ;;
  *)
    echo "invalid scan input: $scan (want diff, all, or both)" >&2
    exit 2
    ;;
esac
self_test="${INPUT_SELF_TEST-true}"
case "$self_test" in
  true|false) ;;
  *)
    echo "invalid self-test input: $self_test (want true or false)" >&2
    exit 2
    ;;
esac
comment_length="${INPUT_COMMENT_LENGTH-false}"
case "$comment_length" in
  true|false) ;;
  *)
    echo "invalid comment-length input: $comment_length" \
      "(want true or false)" >&2
    exit 2
    ;;
esac
comment_max_width="${INPUT_COMMENT_MAX_WIDTH-100}"
comment_max_lines="${INPUT_COMMENT_MAX_LINES-40}"
comment_max_words="${INPUT_COMMENT_MAX_WORDS-300}"
if [ "$comment_length" = "true" ]; then
  for cap in "comment-max-width $comment_max_width" \
      "comment-max-lines $comment_max_lines" \
      "comment-max-words $comment_max_words"; do
    cap_name=${cap%% *}
    cap_value=${cap#* }
    if ! [[ $cap_value =~ ^\+?0*[1-9][0-9]*$ ]]; then
      echo "invalid $cap_name input: $cap_value" \
        "(want a positive integer)" >&2
      exit 2
    fi
  done
fi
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
# Both enabled checker paths validate before either scan
# starts, like the caps above, so a missing length checker
# reads as the setup error it is (exit 2) and no scan runs
# against a broken installation.
length_checker="$script_dir/scripts/check-comment-length.py"
if [ "$comment_length" = "true" ] && [ ! -f "$length_checker" ]; then
  echo "comment-length checker not found: $length_checker" >&2
  exit 2
fi
base="${INPUT_BASE:-}"
if [ -z "$base" ]; then
  base="${EVENT_BASE_SHA:-}"
fi
checker_status=0
record_checker_status() {
  local status=$1
  if [ "$status" -ne 0 ] && [ "$status" -ne 1 ]; then
    checker_status=2
  elif [ "$status" -eq 1 ] && [ "$checker_status" -eq 0 ]; then
    checker_status=1
  fi
}
run_checker() {
  local script=$1
  shift
  if [ "$self_test" = "true" ]; then
    python3 "$script" --self-test \
      || record_checker_status "$?"
  fi
  if [ "$scan" = "all" ] || [ "$scan" = "both" ]; then
    python3 "$script" --all ${args[@]+"${args[@]}"} "$@" \
      || record_checker_status "$?"
  fi
  if [ "$scan" = "diff" ] || [ "$scan" = "both" ]; then
    if [ -n "$base" ]; then
      python3 "$script" --base="$base" ${args[@]+"${args[@]}"} "$@" \
        || record_checker_status "$?"
    else
      python3 "$script" ${args[@]+"${args[@]}"} "$@" \
        || record_checker_status "$?"
    fi
  fi
}
run_checker "$checker"
if [ "$comment_length" = "true" ]; then
  length_args=(
    --max-width="$comment_max_width"
    --max-lines="$comment_max_lines"
    --max-words="$comment_max_words"
  )
  while IFS= read -r entry; do
    entry="${entry#"${entry%%[![:space:]]*}"}"
    entry="${entry%"${entry##*[![:space:]]}"}"
    if [ -n "$entry" ]; then
      length_args+=(--width-exempt-path="$entry")
    fi
  done <<< "${INPUT_COMMENT_WIDTH_EXEMPT_PATHS-src/cli.rs}"
  run_checker "$length_checker" "${length_args[@]}"
fi
exit "$checker_status"
