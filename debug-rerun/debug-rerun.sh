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
# An explicitly empty self-name is an error; only an unset
# variable takes the default.
self_name="${INPUT_SELF_NAME-debug-rerun}"

if [ -z "${INPUT_TOKEN:-}" ]; then
  echo "token input is empty" >&2
  exit 2
fi
if ! [[ "$INPUT_TOKEN" =~ ^[A-Za-z0-9_.-]+$ ]]; then
  echo "invalid token input" >&2
  exit 2
fi
owner="${repository%%/*}"
repo="${repository#*/}"
if [ "$owner" = "$repository" ] \
    || ! [[ "$owner" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]] \
    || ! [[ "$repo" =~ ^[A-Za-z0-9_.-]+$ ]] \
    || [ "$repo" = "." ] || [ "$repo" = ".." ]; then
  echo "invalid repository input: $repository" >&2
  exit 2
fi
normalize_number() {
  # Print the value without leading zeros, or nothing when the
  # input is not a positive integer of bounded length.
  local value="$1"
  if ! [[ "$value" =~ ^[0-9]+$ ]] || [ "${#value}" -gt 19 ]; then
    return 1
  fi
  value="${value#"${value%%[!0]*}"}"
  if [ -z "$value" ]; then
    return 1
  fi
  printf '%s\n' "$value"
}
if ! run_id=$(normalize_number "$run_id"); then
  echo "invalid run-id input: ${INPUT_RUN_ID:-}" >&2
  exit 2
fi
if ! run_attempt=$(normalize_number "$run_attempt"); then
  echo "invalid run-attempt input: ${INPUT_RUN_ATTEMPT:-}" >&2
  exit 2
fi
if [ -z "$workflow_name" ]; then
  echo "workflow-name input is empty" >&2
  exit 2
fi
if [ -z "$self_name" ]; then
  echo "self-name input is empty" >&2
  exit 2
fi
if [[ "$workflow_name" =~ [[:cntrl:]] ]] \
    || [[ "$self_name" =~ [[:cntrl:]] ]]; then
  echo "workflow-name and self-name inputs must not contain control characters" >&2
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

# The token travels in a curl config on stdin, never in argv,
# where the process list shows it.
printf 'header = "Authorization: Bearer %s"\n' "$INPUT_TOKEN" \
  | curl --fail --silent --show-error --max-time 60 -K - -X POST \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "https://api.github.com/repos/$repository/actions/runs/$run_id/rerun-failed-jobs" \
    -d '{"enable_debug_logging":true}'
