#!/usr/bin/env bash
# Validate dependency-review action inputs. A severity or comment
# mode typo fails here instead of silently widening the check.
# Empty severity and comment inputs are valid: they leave the
# config-file value, or the upstream default, in force.
set -euo pipefail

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

# License entries are SPDX identifiers or expressions such as
# "Apache-2.0 WITH LLVM-exception". An empty entry from a doubled
# or trailing comma is a typo, not an exemption.
allow_licenses="${INPUT_ALLOW_LICENSES:-}"
if [ -n "$allow_licenses" ]; then
  case "$allow_licenses" in
    ,*|*,|*,,*)
      echo "invalid allow-licenses input: $allow_licenses (empty entry)" >&2
      exit 2
      ;;
  esac
  IFS=',' read -r -a license_entries <<< "$allow_licenses"
  for entry in "${license_entries[@]}"; do
    entry="${entry#"${entry%%[![:space:]]*}"}"
    entry="${entry%"${entry##*[![:space:]]}"}"
    license_re='^[A-Za-z0-9(][A-Za-z0-9.+()[:space:]-]*$'
    if ! [[ "$entry" =~ $license_re ]]; then
      echo "invalid allow-licenses entry: $entry" >&2
      exit 2
    fi
  done
fi

# Exempt dependencies are package URLs.
allow_dependencies="${INPUT_ALLOW_DEPENDENCIES_LICENSES:-}"
if [ -n "$allow_dependencies" ]; then
  case "$allow_dependencies" in
    ,*|*,|*,,*)
      echo "invalid allow-dependencies-licenses input: $allow_dependencies (empty entry)" >&2
      exit 2
      ;;
  esac
  IFS=',' read -r -a dependency_entries <<< "$allow_dependencies"
  for entry in "${dependency_entries[@]}"; do
    entry="${entry#"${entry%%[![:space:]]*}"}"
    entry="${entry%"${entry##*[![:space:]]}"}"
    purl_re='^pkg:[A-Za-z0-9][A-Za-z0-9_./@%+?=#&~-]*$'
    if ! [[ "$entry" =~ $purl_re ]]; then
      echo "invalid allow-dependencies-licenses entry: $entry (want a package URL)" >&2
      exit 2
    fi
  done
fi
