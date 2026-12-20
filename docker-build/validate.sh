#!/usr/bin/env bash
# Validate docker-build inputs before buildx runs: push and
# load need tags, load takes one platform and no push, the
# cache scope names one cache generation, and the Dockerfile
# must exist. An explicitly empty push, load, provenance,
# cache-scope, cache-mode, cache-write, cache-restore,
# cache-save-if-main,
# or context fails: the action forwards the raw value to
# build-push-action, where empty is not the default.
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
load="${INPUT_LOAD-false}"
case "$load" in
  true|false) ;;
  *)
    echo "invalid load input: $load (want true or false)" >&2
    exit 2
    ;;
esac
cache_mode="${INPUT_CACHE_MODE-max}"
case "$cache_mode" in
  max|min) ;;
  *)
    echo "invalid cache-mode input: $cache_mode (want max or min)" >&2
    exit 2
    ;;
esac
cache_write="${INPUT_CACHE_WRITE-true}"
case "$cache_write" in
  true|false) ;;
  *)
    echo "invalid cache-write input: $cache_write (want true or false)" >&2
    exit 2
    ;;
esac
cache_restore="${INPUT_CACHE_RESTORE-true}"
case "$cache_restore" in
  true|false) ;;
  *)
    echo "invalid cache-restore input: $cache_restore (want true or false)" >&2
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
if [ "$push" = true ] && [ "$load" = true ]; then
  echo "push and load are both true: publish from the registry or load for smoke steps, not both" >&2
  exit 2
fi
if [ "$push" = true ] || [ "$load" = true ]; then
  case "${INPUT_TAGS:-}" in
    *[![:space:]]*) ;;
    *)
      echo "tags is empty but push or load is true" >&2
      exit 2
      ;;
  esac
fi
# The docker exporter loads one platform; a multi-platform
# load would silently drop legs, so it fails here instead.
if [ "$load" = true ]; then
  case "${INPUT_PLATFORMS:-}" in
    *,*)
      echo "load is true but platforms names more than one platform: ${INPUT_PLATFORMS}" >&2
      exit 2
      ;;
  esac
fi
cache_scope="${INPUT_CACHE_SCOPE-docker}"
if ! [[ "$cache_scope" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
  echo "invalid cache-scope input: $cache_scope" >&2
  exit 2
fi
cache_save_if_main="${INPUT_CACHE_SAVE_IF_MAIN-true}"
case "$cache_save_if_main" in
  true|false) ;;
  *)
    echo "invalid cache-save-if-main input: $cache_save_if_main (want true or false)" >&2
    exit 2
    ;;
esac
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
