#!/usr/bin/env bash
# Aggregate needed-job results for an always-run gate job:
# success and skipped pass, failure, cancelled, and
# abandoned fail, an unknown or empty result fails. The gate job is the required
# status check; heavy jobs behind paths-filter may skip
# without leaving the required check pending.
#
# An infra-results leg is a continue-on-error job whose
# runner may never acquire it. A cancelled or abandoned
# result, or a cancelled checks outcome from a leg the
# runner stopped,
# means the checks did not finish: the gate passes with a
# warning naming the leg. An outcome of failure means the
# checks ran and failed and fails the gate, as does a
# failure result from a leg wired without
# continue-on-error. A success result with a skipped or
# empty outcome means the runner acquired the job but the
# checks never ran or the outcome wiring broke, and fails.
# An unknown, repeated, malformed, or impossible entry
# fails closed.
set -euo pipefail

results=$(printf '%s' "${INPUT_RESULTS:-}" | tr ',\n\t' '   ')
read -r -a entries <<< "$results"
if [ "${#entries[@]}" -eq 0 ]; then
  echo "results input is empty" >&2
  exit 2
fi
failed=0
for entry in "${entries[@]}"; do
  case "$entry" in
    success|skipped) echo "ok: $entry" ;;
    failure|cancelled|abandoned)
      echo "gate: needed job result is $entry" >&2
      failed=1
      ;;
    *)
      echo "unknown job result: $entry" >&2
      exit 2
      ;;
  esac
done

# warn_leg name result outcome phrase detail: the annotation
# and the step summary carry the same phrase, so a leg
# cancelled after its checks passed never reads as a leg
# that did not run, and neither channel is skipped.
warn_leg() {
  echo "::warning title=$1 $4::$1 result=$2 outcome=${3:-empty}$5"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf '%s\n' "- warning: $1 $4 (result=$2, outcome=${3:-empty})" \
      >> "$GITHUB_STEP_SUMMARY" \
      || echo "::warning::could not write the step summary" >&2
  fi
}

infra=$(printf '%s' "${INPUT_INFRA_RESULTS:-}" | tr ',\n\t' '   ')
read -r -a infra_entries <<< "$infra"
if [ "${#infra_entries[@]}" -eq 0 ] && [ -n "${INPUT_INFRA_RESULTS:-}" ]; then
  case "$INPUT_INFRA_RESULTS" in
    *[![:space:]]*)
      echo "infra-results input names no leg" >&2
      exit 2
      ;;
  esac
fi
seen=" "
# The count guard keeps an empty infra list off the array
# expansion, which bash 3.2 rejects under set -u.
if [ "${#infra_entries[@]}" -gt 0 ]; then
  for entry in "${infra_entries[@]}"; do
    case "$entry" in
      *=*:*) ;;
      *)
        echo "malformed infra result: $entry" >&2
        exit 2
        ;;
    esac
    name=${entry%%=*}
    rest=${entry#*=}
    result=${rest%%:*}
    outcome=${rest#*:}
    case "$name" in
      ''|*[!A-Za-z0-9_-]*)
        echo "malformed infra result name: $entry" >&2
        exit 2
        ;;
    esac
    case "$seen" in
      *" $name "*)
        echo "repeated infra result: $name" >&2
        exit 2
        ;;
    esac
    seen="$seen$name "
    case "$result" in
      success|failure|cancelled|skipped|abandoned) ;;
      *)
        echo "unknown infra job result: $entry" >&2
        exit 2
        ;;
    esac
    case "$outcome" in
      success|failure|cancelled|skipped|'') ;;
      *)
        echo "unknown infra checks outcome: $entry" >&2
        exit 2
        ;;
    esac
    if [ "$result" = skipped ] && [ -n "$outcome" ]; then
      echo "impossible infra result: $entry" >&2
      exit 2
    elif [ "$outcome" = failure ]; then
      echo "gate: $name checks ran and failed" >&2
      failed=1
    elif [ "$result" = failure ]; then
      echo "gate: $name leg failed" >&2
      failed=1
    elif [ "$result" = success ] && [ "$outcome" = success ]; then
      echo "ok: $name"
    elif [ "$result" = skipped ] && [ -z "$outcome" ]; then
      echo "ok: $name skipped"
    elif [ "$result" = success ] && [ "$outcome" = cancelled ]; then
      warn_leg "$name" "$result" "$outcome" 'did not run' \
        '; the checks did not finish on this leg'
    elif [ "$result" = cancelled ] || [ "$result" = abandoned ]; then
      case "$outcome" in
        cancelled|skipped|'')
          warn_leg "$name" "$result" "$outcome" 'did not run' \
            '; the checks did not finish on this leg'
          ;;
        success)
          warn_leg "$name" "$result" "$outcome" \
            'ended after checks passed' ''
          ;;
        *) exit 2 ;;
      esac
    elif [ "$result" = success ]; then
      echo "gate: $name runner acquired the job but the checks outcome is ${outcome:-empty}" >&2
      failed=1
    else
      echo "impossible infra result: $entry" >&2
      exit 2
    fi
  done
fi
exit "$failed"
