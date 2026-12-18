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

files_input=$(printf '%s' "${INPUT_FILES:-}" | tr ',\n\t' '   ')
read -r -a patterns <<< "$files_input"
if [ "${#patterns[@]}" -eq 0 ]; then
  echo "files input is empty" >&2
  exit 2
fi
max_age_days="${INPUT_MAX_AGE_DAYS:-45}"
branch="${INPUT_BRANCH:-stable}"
upstream="${INPUT_UPSTREAM_REPOSITORY:-dtolnay/rust-toolchain}"
if ! [[ "$max_age_days" =~ ^[0-9]+$ ]]; then
  echo "invalid max-age-days input: $max_age_days" >&2
  exit 2
fi
if ! [[ "$branch" =~ ^[A-Za-z0-9_./-]+$ ]] || [[ "$branch" == *".."* ]]; then
  echo "invalid branch input: $branch" >&2
  exit 2
fi
if ! [[ "$upstream" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
  echo "invalid upstream-repository input: $upstream" >&2
  exit 2
fi

shopt -s nullglob globstar
files=()
for pattern in "${patterns[@]}"; do
  # The unquoted expansion is the glob itself.
  # shellcheck disable=SC2206
  matches=($pattern)
  if [ "${#matches[@]}" -eq 0 ]; then
    # A plain path with no match and a glob with no match both name
    # no file. The default file list names .yaml files a repository
    # may not have, so only a pattern without glob characters is an
    # error; a glob matching nothing contributes no file.
    case "$pattern" in
      *[*?]*)
        continue
        ;;
      *)
        echo "files input names no file: $pattern" >&2
        exit 2
        ;;
    esac
  fi
  files+=("${matches[@]}")
done
if [ "${#files[@]}" -eq 0 ]; then
  echo "files input matched no file: $files_input" >&2
  exit 2
fi

refs=$(grep -hoP 'dtolnay/rust-toolchain@\K[^[:space:]#]+' "${files[@]}" \
  | sort -u || true)
if [ -z "$refs" ]; then
  echo "no dtolnay/rust-toolchain pin in: ${files[*]}" >&2
  exit 2
fi
pinned=""
while IFS= read -r ref; do
  if ! [[ "$ref" =~ ^[0-9a-f]{40}$ ]]; then
    echo "dtolnay/rust-toolchain ref is not a full commit SHA: $ref" >&2
    exit 2
  fi
  pinned="$ref"
done <<< "$refs"
count=$(printf '%s\n' "$refs" | grep -c .)
if [ "$count" -ne 1 ]; then
  echo "expected one dtolnay pin, found $count:" >&2
  printf '%s\n' "$refs" >&2
  exit 1
fi
sha="$pinned"

api_get() {
  local path="$1"
  local args=(--fail --silent --show-error --max-time 60
    -H "Accept: application/vnd.github+json"
    -H "X-GitHub-Api-Version: 2022-11-28")
  if [ -n "${INPUT_TOKEN:-}" ]; then
    args+=(-H "Authorization: Bearer $INPUT_TOKEN")
  fi
  curl "${args[@]}" "https://api.github.com/repos/$upstream/$path"
}

if ! commit_json=$(api_get "commits/$sha"); then
  echo "pinned dtolnay SHA $sha does not resolve (garbage-collected?); re-pin to the current $branch HEAD" >&2
  exit 1
fi
commit_date=$(printf '%s' "$commit_json" | python3 -c \
  'import json, sys; print(json.load(sys.stdin)["commit"]["committer"]["date"])')
if ! [[ "$commit_date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]]; then
  echo "could not read commit date for $sha (got: $commit_date)" >&2
  exit 1
fi
now="${TOOLCHAIN_PIN_NOW_EPOCH:-$(date +%s)}"
age_days=$(( (now - $(date -d "$commit_date" +%s)) / 86400 ))
echo "pinned dtolnay SHA $sha is $age_days days old (committed $commit_date)"
if [ "$max_age_days" -gt 0 ] && [ "$age_days" -gt "$max_age_days" ]; then
  head_sha=$(api_get "commits/$branch" | python3 -c \
    'import json, sys; print(json.load(sys.stdin)["sha"])')
  echo "pin is older than $max_age_days days; re-pin to the current $branch HEAD $head_sha" >&2
  exit 1
fi
