#!/usr/bin/env bash
# Check the dtolnay/rust-toolchain SHA pin across workflow files.
#
# Commits on the toolchain branches are garbage-collected upstream,
# so a stale branch pin breaks every Rust job at once when it goes.
# The pin must be one full SHA everywhere it is used, must still
# resolve upstream, and, unless max-age-days is zero, must be no
# older than the limit. A tag pin is immutable and Dependabot
# tracks it, so it takes max-age-days zero: resolve-only.
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)

# The files input is space-separated, or one file or glob per line
# when it contains a newline; the line form names files with
# spaces in their names. Patterns are split before any glob
# expansion: with nullglob set, a non-matching glob in an unquoted
# expansion is deleted before it can be reported.
files_input="${INPUT_FILES:-}"
patterns=()
case "$files_input" in
  *$'\n'*)
    while IFS= read -r line; do
      line="${line%$'\r'}"
      line="${line#"${line%%[![:space:]]*}"}"
      line="${line%"${line##*[![:space:]]}"}"
      if [ -n "$line" ]; then
        patterns+=("$line")
      fi
    done <<< "$files_input"
    ;;
  *)
    normalized=$(printf '%s' "$files_input" | tr ',\t' '  ')
    read -r -a patterns <<< "$normalized"
    ;;
esac
if [ "${#patterns[@]}" -eq 0 ]; then
  echo "files input is empty" >&2
  exit 2
fi

# An explicitly empty input is an error; only an unset variable
# takes the default.
max_age_days="${INPUT_MAX_AGE_DAYS-45}"
branch="${INPUT_BRANCH-stable}"
upstream="${INPUT_UPSTREAM_REPOSITORY-dtolnay/rust-toolchain}"
if ! [[ "$max_age_days" =~ ^[0-9]+$ ]] || [ "${#max_age_days}" -gt 6 ]; then
  echo "invalid max-age-days input: $max_age_days" >&2
  exit 2
fi
max_age_days=$((10#$max_age_days))
if [ "$max_age_days" -gt 36500 ]; then
  echo "invalid max-age-days input: $max_age_days (want at most 36500)" >&2
  exit 2
fi
if ! [[ "$branch" =~ ^[A-Za-z0-9_./-]+$ ]] \
    || [[ "$branch" == *".."* ]] || [[ "$branch" == *"//"* ]] \
    || [[ "$branch" == [-./]* ]] || [[ "$branch" == *[/.] ]] \
    || [[ "$branch" == *.lock ]]; then
  echo "invalid branch input: $branch" >&2
  exit 2
fi
# Every ref component is a name: none begins with a dot and none
# ends with .lock, in any position, as git check-ref-format reads
# a branch or tag name.
branch_rest="$branch"
while [ -n "$branch_rest" ]; do
  case "$branch_rest" in
    */*)
      branch_component="${branch_rest%%/*}"
      branch_rest="${branch_rest#*/}"
      ;;
    *)
      branch_component="$branch_rest"
      branch_rest=""
      ;;
  esac
  case "$branch_component" in
    ""|.*|*.lock)
      echo "invalid branch input: $branch" >&2
      exit 2
      ;;
  esac
done
owner="${upstream%%/*}"
repo="${upstream#*/}"
if [ "$owner" = "$upstream" ] \
    || ! [[ "$owner" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]] \
    || ! [[ "$repo" =~ ^[A-Za-z0-9_.-]+$ ]] \
    || [ "$repo" = "." ] || [ "$repo" = ".." ]; then
  echo "invalid upstream-repository input: $upstream" >&2
  exit 2
fi
if [ -n "${INPUT_TOKEN:-}" ] \
    && ! [[ "$INPUT_TOKEN" =~ ^[A-Za-z0-9_.-]+$ ]]; then
  echo "invalid token input" >&2
  exit 2
fi

shopt -s nullglob
# globstar is bash 4; macOS bash 3.2 has no such option and
# expands ** as *. A ** component is the recursive shape; **.yml
# expands as *.yml under both and is not recursive. A recursive
# pattern on bash 3.2 fails instead of matching a narrower set.
globstar=0
if [ "${BASH_VERSINFO[0]}" -ge 4 ]; then
  shopt -s globstar
  globstar=1
fi
files=()
for pattern in "${patterns[@]}"; do
  if [ "$globstar" -eq 0 ] \
      && [[ "$pattern" =~ (^|/)\*\*+(/|$) ]]; then
    echo "files input recursive glob needs bash 4 globstar: $pattern" >&2
    exit 2
  fi
  # The unquoted expansion is the glob itself. IFS is newline-only
  # for the expansion so a pattern naming a file with spaces in
  # its name is not word-split into two patterns.
  saved_ifs=$IFS
  IFS=$'\n'
  # shellcheck disable=SC2206
  matches=($pattern)
  IFS=$saved_ifs
  if [ "${#matches[@]}" -eq 0 ]; then
    echo "files input names no file: $pattern" >&2
    exit 2
  fi
  files+=("${matches[@]}")
done
if [ "${#files[@]}" -eq 0 ]; then
  echo "files input matched no file: $files_input" >&2
  exit 2
fi
for file in "${files[@]}"; do
  if [ ! -f "$file" ] || [ ! -r "$file" ]; then
    echo "workflow file is not a readable file: $file" >&2
    exit 2
  fi
done

refs=$(python3 "$script_dir/parse-pins.py" "${files[@]}")
if [ -z "$refs" ]; then
  echo "no dtolnay/rust-toolchain pin in: ${files[*]}" >&2
  exit 2
fi
pinned=""
count=0
while IFS= read -r ref; do
  if ! [[ "$ref" =~ ^[0-9a-fA-F]{40}$ ]]; then
    echo "dtolnay/rust-toolchain ref is not a full commit SHA: $ref" >&2
    exit 2
  fi
  # Hex SHAs are case-insensitive; the pin compares lowercase.
  normalized=$(printf '%s' "$ref" | tr 'A-F' 'a-f')
  if [ "$normalized" != "$pinned" ]; then
    count=$((count + 1))
    pinned="$normalized"
  fi
done <<< "$refs"
if [ "$count" -ne 1 ]; then
  echo "expected one dtolnay pin, found $count:" >&2
  printf '%s\n' "$refs" >&2
  exit 1
fi
sha="$pinned"

api_get() {
  local path="$1"
  # The token travels in a curl config on stdin, never in argv,
  # where the process list shows it.
  if [ -n "${INPUT_TOKEN:-}" ]; then
    printf 'header = "Authorization: Bearer %s"\n' "$INPUT_TOKEN" \
      | curl --fail --silent --show-error --max-time 60 -K - \
        -H "Accept: application/vnd.github+json" \
        -H "X-GitHub-Api-Version: 2022-11-28" \
        "https://api.github.com/repos/$upstream/$path"
  else
    curl --fail --silent --show-error --max-time 60 \
      -H "Accept: application/vnd.github+json" \
      -H "X-GitHub-Api-Version: 2022-11-28" \
      "https://api.github.com/repos/$upstream/$path" < /dev/null
  fi
}

if ! commit_json=$(api_get "commits/$sha"); then
  echo "pinned dtolnay SHA $sha does not resolve (garbage-collected?); re-pin to the current $branch HEAD" >&2
  exit 1
fi
# The commit date parses as ISO 8601 with its timezone; a date
# without one, or an unreadable response, fails instead of
# comparing as some other instant.
if ! commit_epoch=$(printf '%s' "$commit_json" | python3 -c '
import datetime, json, sys
try:
    date = json.load(sys.stdin)["commit"]["committer"]["date"]
    parsed = datetime.datetime.fromisoformat(date.replace("Z", "+00:00"))
    if parsed.tzinfo is None:
        raise ValueError("no timezone")
    print(int(parsed.timestamp()), date)
except Exception as error:
    print(f"could not read commit date: {error}", file=sys.stderr)
    sys.exit(1)
'); then
  echo "could not read commit date for $sha" >&2
  exit 1
fi
commit_date="${commit_epoch#* }"
commit_epoch="${commit_epoch%% *}"
now="${TOOLCHAIN_PIN_NOW_EPOCH:-$(date +%s)}"
if ! [[ "$now" =~ ^[0-9]+$ ]] || [ "${#now}" -gt 12 ]; then
  echo "invalid TOOLCHAIN_PIN_NOW_EPOCH: $now" >&2
  exit 2
fi
age_seconds=$((now - commit_epoch))
if [ "$age_seconds" -lt -86400 ]; then
  echo "pinned dtolnay SHA $sha is dated in the future (committed $commit_date)" >&2
  exit 1
fi
age_days=$((age_seconds / 86400))
echo "pinned dtolnay SHA $sha is $age_days days old (committed $commit_date)"
if [ "$max_age_days" -gt 0 ] \
    && [ "$age_seconds" -gt $((max_age_days * 86400)) ]; then
  head_sha=""
  if head_json=$(api_get "commits/$branch"); then
    head_sha=$(printf '%s' "$head_json" | python3 -c '
import json, sys
try:
    print(json.load(sys.stdin)["sha"])
except Exception:
    pass
')
  fi
  if [ -n "$head_sha" ]; then
    echo "pin is older than $max_age_days days; re-pin to the current $branch HEAD $head_sha" >&2
  else
    echo "pin is older than $max_age_days days; the current $branch HEAD does not resolve upstream" >&2
  fi
  exit 1
fi
