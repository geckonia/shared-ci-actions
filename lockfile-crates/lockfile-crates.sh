#!/usr/bin/env bash
# List Cargo.lock package changes against a base ref, one line per
# changed, added, or removed package. The list is parsed from the
# Cargo.lock diff, not from `cargo update` human output, whose
# format is unstable.
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
base="${INPUT_BASE:-}"
output="${INPUT_OUTPUT-updated-crates.txt}"

if [ -z "$base" ]; then
  echo "base input is empty" >&2
  exit 2
fi
case "$base" in
  -*)
    echo "invalid base input: $base" >&2
    exit 2
    ;;
esac
if [ -z "$output" ]; then
  echo "output input is empty" >&2
  exit 2
fi
if [ -d "$output" ]; then
  echo "output input names a directory: $output" >&2
  exit 2
fi
# The parent and base name by parameter expansion: dirname and
# basename read a dash-named output as an option.
case "$output" in
  */*)
    output_parent="${output%/*}"
    if [ -z "$output_parent" ]; then
      output_parent="/"
    fi
    ;;
  *)
    output_parent="."
    ;;
esac
if [ ! -d "$output_parent" ]; then
  echo "output directory does not exist: $output_parent" >&2
  exit 2
fi
# Writing the crate list over the lockfile destroys the input the
# list describes. The parent resolves physically: a symlinked
# parent directory naming the working directory is the lockfile
# under another spelling, and the logical pwd does not see it.
output_abs=$(cd "$output_parent" && pwd -P)/${output##*/}
if [ "$output_abs" = "$(pwd -P)/Cargo.lock" ] \
    || { [ -e "$output" ] && [ -e Cargo.lock ] \
      && [ "$output" -ef Cargo.lock ]; }; then
  echo "output input names the Cargo.lock itself: $output" >&2
  exit 2
fi

if ! git rev-parse --git-dir > /dev/null 2>&1; then
  echo "not a git checkout: $PWD" >&2
  exit 2
fi
if ! base_commit=$(git rev-parse --verify --quiet --end-of-options \
    "$base^{commit}"); then
  echo "base input does not resolve to a commit: $base" >&2
  exit 2
fi
# Cargo.lock is the file in the working directory, which can be a
# subdirectory of the checkout; cat-file paths are root-relative.
prefix=$(git rev-parse --show-prefix)
lock_path="${prefix}Cargo.lock"
if ! git cat-file -e "HEAD:$lock_path" 2> /dev/null \
    && ! git cat-file -e "$base_commit:$lock_path" 2> /dev/null; then
  echo "no Cargo.lock at $base or HEAD: $lock_path" >&2
  exit 2
fi

# Full-context diff: every package block appears whole, so a change
# deep in a block still diffs beside its name line. Color, external
# diff and textconv drivers, rename detection, and a -diff
# attribute name no narrower or decorated diff.
tmp_output=$(mktemp "$output_parent/.lockfile-crates.XXXXXX")
trap 'rm -f "$tmp_output"' EXIT
git -c color.ui=never -c color.diff=never diff \
  --no-color --no-ext-diff --no-textconv --no-renames --text \
  --diff-algorithm=myers -U1000000 \
  --end-of-options "$base_commit...HEAD" -- ":(top)$lock_path" \
  | awk -f "$script_dir/lockfile-crates.awk" > "$tmp_output"
mv -- "$tmp_output" "$output"
trap - EXIT
