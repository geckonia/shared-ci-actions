#!/usr/bin/env bash
# A scheduled mutants run reports through one tracking issue:
# a failing run opens or updates it, a recovered run closes
# it. Other events are a no-op. Inputs arrive by environment.
set -euo pipefail

title='mutants: scheduled run failing'
label='mutants'

fail() { echo "::error::$*" >&2; exit 1; }

event=${MUTANTS_REPORT_EVENT:-}
[ -n "$event" ] || fail "MUTANTS_REPORT_EVENT is empty"
if [ "$event" != schedule ]; then
  echo "mutants report: event '$event' is not schedule; no issue update"
  exit 0
fi

repo=${MUTANTS_REPORT_REPOSITORY:-}
case "$repo" in
  */*) ;;
  *) fail "repository '$repo' is not owner/name" ;;
esac
case "$repo" in
  ''|/*|*/|*/*/*|*..*|*[!A-Za-z0-9_./-]*)
    fail "repository '$repo' is not owner/name" ;;
esac
run_url=${MUTANTS_REPORT_RUN_URL:-}
case "$run_url" in
  https://*) ;;
  *) fail "run URL '$run_url' is not an https URL" ;;
esac
case "$run_url" in
  *[[:space:]]*|*'('*|*')'*|*'<'*|*'>'*|*'`'*)
    fail "run URL '$run_url' holds a character outside a URL" ;;
esac
attempt=${MUTANTS_REPORT_RUN_ATTEMPT:-}
case "$attempt" in
  ''|*[!0-9]*|0|0?*) fail "run attempt '$attempt' is not a positive integer" ;;
esac
result=${MUTANTS_REPORT_NEEDS_RESULT:-}
case "$result" in
  success|failure|cancelled|skipped) ;;
  *) fail "job result '$result' is not a job result" ;;
esac
counts_dir=${MUTANTS_REPORT_COUNTS_DIR:-}
[ -n "$counts_dir" ] || fail "MUTANTS_REPORT_COUNTS_DIR is empty"
expected=${MUTANTS_REPORT_EXPECTED_SHARDS:-}
case "$expected" in
  ''|[1-9]|[1-9][0-9]*) ;;
  *) fail "expected shard count '$expected' is not a positive integer" ;;
esac
[ -n "${GH_TOKEN:-}" ] || fail "GH_TOKEN is empty"
command -v gh >/dev/null || fail "gh is not on PATH"
command -v jq >/dev/null || fail "jq is not on PATH"

# Missing or malformed counts report as a failing run with the
# counts unavailable, never as a recovery.
counts_ok=1
counts_reason=''
caught=0
missed=0
timeout=0
unviable=0
shard_results=''
failing_result=0
if [ ! -d "$counts_dir" ]; then
  counts_ok=0
  counts_reason='the count directory is missing'
else
  shopt -s nullglob
  count_files=("$counts_dir"/mutants-counts-*.txt)
  shopt -u nullglob
  if [ "${#count_files[@]}" -eq 0 ]; then
    counts_ok=0
    counts_reason='no shard count files were downloaded'
  elif [ -n "$expected" ] && [ "${#count_files[@]}" -ne "$expected" ]; then
    counts_ok=0
    counts_reason="expected $expected shard count files, found ${#count_files[@]}"
  else
    for count_file in "${count_files[@]}"; do
      base=${count_file##*/}
      shard=${base#mutants-counts-}
      shard=${shard%.txt}
      case "$shard" in
        ''|*[!0-9]*|0?*)
          counts_ok=0
          counts_reason='a shard count file name is malformed'
          ;;
      esac
      if [ "$counts_ok" -eq 1 ] && [ -n "$expected" ] \
          && [ "$shard" -ge "$expected" ]; then
        counts_ok=0
        counts_reason='a shard count file is outside the expected shard range'
      fi
      if [ "$counts_ok" -eq 1 ] \
          && { [ ! -f "$count_file" ] || [ -L "$count_file" ]; }; then
        counts_ok=0
        counts_reason="the shard $shard count file is not a regular file"
      fi
      if [ "$counts_ok" -eq 0 ]; then
        break
      fi
      seen=' '
      while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
          caught=*|missed=*|timeout=*|unviable=*|result=*) ;;
          *) counts_ok=0; break ;;
        esac
        key=${line%%=*}
        value=${line#*=}
        case "$seen" in
          *" $key "*) counts_ok=0; break ;;
        esac
        seen="$seen$key "
        if [ "$key" = result ]; then
          # The per-shard result names a cap refusal in the
          # issue; its counts are zero. The line is optional:
          # without it the counts alone decide.
          case "$value" in
            caught|survivors|timeouts|survivors-and-timeouts|\
            baseline-failed|tool-failed|no-scope|budget-exceeded) ;;
            *) counts_ok=0; break ;;
          esac
          shard_results="$shard_results $value"
          case "$value" in
            caught|no-scope) ;;
            *) failing_result=1 ;;
          esac
          continue
        fi
        case "$value" in
          0|[1-9]|[1-9][0-9]*) ;;
          *) counts_ok=0; break ;;
        esac
        if [ "${#value}" -gt 9 ]; then
          counts_ok=0
          break
        fi
        case "$key" in
          caught) caught=$((caught + value)) ;;
          missed) missed=$((missed + value)) ;;
          timeout) timeout=$((timeout + value)) ;;
          unviable) unviable=$((unviable + value)) ;;
        esac
      done <"$count_file"
      if [ "$counts_ok" -eq 1 ]; then
        for key in caught missed timeout unviable; do
          case "$seen" in
            *" $key "*) ;;
            *) counts_ok=0 ;;
          esac
        done
      fi
      if [ "$counts_ok" -eq 0 ]; then
        counts_reason="the shard $shard count file is malformed"
        break
      fi
    done
  fi
fi

failing=0
if [ "$result" != success ] || [ "$counts_ok" -eq 0 ] \
    || [ "$missed" -gt 0 ] || [ "$timeout" -gt 0 ] \
    || [ "$failing_result" -eq 1 ]; then
  failing=1
fi

if [ "$counts_ok" -eq 1 ]; then
  counts_line="caught $caught, missed $missed, timeout $timeout, unviable $unviable"
else
  counts_line="unavailable ($counts_reason)"
fi
if [ "$failing" -eq 1 ]; then
  headline='Scheduled mutants run failed.'
else
  headline='Scheduled mutants run recovered.'
fi
results_line=''
if [ "$counts_ok" -eq 1 ] && [ -n "$shard_results" ]; then
  for name in caught survivors timeouts survivors-and-timeouts \
      baseline-failed tool-failed no-scope budget-exceeded; do
    n=0
    for value in $shard_results; do
      if [ "$value" = "$name" ]; then n=$((n + 1)); fi
    done
    if [ "$n" -gt 0 ]; then
      results_line="${results_line:+$results_line, }$name x$n"
    fi
  done
fi
body=$(printf '%s\n\n- Run: %s (attempt %s)\n- Job result: %s\n- Counts: %s\n' \
  "$headline" "$run_url" "$attempt" "$result" "$counts_line")
if [ -n "$results_line" ]; then
  body=$(printf '%s\n- Shard results: %s\n' "$body" "$results_line")
fi

# --force makes label creation idempotent; the report owns the
# label name, colour and description.
gh label create "$label" --repo "$repo" --force \
  --color b60205 --description 'Scheduled mutants run failing' >/dev/null
issues_json=$(gh issue list --repo "$repo" --state open \
  --label "$label" --limit 1000 --json number,title)
numbers=$(printf '%s' "$issues_json" | jq -r --arg title "$title" \
  '[.[] | select(.title == $title) | .number] | sort | .[]')
for number in $numbers; do
  case "$number" in
    ''|*[!0-9]*) fail "issue number '$number' is not a number" ;;
  esac
done

if [ "$failing" -eq 1 ]; then
  first=''
  for number in $numbers; do
    first=$number
    break
  done
  if [ -n "$first" ]; then
    gh issue comment "$first" --repo "$repo" --body "$body"
    echo "mutants report: commented on tracking issue #$first"
  else
    gh issue create --repo "$repo" --title "$title" \
      --label "$label" --body "$body"
    echo "mutants report: opened the tracking issue"
  fi
  echo "mutants report: the scheduled run is failing" >&2
  exit 1
fi

for number in $numbers; do
  gh issue comment "$number" --repo "$repo" --body "$body"
  gh issue close "$number" --repo "$repo" --reason completed
  echo "mutants report: closed tracking issue #$number"
done
echo "mutants report: the scheduled run succeeded"
