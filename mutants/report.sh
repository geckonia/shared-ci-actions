#!/usr/bin/env bash
# A scheduled mutants run reports through one tracking issue.
# The issue body carries the latest report and the unresolved
# shard set: a failing virtual shard stays unresolved until
# that shard runs clean, so a clean window never closes the
# issue for a survivor in another window. A whole-scope
# clean run, or a full clean tile of one slicing, clears
# every entry. Other events are a no-op. Inputs
# arrive by environment.
set -euo pipefail

title='mutants: scheduled run failing'
label='mutants'

fail() { echo "::error::$*" >&2; exit 1; }

# Canonical decimal only: a glob suffix would let 41x through
# as a number, and arithmetic on it silently sums to zero.
is_canonical_uint() {
  [[ $1 =~ ^(0|[1-9][0-9]*)$ ]] && [ "${#1}" -le 9 ]
}

# The unresolved set is a space-wrapped token list. A token is
# a virtual shard (index/virtual-count), whole (a failing
# whole-scope run), or unknown (a run whose window could not
# be identified, or an issue body with no readable marker).
# Whole and unknown clear on a whole-scope clean run, or
# when clean windows tile every virtual shard of one slicing:
# the whole scope has then run clean shard by shard. The
# clean coverage set records those passing virtual shards;
# a scope change that changes the virtual count strands an
# older entry until such a tile or a whole-scope clean run.
unresolved=' '
coverage=' '
set_contains() {
  case "$unresolved" in
    *" $1 "*) return 0 ;;
    *) return 1 ;;
  esac
}
set_add() {
  set_contains "$1" || unresolved="$unresolved$1 "
}
set_remove() {
  local kept=' ' token
  for token in $unresolved; do
    [ "$token" = "$1" ] || kept="$kept$token "
  done
  unresolved=$kept
}
cov_contains() {
  case "$coverage" in
    *" $1 "*) return 0 ;;
    *) return 1 ;;
  esac
}
cov_add() {
  cov_contains "$1" || coverage="$coverage$1 "
}
cov_remove() {
  local kept=' ' token
  for token in $coverage; do
    [ "$token" = "$1" ] || kept="$kept$token "
  done
  coverage=$kept
}
# Tokens in marker order: virtual shards by virtual count and
# index, then whole, then unknown.
sorted_tokens() {
  local token index virtual
  for token in $1; do
    case "$token" in
      whole) printf '1 %s\n' "$token" ;;
      unknown) printf '2 %s\n' "$token" ;;
      */*)
        index=${token%%/*}; virtual=${token##*/}
        printf '0%010d%010d %s\n' "$virtual" "$index" "$token"
        ;;
    esac
  done | LC_ALL=C sort | cut -d' ' -f2-
}
token_csv() {
  local tokens='' token
  while IFS= read -r token; do
    [ -n "$token" ] || continue
    tokens="${tokens:+$tokens,}$token"
  done <<<"$(sorted_tokens "$1")"
  printf '%s' "$tokens"
}
marker_line() {
  local tokens clean
  tokens=$(token_csv "$unresolved")
  clean=$(token_csv "$coverage")
  if [ -n "$clean" ]; then
    printf '<!-- mutants-unresolved: %s; clean: %s -->' \
      "${tokens:-none}" "$clean"
  else
    printf '<!-- mutants-unresolved: %s -->' "${tokens:-none}"
  fi
}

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
if [ -n "$expected" ] \
    && { ! is_canonical_uint "$expected" || [ "$expected" -eq 0 ]; }; then
  fail "expected shard count '$expected' is not a positive integer"
fi
[ -n "${GH_TOKEN:-}" ] || fail "GH_TOKEN is empty"
command -v gh >/dev/null || fail "gh is not on PATH"
command -v jq >/dev/null || fail "jq is not on PATH"

# A window value names the virtual shards one run covers, in
# matrix order: index,index,.../virtual-count. The entry
# count equals the shard count and stays below the virtual
# count, because rotation selects a window only when the
# virtual shards outnumber the matrix shards.
window_list=()
window_virtual=''
validate_window() {
  local value=$1 entries entry seen=' '
  [[ $value =~ ^[0-9]+(,[0-9]+)*/[0-9]+$ ]] || return 1
  entries=${value%/*}
  window_virtual=${value##*/}
  is_canonical_uint "$window_virtual" || return 1
  [ "$window_virtual" -ge 2 ] || return 1
  window_list=()
  local old_ifs=$IFS
  IFS=,
  # shellcheck disable=SC2206
  window_list=($entries)
  IFS=$old_ifs
  [ "${#window_list[@]}" -eq "$2" ] || return 1
  [ "$window_virtual" -gt "${#window_list[@]}" ] || return 1
  for entry in "${window_list[@]}"; do
    is_canonical_uint "$entry" || return 1
    [ "$entry" -lt "$window_virtual" ] || return 1
    case "$seen" in
      *" $entry "*) return 1 ;;
    esac
    seen="$seen$entry "
  done
}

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
rotation=''
window=''
rotation_files=0
window_files=0
count_file_count=0
max_shard=-1
shard_states=''
if [ ! -d "$counts_dir" ]; then
  counts_ok=0
  counts_reason='the count directory is missing'
else
  shopt -s nullglob
  count_files=("$counts_dir"/mutants-counts-*.txt)
  shopt -u nullglob
  count_file_count=${#count_files[@]}
  if [ "$count_file_count" -eq 0 ]; then
    counts_ok=0
    counts_reason='no shard count files were downloaded'
  elif [ -n "$expected" ] && [ "$count_file_count" -ne "$expected" ]; then
    counts_ok=0
    counts_reason="expected $expected shard count files, found $count_file_count"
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
      if [ "$counts_ok" -eq 1 ] && [ "${#shard}" -gt 9 ]; then
        counts_ok=0
        counts_reason='a shard count file name is malformed'
      fi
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
      [ "$shard" -gt "$max_shard" ] && max_shard=$shard
      file_missed=0
      file_timeout=0
      file_result=''
      seen=' '
      while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
          caught=*|missed=*|timeout=*|unviable=*|result=*|rotation=*|window=*) ;;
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
          file_result=$value
          shard_results="$shard_results $value"
          case "$value" in
            caught|no-scope) ;;
            *) failing_result=1 ;;
          esac
          continue
        fi
        if [ "$key" = rotation ]; then
          # The rotation and window name the slice the counts
          # cover. Every shard of a run carries the same pair,
          # or no shard carries either: a whole-scope run
          # writes neither line.
          is_canonical_uint "$value" || { counts_ok=0; break; }
          if [ -n "$rotation" ] && [ "$rotation" != "$value" ]; then
            counts_ok=0
            break
          fi
          rotation=$value
          continue
        fi
        if [ "$key" = window ]; then
          validate_window "$value" "$count_file_count" \
            || { counts_ok=0; break; }
          if [ -n "$window" ] && [ "$window" != "$value" ]; then
            counts_ok=0
            break
          fi
          window=$value
          continue
        fi
        is_canonical_uint "$value" || { counts_ok=0; break; }
        case "$key" in
          caught) caught=$((caught + value)) ;;
          missed)
            missed=$((missed + value)); file_missed=$value ;;
          timeout)
            timeout=$((timeout + value)); file_timeout=$value ;;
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
      case "$seen" in
        *' rotation '*) rotation_files=$((rotation_files + 1)) ;;
      esac
      case "$seen" in
        *' window '*) window_files=$((window_files + 1)) ;;
      esac
      # A shard passes only on clean counts with a caught or
      # no-scope result, or clean counts alone on a successful
      # job. Clean counts with no result on a failed job prove
      # nothing about that shard.
      if [ "$file_missed" -gt 0 ] || [ "$file_timeout" -gt 0 ]; then
        shard_state=fail
      else
        case "$file_result" in
          caught|no-scope) shard_state=pass ;;
          '') [ "$result" = success ] && shard_state=pass \
            || shard_state=unproven ;;
          *) shard_state=fail ;;
        esac
      fi
      shard_states="$shard_states $shard:$shard_state"
    done
    # All shards supply the rotation/window pair or all omit
    # it, and the matrix indices address the window entries.
    if [ "$counts_ok" -eq 1 ] && {
      { [ "$rotation_files" -ne 0 ] \
        && [ "$rotation_files" -ne "$count_file_count" ]; } \
      || { [ "$window_files" -ne 0 ] \
        && [ "$window_files" -ne "$count_file_count" ]; } \
      || { [ "$rotation_files" -eq 0 ] && [ "$window_files" -ne 0 ]; } \
      || { [ "$rotation_files" -ne 0 ] && [ "$window_files" -eq 0 ]; } \
      || { [ "$window_files" -ne 0 ] \
        && [ "$max_shard" -ge "$count_file_count" ]; }
    }; then
      counts_ok=0
      counts_reason='shard count files disagree on the slice window'
    fi
  fi
fi

failing=0
if [ "$result" != success ] || [ "$counts_ok" -eq 0 ] \
    || [ "$missed" -gt 0 ] || [ "$timeout" -gt 0 ] \
    || [ "$failing_result" -eq 1 ]; then
  failing=1
fi

# --force makes label creation idempotent; the report owns the
# label name, colour and description.
gh label create "$label" --repo "$repo" --force \
  --color b60205 --description 'Scheduled mutants run failing' >/dev/null
issues_json=$(gh issue list --repo "$repo" --state open \
  --label "$label" --limit 1000 --json number,title,body)
numbers=$(printf '%s' "$issues_json" | jq -r --arg title "$title" \
  '[.[] | select(.title == $title) | .number] | sort | .[]')
for number in $numbers; do
  case "$number" in
    ''|*[!0-9]*) fail "issue number '$number' is not a number" ;;
  esac
done

# The unresolved set lives in the issue body marker, the one
# place only the report and maintainers write. A body with no
# readable marker counts as unknown: it may hold a survivor
# from a window this run did not retest. Unresolved entries
# union across duplicate issues; clean coverage intersects,
# so a stale duplicate body left by a partial edit failure
# cannot resurrect coverage a later run reset.
coverage_seen=0
for number in $numbers; do
  issue_body=$(printf '%s' "$issues_json" | jq -r \
    --argjson number "$number" \
    '[.[] | select(.number == $number)][0].body // ""')
  marker=''
  marker_count=0
  while IFS= read -r line; do
    case "$line" in
      '<!-- mutants-unresolved: '*)
        marker=$line
        marker_count=$((marker_count + 1))
        ;;
    esac
  done <<<"$issue_body"
  marker_ok=1
  # An ambiguous body is malformed, never a choice between
  # markers or clean segments.
  [ "$marker_count" -le 1 ] || marker_ok=0
  marker_tokens=''
  marker_clean=''
  if [ -z "$marker" ]; then
    marker_ok=0
  else
    inner=${marker#'<!-- mutants-unresolved: '}
    case "$inner" in
      *' -->') inner=${inner%' -->'} ;;
      *) marker_ok=0 ;;
    esac
    case "$inner" in
      *'; clean: '*'; clean: '*) marker_ok=0 ;;
      *'; clean: '*)
        marker_clean=${inner##*'; clean: '}
        inner=${inner%%'; clean: '*}
        ;;
    esac
    if [ "$marker_ok" -eq 1 ] \
        && ! [[ $inner =~ ^(none|whole|unknown|[0-9]+/[0-9]+)(,(whole|unknown|[0-9]+/[0-9]+))*$ ]]; then
      marker_ok=0
    fi
    if [ "$marker_ok" -eq 1 ] && [ "$inner" != none ]; then
      old_ifs=$IFS
      IFS=,
      # shellcheck disable=SC2206
      marker_list=($inner)
      IFS=$old_ifs
      for token in "${marker_list[@]}"; do
        case "$token" in
          whole|unknown) ;;
          */*)
            token_index=${token%%/*}
            token_virtual=${token##*/}
            if ! is_canonical_uint "$token_index" \
                || ! is_canonical_uint "$token_virtual" \
                || [ "$token_virtual" -lt 2 ] \
                || [ "$token_index" -ge "$token_virtual" ]; then
              marker_ok=0
            fi
            ;;
          *) marker_ok=0 ;;
        esac
        marker_tokens="$marker_tokens $token"
      done
    fi
  fi
  if [ "$marker_ok" -eq 1 ] && [ -n "$marker_clean" ]; then
    if [[ $marker_clean =~ ^[0-9]+/[0-9]+(,[0-9]+/[0-9]+)*$ ]]; then
      old_ifs=$IFS
      IFS=,
      # shellcheck disable=SC2206
      clean_list=($marker_clean)
      IFS=$old_ifs
      for token in "${clean_list[@]}"; do
        token_index=${token%%/*}
        token_virtual=${token##*/}
        if ! is_canonical_uint "$token_index" \
            || ! is_canonical_uint "$token_virtual" \
            || [ "$token_virtual" -lt 2 ] \
            || [ "$token_index" -ge "$token_virtual" ]; then
          marker_ok=0
        fi
      done
    else
      marker_ok=0
    fi
  fi
  issue_coverage=' '
  if [ "$marker_ok" -eq 1 ]; then
    for token in $marker_tokens; do
      set_add "$token"
    done
    if [ -n "$marker_clean" ]; then
      old_ifs=$IFS
      IFS=,
      # shellcheck disable=SC2206
      clean_list=($marker_clean)
      IFS=$old_ifs
      for token in "${clean_list[@]}"; do
        case "$issue_coverage" in
          *" $token "*) ;;
          *) issue_coverage="$issue_coverage$token " ;;
        esac
      done
    fi
  else
    set_add unknown
  fi
  if [ "$coverage_seen" -eq 0 ]; then
    coverage=$issue_coverage
    coverage_seen=1
  else
    kept=' '
    for token in $coverage; do
      case "$issue_coverage" in
        *" $token "*) kept="$kept$token " ;;
      esac
    done
    coverage=$kept
  fi
done

# Apply this run to the unresolved set. A passing virtual
# shard clears its entry and joins the clean coverage; a
# failing or unproven one adds its entry and leaves the
# coverage. Coverage from another slicing is pruned: it does
# not tile the current scope. A full clean tile of the
# current slicing clears whole, unknown and older-slicing
# entries. A whole-scope clean run retested everything and
# clears all; a failing whole-scope run and an
# unidentifiable window reset the coverage, because the
# survivor may sit in a shard covered before it.
if [ "$counts_ok" -eq 0 ]; then
  set_add unknown
  coverage=' '
elif [ -n "$window" ]; then
  kept=' '
  for token in $coverage; do
    [ "${token##*/}" = "$window_virtual" ] && kept="$kept$token "
  done
  coverage=$kept
  any_not_pass=0
  for entry in $shard_states; do
    [ "${entry##*:}" = pass ] || any_not_pass=1
  done
  for entry in $shard_states; do
    shard_index=${entry%%:*}
    shard_state=${entry##*:}
    token="${window_list[$shard_index]}/$window_virtual"
    if [ "$shard_state" = pass ] \
        && { [ "$any_not_pass" -eq 1 ] || [ "$failing" -eq 0 ]; }; then
      set_remove "$token"
      cov_add "$token"
    else
      # Every shard passed its counts but the job failed: the
      # window as a run did not pass, so it stays unresolved.
      set_add "$token"
      cov_remove "$token"
    fi
  done
  covered=0
  for token in $coverage; do
    covered=$((covered + 1))
  done
  if [ "$covered" -eq "$window_virtual" ]; then
    kept=' '
    for token in $unresolved; do
      case "$token" in
        */"$window_virtual") kept="$kept$token " ;;
      esac
    done
    unresolved=$kept
  fi
elif [ "$failing" -eq 1 ]; then
  set_add whole
  coverage=' '
else
  unresolved=' '
  coverage=' '
fi
if [ "$unresolved" = ' ' ]; then
  coverage=' '
fi

if [ "$counts_ok" -eq 1 ]; then
  counts_line="caught $caught, missed $missed, timeout $timeout, unviable $unviable"
else
  counts_line="unavailable ($counts_reason)"
fi
if [ "$failing" -eq 1 ]; then
  headline='Scheduled mutants run failed.'
elif [ "$unresolved" != ' ' ]; then
  headline='Scheduled mutants run window clean, but unresolved shards remain.'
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
if [ "$counts_ok" -eq 1 ] && [ -n "$rotation" ]; then
  body=$(printf '%s\n- Slice rotation: %s (virtual shards %s of %s; counts cover this window of the scope)\n' \
    "$body" "$rotation" "${window%/*}" "$window_virtual")
fi
if [ "$unresolved" != ' ' ]; then
  unresolved_line=$(token_csv "$unresolved")
  unresolved_line=${unresolved_line//,/, }
  body=$(printf '%s\n- Unresolved: %s\n' "$body" "$unresolved_line")
  if [ "$coverage" != ' ' ]; then
    clean_line=$(token_csv "$coverage")
    clean_line=${clean_line//,/, }
    body=$(printf '%s\n- Clean coverage: %s\n' "$body" "$clean_line")
  fi
  if set_contains whole || set_contains unknown; then
    body=$(printf '%s\nWhole-scope and unknown entries clear on a whole-scope clean run, a full clean tile of one slicing, or a manual close.\n' \
      "$body")
  fi
fi
body=$(printf '%s\n%s\n' "$body" "$(marker_line)")

# The body edit lands before the comment and any close: the
# marker is the state the next run reads, so a failure after
# the edit leaves current state, never stale state.
if [ "$failing" -eq 1 ]; then
  if [ -n "$numbers" ]; then
    for number in $numbers; do
      gh issue edit "$number" --repo "$repo" --body "$body" >/dev/null
    done
    for number in $numbers; do
      gh issue comment "$number" --repo "$repo" --body "$body"
      echo "mutants report: commented on tracking issue #$number"
    done
  else
    gh issue create --repo "$repo" --title "$title" \
      --label "$label" --body "$body"
    echo "mutants report: opened the tracking issue"
  fi
  echo "mutants report: the scheduled run is failing" >&2
  exit 1
fi

if [ "$unresolved" != ' ' ]; then
  for number in $numbers; do
    gh issue edit "$number" --repo "$repo" --body "$body" >/dev/null
  done
  for number in $numbers; do
    gh issue comment "$number" --repo "$repo" --body "$body"
    echo "mutants report: window clean; unresolved shards remain on tracking issue #$number"
  done
  echo "mutants report: the scheduled run window is clean"
  exit 0
fi

for number in $numbers; do
  gh issue edit "$number" --repo "$repo" --body "$body" >/dev/null
done
for number in $numbers; do
  gh issue comment "$number" --repo "$repo" --body "$body"
done
for number in $numbers; do
  gh issue close "$number" --repo "$repo" --reason completed
  echo "mutants report: closed tracking issue #$number"
done
echo "mutants report: the scheduled run succeeded"
