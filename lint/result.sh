#!/usr/bin/env bash
# Aggregate lint step outcomes: success and skipped pass, every
# other outcome fails naming its step. The installer and the
# input validators are outcomes too, so an infrastructure
# failure fails here instead of reporting the checks it gated
# as ok. An empty or unknown outcome fails.
set -euo pipefail

read -r -a entries <<< "${OUTCOMES:-}"
if [ "${#entries[@]}" -eq 0 ]; then
  echo "lint outcomes are empty" >&2
  exit 2
fi
failed=0
for outcome in "${entries[@]}"; do
  case "$outcome" in
    *=success|*=skipped) echo "ok: $outcome" ;;
    *=failure|*=cancelled)
      echo "lint step failed: $outcome" >&2
      failed=1
      ;;
    *)
      echo "unknown lint outcome: $outcome" >&2
      exit 2
      ;;
  esac
done
exit "$failed"
