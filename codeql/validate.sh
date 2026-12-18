#!/usr/bin/env bash
# Validate codeql action inputs before CodeQL init runs. An unknown
# language or build mode fails here with the accepted values named,
# instead of inside the CodeQL bundle download.
set -euo pipefail

case "${INPUT_LANGUAGE:-}" in
  actions|c-cpp|csharp|go|java-kotlin|javascript-typescript|python|ruby|rust|swift) ;;
  *)
    echo "invalid language input: ${INPUT_LANGUAGE:-} (want a CodeQL language)" >&2
    exit 2
    ;;
esac
case "${INPUT_BUILD_MODE:-}" in
  none|autobuild|manual) ;;
  *)
    echo "invalid build-mode input: ${INPUT_BUILD_MODE:-} (want none, autobuild, or manual)" >&2
    exit 2
    ;;
esac
case "${INPUT_UPLOAD:-}" in
  true|false) ;;
  *)
    echo "invalid upload input: ${INPUT_UPLOAD:-} (want true or false)" >&2
    exit 2
    ;;
esac
queries="${INPUT_QUERIES:-}"
if [ -n "$queries" ] && ! [[ "$queries" =~ ^[A-Za-z0-9_./+,-]+$ ]]; then
  echo "invalid queries input: $queries" >&2
  exit 2
fi
