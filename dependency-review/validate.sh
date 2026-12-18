#!/usr/bin/env bash
# Validate dependency-review action inputs. A severity or comment
# mode typo fails here instead of silently widening the check.
set -euo pipefail

case "${INPUT_FAIL_ON_SEVERITY:-}" in
  low|moderate|high|critical) ;;
  *)
    echo "invalid fail-on-severity input: ${INPUT_FAIL_ON_SEVERITY:-} (want low, moderate, high, or critical)" >&2
    exit 2
    ;;
esac
case "${INPUT_COMMENT_SUMMARY_IN_PR:-}" in
  always|never|on-failure) ;;
  *)
    echo "invalid comment-summary-in-pr input: ${INPUT_COMMENT_SUMMARY_IN_PR:-} (want always, never, or on-failure)" >&2
    exit 2
    ;;
esac
config_file="${INPUT_CONFIG_FILE:-}"
if [ -n "$config_file" ] && [ ! -f "$config_file" ]; then
  echo "config-file input does not name a file: $config_file" >&2
  exit 2
fi
