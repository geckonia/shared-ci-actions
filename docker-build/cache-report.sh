#!/usr/bin/env bash
# Report the layer cache scope and save policy for one build
# to the log and the step summary. buildx reports no cache
# hit output, so restore names the cache-from scope the
# build read and save names the export policy for this ref;
# the build outcome rides along because a failed build
# exports an unknown share of its layers.
set -euo pipefail

fail() { echo "::error::$*" >&2; exit 2; }

scope=${CACHE_SCOPE:-docker}
mode=${CACHE_MODE:-max}
write=${CACHE_WRITE:-true}
save_if_main=${CACHE_SAVE_IF_MAIN:-true}
ref=${REF:-unknown}
outcome=${BUILD_OUTCOME:-unknown}

if ! [[ "$scope" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
  fail "invalid cache-scope input: $scope"
fi
case "$mode" in
  max|min) ;;
  *) fail "invalid cache-mode input: $mode" ;;
esac
for value in "$write" "$save_if_main"; do
  case "$value" in
    true|false) ;;
    *) fail "invalid boolean input: $value" ;;
  esac
done
[ -n "$ref" ] || ref=unknown
[ -n "$outcome" ] || outcome=unknown

if [ "$write" != true ]; then
  save="restore-only"
elif [ "$save_if_main" = true ]; then
  if [ "$ref" = refs/heads/main ]; then
    save="export-main"
  else
    save="restore-only"
  fi
else
  save="export-always"
fi

line="cache docker scope=$scope mode=$mode restore=cache-from save=$save outcome=$outcome ref=$ref"
echo "$line"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  printf -- '- %s\n' "$line" >> "$GITHUB_STEP_SUMMARY"
fi
