#!/usr/bin/env bash
# Validate the lint check list and emit one output per check,
# so installer and check steps gate on the validated list.
set -euo pipefail

checks_input="${INPUT_CHECKS:-}"
normalized=$(printf '%s' "$checks_input" | tr ',\r\n\t' '    ')
read -r -a requested <<< "$normalized"
if [ "${#requested[@]}" -eq 0 ]; then
  echo "checks input is empty" >&2
  exit 2
fi
want_actionlint=0
want_typos=0
want_narration=0
want_dependency_review=0
for check in "${requested[@]}"; do
  case "$check" in
    actionlint) seen=$want_actionlint; want_actionlint=1 ;;
    typos) seen=$want_typos; want_typos=1 ;;
    narration) seen=$want_narration; want_narration=1 ;;
    dependency-review) seen=$want_dependency_review; want_dependency_review=1 ;;
    *)
      echo "unknown lint check: $check" >&2
      exit 2
      ;;
  esac
  if [ "$seen" -eq 1 ]; then
    echo "repeated lint check: $check" >&2
    exit 2
  fi
done
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  for pair in "actionlint $want_actionlint" "typos $want_typos" \
              "narration $want_narration" \
              "dependency-review $want_dependency_review"; do
    # shellcheck disable=SC2086
    set -- $pair
    if [ "$2" -eq 1 ]; then value=true; else value=false; fi
    printf '%s=%s\n' "$1" "$value" >> "$GITHUB_OUTPUT"
  done
fi
