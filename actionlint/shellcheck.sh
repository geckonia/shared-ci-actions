#!/usr/bin/env bash
# Shellcheck the scripts the shellcheck-globs input names,
# whole-file. A glob matching no file is a clean no-op: a
# repository with no shell scripts passes, and matched scripts
# are still checked.
#
# The input is space-separated, or one glob per line when it
# contains a newline; the line form names files with spaces in
# their names. Patterns are split before any glob expansion: with
# nullglob set, a non-matching glob in an unquoted expansion is
# deleted before the must-match check can see it.
set -euo pipefail

input="${INPUT_SHELLCHECK_GLOBS:-}"
if [ -z "$input" ]; then
  echo "shellcheck-globs input is empty" >&2
  exit 2
fi
if ! command -v shellcheck > /dev/null 2>&1; then
  echo "shellcheck is not installed" >&2
  exit 2
fi

patterns=()
case "$input" in
  *$'\n'*)
    while IFS= read -r line; do
      line="${line%$'\r'}"
      # Trim surrounding blanks; a file name with leading or
      # trailing blanks is not expressible.
      line="${line#"${line%%[![:space:]]*}"}"
      line="${line%"${line##*[![:space:]]}"}"
      if [ -n "$line" ]; then
        patterns+=("$line")
      fi
    done <<< "$input"
    ;;
  *)
    read -r -a patterns <<< "$input"
    ;;
esac
if [ "${#patterns[@]}" -eq 0 ]; then
  echo "shellcheck-globs input names no glob" >&2
  exit 2
fi

shopt -s nullglob
# globstar is bash 4; bash 3.2 has no such option and expands
# ** as *. A ** component is the recursive shape; **.sh expands
# as *.sh under both and is not recursive. A recursive pattern
# on bash 3.2 fails instead of matching a narrower file set.
globstar=0
if [ "${BASH_VERSINFO[0]}" -ge 4 ]; then
  shopt -s globstar
  globstar=1
fi
files=()
for pattern in "${patterns[@]}"; do
  if [ "$globstar" -eq 0 ] \
      && [[ "$pattern" =~ (^|/)\*\*+(/|$) ]]; then
    echo "shellcheck-globs recursive glob needs bash 4 globstar: $pattern" >&2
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
    echo "shellcheck-globs entry matched no file, skipping: $pattern"
    continue
  fi
  files+=("${matches[@]}")
done
if [ "${#files[@]}" -eq 0 ]; then
  echo "no shell scripts matched; shellcheck is a no-op"
  exit 0
fi
shellcheck -- "${files[@]}"
