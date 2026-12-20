#!/usr/bin/env bash
# Validate docker-build inputs before buildx runs: push needs
# tags, the cache scope names one cache generation, and the
# Dockerfile must exist. An explicitly empty push, provenance,
# cache-scope, or context fails: the action forwards the raw
# value to build-push-action, where empty is not the default.
# An unset variable takes the action default, for standalone
# runs of this script.
set -euo pipefail

push="${INPUT_PUSH-false}"
case "$push" in
  true|false) ;;
  *)
    echo "invalid push input: $push (want true or false)" >&2
    exit 2
    ;;
esac
provenance="${INPUT_PROVENANCE-false}"
case "$provenance" in
  true|false) ;;
  *)
    echo "invalid provenance input: $provenance (want true or false)" >&2
    exit 2
    ;;
esac
if [ "$push" = true ]; then
  case "${INPUT_TAGS:-}" in
    *[![:space:]]*) ;;
    *)
      echo "tags is empty but push is true" >&2
      exit 2
      ;;
  esac
fi
cache_scope="${INPUT_CACHE_SCOPE-docker}"
if ! [[ "$cache_scope" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
  echo "invalid cache-scope input: $cache_scope" >&2
  exit 2
fi
# A platform is os[/arch[/variant]]: one to three non-empty
# segments, comma separated.
platform='[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+){0,2}'
if [ -n "${INPUT_PLATFORMS:-}" ] \
  && ! [[ "${INPUT_PLATFORMS}" =~ ^${platform}(,[[:space:]]*${platform})*$ ]]; then
  echo "invalid platforms input: ${INPUT_PLATFORMS}" >&2
  exit 2
fi
context="${INPUT_CONTEXT-.}"
if [ -z "$context" ] || [ ! -d "$context" ]; then
  echo "context input does not name a directory: $context" >&2
  exit 2
fi
dockerfile="${INPUT_FILE:-$context/Dockerfile}"
if [ ! -f "$dockerfile" ]; then
  echo "Dockerfile not found: $dockerfile" >&2
  exit 2
fi
