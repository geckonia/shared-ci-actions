#!/usr/bin/env bash
# Validate typos action inputs. An isolated value other than true
# or false fails here instead of silently checking with implicit
# configuration, and a named config file must exist.
set -euo pipefail

case "${INPUT_ISOLATED:-}" in
  true|false) ;;
  *)
    echo "invalid isolated input: ${INPUT_ISOLATED:-} (want true or false)" >&2
    exit 2
    ;;
esac
config="${INPUT_CONFIG:-}"
if [ -n "$config" ] && { [ ! -f "$config" ] || [ ! -r "$config" ]; }; then
  echo "config input does not name a readable file: $config" >&2
  exit 2
fi
