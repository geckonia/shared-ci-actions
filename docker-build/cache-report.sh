#!/usr/bin/env bash
# Report the layer cache scope and save policy for one build
# to the log and the step summary. buildx reports no cache
# hit output, so restore names whether the build read the
# cache-from scope and save names the export policy for
# this ref; a build that neither restores nor exports
# reports save=none, not restore-only;
# the build outcome rides along because a failed build
# exports an unknown share of its layers.
set -euo pipefail

fail() { echo "::error::$*" >&2; exit 2; }

# An explicitly empty input fails like an invalid one below;
# unset takes the action default.
scope=${CACHE_SCOPE-docker}
mode=${CACHE_MODE-max}
write=${CACHE_WRITE-true}
restore_input=${CACHE_RESTORE-true}
save_if_main=${CACHE_SAVE_IF_MAIN-true}
ref=${REF:-unknown}
outcome=${BUILD_OUTCOME:-unknown}

if ! [[ "$scope" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
  fail "invalid cache-scope input: $scope"
fi
case "$mode" in
  max|min) ;;
  *) fail "invalid cache-mode input: $mode" ;;
esac
for value in "$write" "$restore_input" "$save_if_main"; do
  case "$value" in
    true|false) ;;
    *) fail "invalid boolean input: $value" ;;
  esac
done
[ -n "$ref" ] || ref=unknown
[ -n "$outcome" ] || outcome=unknown

if [ "$restore_input" = true ]; then
  restore="cache-from"
else
  restore="none"
fi
if [ "$write" = true ] && { [ "$save_if_main" != true ] \
    || [ "$ref" = refs/heads/main ]; }; then
  if [ "$save_if_main" = true ]; then
    save="export-main"
  else
    save="export-always"
  fi
elif [ "$restore_input" = true ]; then
  save="restore-only"
else
  save="none"
fi

line="cache docker scope=$scope mode=$mode restore=$restore save=$save outcome=$outcome ref=$ref"
echo "$line"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  printf -- '- %s\n' "$line" >> "$GITHUB_STEP_SUMMARY"
fi
