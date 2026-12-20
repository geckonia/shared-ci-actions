#!/usr/bin/env bash
# Report one job cache restore result and save policy to the
# log and the step summary. The save runs in the cache action
# post step, after this report, so the save field names the
# policy for this ref, not a saved size. A cache-hit of false
# covers a partial restore and a full miss alike: the cache
# action output does not separate them.
set -euo pipefail

fail() { echo "::error::$*" >&2; exit 2; }

cache=${CACHE:-true}
cache_hit=${CACHE_HIT:-}
cache_outcome=${CACHE_OUTCOME:-}
shared_key=${SHARED_KEY:-unknown}
ref=${REF:-unknown}
save_if_main=${CACHE_SAVE_IF_MAIN:-true}
restore_only=${CACHE_RESTORE_ONLY:-false}
sccache=${SCCACHE:-false}

for value in "$cache" "$save_if_main" "$restore_only" "$sccache"; do
  case "$value" in
    true|false) ;;
    *) fail "invalid boolean input: $value" ;;
  esac
done
case "$cache_hit" in
  ""|true|false) ;;
  *) fail "invalid cache-hit value: $cache_hit" ;;
esac
[ -n "$shared_key" ] || shared_key=unknown
[ -n "$ref" ] || ref=unknown

if [ "$cache" != true ]; then
  restore=off
  save=none
else
  case "$cache_outcome" in
    success)
      if [ "$cache_hit" = true ]; then
        restore=hit
      else
        restore="miss-or-partial"
      fi
      ;;
    skipped)
      case "$ref" in
        refs/tags/*) restore="skipped-tag" ;;
        *) restore="skipped-not-run" ;;
      esac
      ;;
    "") restore=unknown ;;
    *) restore="outcome-$cache_outcome" ;;
  esac
  case "$cache_outcome" in
    success) ;;
    skipped)
      # The cache step is gated off on tags; name that
      # policy instead of a plain none.
      case "$ref" in
        refs/tags/*) save="none-tag" ;;
        *) save=none ;;
      esac
      ;;
    # The cache step itself did not complete, so its post
    # step saves nothing whatever the policy for the ref is.
    *) save=none ;;
  esac
  if [ -z "${save:-}" ]; then
  case "$ref" in
    refs/tags/*) save="none-tag" ;;
    *)
      if [ "$restore_only" = true ]; then
        save="restore-only"
      elif [ "$save_if_main" = true ]; then
        if [ "$ref" = refs/heads/main ]; then
          save="save-main"
        else
          save="restore-only"
        fi
      else
        save="save-always"
      fi
      ;;
  esac
  fi
fi

line="cache rust shared-key=$shared_key restore=$restore save=$save ref=$ref"
echo "$line"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  printf -- '- %s\n' "$line" >> "$GITHUB_STEP_SUMMARY"
fi

if [ "$sccache" = true ]; then
  # sccache reads and writes per object during the compile;
  # there is no restore or save step to report a hit for.
  # This report also runs when validation or install failed
  # before sccache existed; claim per-object only when the
  # binary is actually there.
  if command -v sccache > /dev/null; then
    line="cache sccache backend=github-actions restore=per-object save=per-object ref=$ref"
  else
    line="cache sccache backend=github-actions restore=skipped-not-run save=none ref=$ref"
  fi
  echo "$line"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf -- '- %s\n' "$line" >> "$GITHUB_STEP_SUMMARY"
  fi
  if command -v sccache > /dev/null; then
    sccache --show-stats || true
  fi
fi
