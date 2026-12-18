#!/usr/bin/env bash
# Validate dependency-review action inputs. A severity or comment
# mode typo fails here instead of silently widening the check.
# Empty severity and comment inputs are valid: they leave the
# config-file value, or the upstream default, in force.
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)

case "${INPUT_FAIL_ON_SEVERITY:-}" in
  ""|low|moderate|high|critical) ;;
  *)
    echo "invalid fail-on-severity input: ${INPUT_FAIL_ON_SEVERITY:-} (want low, moderate, high, or critical)" >&2
    exit 2
    ;;
esac
case "${INPUT_COMMENT_SUMMARY_IN_PR:-}" in
  ""|always|never|on-failure) ;;
  *)
    echo "invalid comment-summary-in-pr input: ${INPUT_COMMENT_SUMMARY_IN_PR:-} (want always, never, or on-failure)" >&2
    exit 2
    ;;
esac
config_file="${INPUT_CONFIG_FILE:-}"
if [ -n "$config_file" ] && { [ ! -f "$config_file" ] || [ ! -r "$config_file" ]; }; then
  echo "config-file input does not name a readable file: $config_file" >&2
  exit 2
fi

# License entries are SPDX license expressions such as
# "Apache-2.0 WITH LLVM-exception"; exempt dependencies are
# package URLs. An empty entry from a doubled or trailing comma
# is a typo, not an exemption. The expression and package URL
# grammar lives in the helper beside this script.
python3 "$script_dir/check-licenses.py"
