#!/usr/bin/env bash
# Aggregate needed-job results for an always-run gate job:
# success and skipped pass, failure and cancelled fail, an
# unknown or empty result fails. The gate job is the required
# status check; heavy jobs behind paths-filter may skip
# without leaving the required check pending.
set -euo pipefail

results=$(printf '%s' "${INPUT_RESULTS:-}" | tr ',\n\t' '   ')
read -r -a entries <<< "$results"
if [ "${#entries[@]}" -eq 0 ]; then
  echo "results input is empty" >&2
  exit 2
fi
failed=0
for entry in "${entries[@]}"; do
  case "$entry" in
    success|skipped) echo "ok: $entry" ;;
    failure|cancelled)
      echo "gate: needed job result is $entry" >&2
      failed=1
      ;;
    *)
      echo "unknown job result: $entry" >&2
      exit 2
      ;;
  esac
done
exit "$failed"
