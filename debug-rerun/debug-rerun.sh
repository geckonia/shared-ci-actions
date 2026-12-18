#!/usr/bin/env bash
# Re-run the failed jobs of a workflow run with debug logging.
#
# Guards, checked here as well as in the calling job condition:
# only a failure or timed_out conclusion re-runs (cancelled and
# neutral stay excluded), only the first attempt (a failing debug
# re-run is attempt 2, so it cannot trigger another), and never the
# debug-rerun workflow itself. A run outside the guards is a no-op
# success; malformed input exits 2.
set -euo pipefail

repository="${INPUT_REPOSITORY:-}"
run_id="${INPUT_RUN_ID:-}"
conclusion="${INPUT_CONCLUSION:-}"
run_attempt="${INPUT_RUN_ATTEMPT:-}"
workflow_name="${INPUT_WORKFLOW_NAME:-}"
self_name="${INPUT_SELF_NAME:-debug-rerun}"

if [ -z "${INPUT_TOKEN:-}" ]; then
  echo "token input is empty" >&2
  exit 2
fi
if ! [[ "$repository" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
  echo "invalid repository input: $repository" >&2
  exit 2
fi
if ! [[ "$run_id" =~ ^[0-9]+$ ]]; then
  echo "invalid run-id input: $run_id" >&2
  exit 2
fi
if ! [[ "$run_attempt" =~ ^[0-9]+$ ]]; then
  echo "invalid run-attempt input: $run_attempt" >&2
  exit 2
fi
if [ -z "$workflow_name" ]; then
  echo "workflow-name input is empty" >&2
  exit 2
fi
case "$conclusion" in
  success|failure|cancelled|skipped|timed_out|action_required|neutral|stale|startup_failure) ;;
  *)
    echo "invalid conclusion input: $conclusion" >&2
    exit 2
    ;;
esac

if [ "$conclusion" != "failure" ] && [ "$conclusion" != "timed_out" ]; then
  echo "conclusion $conclusion does not re-run"
  exit 0
fi
if [ "$run_attempt" != "1" ]; then
  echo "run attempt $run_attempt does not re-run"
  exit 0
fi
if [ "$workflow_name" = "$self_name" ]; then
  echo "workflow $workflow_name does not re-run itself"
  exit 0
fi

curl --fail --silent --show-error --max-time 60 -X POST \
  -H "Authorization: Bearer $INPUT_TOKEN" \
  -H "Accept: application/vnd.github+json" \
  -H "X-GitHub-Api-Version: 2022-11-28" \
  "https://api.github.com/repos/$repository/actions/runs/$run_id/rerun-failed-jobs" \
  -d '{"enable_debug_logging":true}'
