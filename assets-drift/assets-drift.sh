#!/usr/bin/env bash
# Regenerate checked-in assets and fail on drift. The caller
# checks out the repository; the action installs the toolchain
# and cache when its inputs ask.
#
# output-dir mode: the generator takes an output directory argument
# and writes each asset directory under its base name there; each
# committed directory compares against the generated one (paths,
# file types, modes, symlink targets, contents), so an asset the
# generator stops emitting and one it adds both fail.
# in-place mode: the asset directories are removed first, the
# generator runs with no argument and rewrites them, and a git
# diff or an untracked or ignored file in them fails. Removal
# first makes an asset the generator no longer emits surface as a
# deletion.
#
# Generated output outside the asset directories fails in both
# modes: a new top-level directory, a working-tree change, or an
# output-directory entry naming no asset directory is output
# nobody committed or compared.
#
# The asset directories must be clean in git in both modes: a
# dirty committed asset compares against the working tree, not
# against what is committed, and in-place removal would destroy
# the uncommitted edit. An asset directory spelled with dot or
# empty components names the same directory as the plain spelling
# and normalizes to it. No component of an asset directory is a
# symlink: removal and comparison through a link act on the link
# target, outside the committed assets. No component is `.git`
# either: in-place removal of the checkout's `.git`, or of a
# nested repository's, destroys repository metadata, not assets.
# No component is `target` either, at any depth: a directory
# named target is where cargo build output lands, and the
# snapshot exempts it, so assets under one could change
# uncompared.
# `cargo run` is a built-in command, so a repository cargo
# alias cannot shadow it.
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
gen_bin="${INPUT_GEN_BIN:-}"
package="${INPUT_PACKAGE:-}"
mode="${INPUT_MODE-output-dir}"
output_dir="${INPUT_OUTPUT_DIR:-}"

if ! [[ "$gen_bin" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
  echo "invalid gen-bin input: $gen_bin" >&2
  exit 2
fi
if [ -n "$package" ] && ! [[ "$package" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]]; then
  echo "invalid package input: $package" >&2
  exit 2
fi
case "$mode" in
  output-dir|in-place) ;;
  *)
    echo "invalid mode input: $mode (want output-dir or in-place)" >&2
    exit 2
    ;;
esac
if [ "$mode" = "in-place" ] && [ -n "$output_dir" ]; then
  echo "output-dir input has no meaning in in-place mode" >&2
  exit 2
fi
case "${INPUT_TIMINGS:-false}" in
  true|false) ;;
  *)
    echo "invalid timings input: ${INPUT_TIMINGS:-}" >&2
    exit 2
    ;;
esac

features_input=$(printf '%s' "${INPUT_FEATURES:-}" | tr ',\n\t' '   ')
read -r -a features <<< "$features_input"
for feature in ${features[@]+"${features[@]}"}; do
  if ! [[ "$feature" =~ ^[A-Za-z0-9][A-Za-z0-9_+.-]*(\?/[A-Za-z0-9][A-Za-z0-9_+.-]*|[/:][A-Za-z0-9][A-Za-z0-9_+.-]*)?$ ]]; then
    echo "invalid features input entry: $feature" >&2
    exit 2
  fi
done

# Asset directories are space-separated, or one per line when the
# input contains a newline; the line form names directories with
# spaces in their names.
dirs_input="${INPUT_ASSET_DIRS:-}"
asset_dirs=()
case "$dirs_input" in
  *$'\n'*)
    while IFS= read -r line; do
      line="${line%$'\r'}"
      line="${line#"${line%%[![:space:]]*}"}"
      line="${line%"${line##*[![:space:]]}"}"
      if [ -n "$line" ]; then
        asset_dirs+=("$line")
      fi
    done <<< "$dirs_input"
    ;;
  *)
    normalized=$(printf '%s' "$dirs_input" | tr ',\t' '  ')
    read -r -a asset_dirs <<< "$normalized"
    ;;
esac
if [ "${#asset_dirs[@]}" -eq 0 ]; then
  echo "asset-dirs input is empty" >&2
  exit 2
fi
# The base name by parameter expansion: basename reads a
# dash-named directory as an option.
base_name_of() {
  local path="$1"
  while [ "$path" != "/" ] && [ "${path%/}" != "$path" ]; do
    path="${path%/}"
  done
  printf '%s\n' "${path##*/}"
}
base_names=" "
base_name_list=()
normalized_dirs=()
for dir in "${asset_dirs[@]}"; do
  case "$dir" in
    /*|..|../*|*/..|*/../*)
      echo "invalid asset-dirs entry: $dir (want a relative path inside the checkout)" >&2
      exit 2
      ;;
  esac
  # Dot and empty components name the same directory: ./man, man/,
  # and man/. are man. The plain spelling is what removal, the
  # git checks, and the snapshot all use.
  normalized=""
  rest="$dir"
  while [ -n "$rest" ]; do
    case "$rest" in
      */*)
        component="${rest%%/*}"
        rest="${rest#*/}"
        ;;
      *)
        component="$rest"
        rest=""
        ;;
    esac
    case "$component" in
      ""|.) ;;
      ..)
        echo "invalid asset-dirs entry: $dir (want a relative path inside the checkout)" >&2
        exit 2
        ;;
      *)
        if [ -n "$normalized" ]; then
          normalized="$normalized/$component"
        else
          normalized="$component"
        fi
        ;;
    esac
  done
  if [ -z "$normalized" ] || [ "$normalized" = "target" ] \
      || [ "${normalized#target/}" != "$normalized" ] \
      || [ "${normalized%/target}" != "$normalized" ] \
      || [ "${normalized#*/target/}" != "$normalized" ] \
      || [ "$normalized" = ".git" ] \
      || [ "${normalized#.git/}" != "$normalized" ] \
      || [ "${normalized%/.git}" != "$normalized" ] \
      || [ "${normalized#*/.git/}" != "$normalized" ]; then
    echo "invalid asset-dirs entry: $dir (want a relative path inside the checkout, outside target/ and .git)" >&2
    exit 2
  fi
  # A symlink component, the directory itself included, with or
  # without a trailing slash in the input spelling: the dirty
  # check sees through the link and removal deletes the target
  # contents.
  prefix=""
  rest="$normalized"
  while [ -n "$rest" ]; do
    case "$rest" in
      */*)
        component="${rest%%/*}"
        rest="${rest#*/}"
        ;;
      *)
        component="$rest"
        rest=""
        ;;
    esac
    if [ -n "$prefix" ]; then
      prefix="$prefix/$component"
    else
      prefix="$component"
    fi
    if [ -L "$prefix" ]; then
      echo "asset directory is a symlink or sits under one: $dir" >&2
      exit 2
    fi
  done
  if [ ! -d "$normalized" ]; then
    echo "asset directory does not exist: $dir" >&2
    exit 2
  fi
  for other in ${normalized_dirs[@]+"${normalized_dirs[@]}"}; do
    if [ "$other" = "$normalized" ] \
        || [ "${normalized#"$other"/}" != "$normalized" ] \
        || [ "${other#"$normalized"/}" != "$other" ]; then
      echo "asset-dirs entries overlap: $other and $normalized" >&2
      exit 2
    fi
  done
  normalized_dirs+=("$normalized")
  base_name=$(base_name_of "$normalized")
  case "$base_names" in
    *" $base_name "*)
      echo "asset-dirs entries share a base name: $base_name" >&2
      exit 2
      ;;
  esac
  base_names="$base_names$base_name "
  base_name_list+=("$base_name")
done
asset_dirs=("${normalized_dirs[@]}")

in_git=0
if git rev-parse --git-dir > /dev/null 2>&1; then
  in_git=1
fi
if [ "$mode" = "in-place" ] && [ "$in_git" -eq 0 ]; then
  echo "in-place mode needs a git checkout: $PWD" >&2
  exit 2
fi
if [ "$in_git" -eq 1 ]; then
  dirty=$(git status --porcelain --ignored=matching -- "${asset_dirs[@]}")
  if [ -n "$dirty" ]; then
    echo "asset directories are not clean in git:" >&2
    echo "$dirty" >&2
    exit 2
  fi
fi

snapshot_state=$(mktemp "${RUNNER_TEMP:-/tmp}/assets-drift-state.XXXXXX")
trap 'rm -f -- "$snapshot_state"' EXIT

cargo_args=(run --locked)
if [ -n "$package" ]; then
  cargo_args+=(-p "$package")
fi
if [ "${#features[@]}" -gt 0 ]; then
  cargo_args+=(--features "${features[*]}")
fi
if [ "${INPUT_TIMINGS:-false}" = true ]; then
  cargo_args+=(--timings)
fi
cargo_args+=(--bin "$gen_bin")

if [ "$mode" = "in-place" ]; then
  # The snapshot excludes the asset directories, so it runs
  # before removal: an entry outside them that cannot be read
  # fails the run with the committed assets still in place.
  python3 "$script_dir/snapshot-tree.py" before "$snapshot_state" \
    "" "${asset_dirs[@]}"
  rm -rf -- "${asset_dirs[@]}"
  cargo "${cargo_args[@]}"
  git diff --exit-code -- "${asset_dirs[@]}"
  # Ignored files count: a generated file matching a .gitignore
  # pattern is still an uncommitted asset.
  untracked=$(git status --porcelain --ignored=matching -- "${asset_dirs[@]}")
  if [ -n "$untracked" ]; then
    echo "untracked generated assets:" >&2
    echo "$untracked" >&2
    exit 1
  fi
  python3 "$script_dir/snapshot-tree.py" after "$snapshot_state" \
    "" "${asset_dirs[@]}"
  exit 0
fi

if [ -z "$output_dir" ]; then
  output_dir=$(mktemp -d "${RUNNER_TEMP:-/tmp}/assets-drift.XXXXXX")
fi
if [ -e "$output_dir" ] && [ ! -d "$output_dir" ]; then
  echo "output-dir input does not name a directory: $output_dir" >&2
  exit 2
fi
# The output directory must not overlap a committed asset
# directory in either direction, through any spelling or symlink:
# an ancestor output directory makes the generator overwrite the
# committed assets and compare them against themselves.
python3 "$script_dir/check-output-dir.py" "$output_dir" "${asset_dirs[@]}"
mkdir -p -- "$output_dir"
# A supplied output directory can hold a previous run's assets.
# The generated subdirectories start empty, so an asset the
# generator stops emitting cannot pass from the stale copy.
for dir in "${asset_dirs[@]}"; do
  rm -rf -- "${output_dir:?}/$(base_name_of "$dir")"
done
# An entry naming no asset directory is outside the comparison.
if ! python3 "$script_dir/check-output-entries.py" \
    "$output_dir" "${base_name_list[@]}"; then
  exit 2
fi
python3 "$script_dir/snapshot-tree.py" before "$snapshot_state" \
  "$output_dir" "${asset_dirs[@]}"
cargo "${cargo_args[@]}" -- "$output_dir"
status=0
if ! python3 "$script_dir/check-output-entries.py" \
    "$output_dir" "${base_name_list[@]}"; then
  status=1
fi
if ! python3 "$script_dir/snapshot-tree.py" after "$snapshot_state" \
    "$output_dir" "${asset_dirs[@]}"; then
  status=1
fi
for dir in "${asset_dirs[@]}"; do
  generated="$output_dir/$(base_name_of "$dir")"
  if [ -L "$generated" ]; then
    echo "generator wrote a symlink as asset directory: $generated" >&2
    status=1
    continue
  fi
  if [ ! -d "$generated" ]; then
    echo "generator did not write asset directory: $generated" >&2
    status=1
    continue
  fi
  if ! python3 "$script_dir/compare-trees.py" "$dir" "$generated"; then
    status=1
  fi
done
exit "$status"
