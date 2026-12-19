#!/usr/bin/env bash
# Validate attest-provenance inputs before the upstream action.
set -euo pipefail
fail() { echo "::error::$*" >&2; exit 1; }
case "${PUSH_TO_REGISTRY:-false}" in
  true|false) ;;
  *) fail "push-to-registry must be true or false" ;;
esac
if [ -n "${SUBJECT_PATH:-}" ] && { [ -n "${SUBJECT_NAME:-}" ] || [ -n "${SUBJECT_DIGEST:-}" ]; }; then
  fail "subject-path and subject-name/subject-digest are alternatives"
fi
if [ "${PUSH_TO_REGISTRY:-false}" = true ] && [ -z "${SUBJECT_NAME:-}" ]; then
  fail "push-to-registry needs subject-name/subject-digest"
fi
if [ -z "${SUBJECT_PATH:-}" ]; then
  if [ -z "${SUBJECT_NAME:-}" ] || [ -z "${SUBJECT_DIGEST:-}" ]; then
    fail "subject-path, or subject-name with subject-digest, is required"
  fi
  case "$SUBJECT_DIGEST" in
    sha256:*) ;;
    *) fail "subject-digest must start with sha256:" ;;
  esac
  hex=${SUBJECT_DIGEST#sha256:}
  case "$hex" in
    *[!0-9a-f]*|"") fail "subject-digest is not sha256 hex" ;;
  esac
  [ "${#hex}" -eq 64 ] || fail "subject-digest is not 64 hex digits"
fi
