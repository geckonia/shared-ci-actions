#!/usr/bin/env bash
# Validate docker-build inputs before buildx runs: push needs
# tags, the cache scope names one cache generation, and the
# Dockerfile must exist.
set -euo pipefail

case "${INPUT_PUSH:-false}" in
  true|false) ;;
  *)
    echo "invalid push input: ${INPUT_PUSH:-} (want true or false)" >&2
    exit 2
    ;;
esac
case "${INPUT_PROVENANCE:-false}" in
  true|false) ;;
  *)
    echo "invalid provenance input: ${INPUT_PROVENANCE:-}" >&2
    exit 2
    ;;
esac
if [ "${INPUT_PUSH:-false}" = true ]; then
  case "${INPUT_TAGS:-}" in
    *[![:space:]]*) ;;
    *)
      echo "tags is empty but push is true" >&2
      exit 2
      ;;
  esac
fi
if ! [[ "${INPUT_CACHE_SCOPE:-docker}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
  echo "invalid cache-scope input: ${INPUT_CACHE_SCOPE:-}" >&2
  exit 2
fi
if [ -n "${INPUT_PLATFORMS:-}" ] \
  && ! [[ "${INPUT_PLATFORMS}" =~ ^[A-Za-z0-9_./-]+(,[[:space:]]*[A-Za-z0-9_./-]+)*$ ]]; then
  echo "invalid platforms input: ${INPUT_PLATFORMS}" >&2
  exit 2
fi
context="${INPUT_CONTEXT:-.}"
dockerfile="${INPUT_FILE:-$context/Dockerfile}"
if [ ! -f "$dockerfile" ]; then
  echo "Dockerfile not found: $dockerfile" >&2
  exit 2
fi
