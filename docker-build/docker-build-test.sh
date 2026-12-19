#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$tmp/context"
printf 'FROM scratch\n' > "$tmp/context/Dockerfile"

INPUT_CONTEXT="$tmp/context" bash "$here/validate.sh" > /dev/null \
  || fail "valid inputs"
INPUT_CONTEXT="$tmp/context" INPUT_PUSH=true INPUT_TAGS='example/tool:latest' \
  bash "$here/validate.sh" > /dev/null || fail "push with tags"
for bad in \
  "INPUT_CONTEXT=$tmp/context INPUT_PUSH=yes" \
  "INPUT_CONTEXT=$tmp/context INPUT_PUSH=true" \
  "INPUT_CONTEXT=$tmp/context INPUT_CACHE_SCOPE=bad/scope" \
  "INPUT_CONTEXT=$tmp/missing" \
  "INPUT_CONTEXT=$tmp/context INPUT_PLATFORMS=linux/amd64;rm"; do
  # shellcheck disable=SC2086
  if env $bad bash "$here/validate.sh" > /dev/null 2>&1; then
    fail "accepted: $bad"
  fi
done

# An explicitly empty input is a caller typo, not the default:
# the action forwards the raw value to build-push-action.
for bad in \
  "INPUT_CONTEXT=$tmp/context INPUT_PUSH=" \
  "INPUT_CONTEXT=$tmp/context INPUT_PROVENANCE=" \
  "INPUT_CONTEXT=$tmp/context INPUT_CACHE_SCOPE=" \
  "INPUT_CONTEXT= INPUT_FILE=$tmp/context/Dockerfile" \
  "INPUT_CONTEXT=$tmp/context/Dockerfile INPUT_FILE=$tmp/context/Dockerfile"; do
  # shellcheck disable=SC2086
  if env $bad bash "$here/validate.sh" > /dev/null 2>&1; then
    fail "accepted: $bad"
  fi
done

echo "docker-build tests passed"
