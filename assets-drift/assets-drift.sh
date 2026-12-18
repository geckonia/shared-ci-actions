#!/usr/bin/env bash
# Regenerate checked-in assets and fail on drift. The caller checks
# out the repository and installs the Rust toolchain and cache.
#
# output-dir mode: the generator takes an output directory argument
# and writes each asset directory under its base name there; each
# committed directory diffs against the generated one, so an asset
# the generator stops emitting and one it adds both fail.
# in-place mode: the asset directories are removed first, the
# generator runs with no argument and rewrites them, and a git diff
# or untracked file in them fails. Removal first makes an asset the
# generator no longer emits surface as a deletion.
set -euo pipefail

gen_bin="${INPUT_GEN_BIN:-}"
package="${INPUT_PACKAGE:-}"
mode="${INPUT_MODE:-output-dir}"
output_dir="${INPUT_OUTPUT_DIR:-}"

if ! [[ "$gen_bin" =~ ^[A-Za-z0-9_-]+$ ]]; then
  echo "invalid gen-bin input: $gen_bin" >&2
  exit 2
fi
if [ -n "$package" ] && ! [[ "$package" =~ ^[A-Za-z0-9_-]+$ ]]; then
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

features_input=$(printf '%s' "${INPUT_FEATURES:-}" | tr ',\n\t' '   ')
read -r -a features <<< "$features_input"
for feature in ${features[@]+"${features[@]}"}; do
  if ! [[ "$feature" =~ ^[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)?$ ]]; then
    echo "invalid features input entry: $feature" >&2
    exit 2
  fi
done

dirs_input=$(printf '%s' "${INPUT_ASSET_DIRS:-}" | tr ',\n\t' '   ')
read -r -a asset_dirs <<< "$dirs_input"
if [ "${#asset_dirs[@]}" -eq 0 ]; then
  echo "asset-dirs input is empty" >&2
  exit 2
fi
declare -A base_names=()
for dir in "${asset_dirs[@]}"; do
  case "$dir" in
    /*|.|..|../*|*/..|*/../*)
      echo "invalid asset-dirs entry: $dir (want a relative path inside the checkout)" >&2
      exit 2
      ;;
  esac
  if [ ! -d "$dir" ]; then
    echo "asset directory does not exist: $dir" >&2
    exit 2
  fi
  base_name=$(basename "$dir")
  if [ -n "${base_names[$base_name]:-}" ]; then
    echo "asset-dirs entries share a base name: $base_name" >&2
    exit 2
  fi
  base_names[$base_name]=1
done

cargo_args=(run --locked)
if [ -n "$package" ]; then
  cargo_args+=(-p "$package")
fi
if [ "${#features[@]}" -gt 0 ]; then
  cargo_args+=(--features "${features[*]}")
fi
cargo_args+=(--bin "$gen_bin")

if [ "$mode" = "in-place" ]; then
  rm -rf -- "${asset_dirs[@]}"
  cargo "${cargo_args[@]}"
  git diff --exit-code -- "${asset_dirs[@]}"
  untracked=$(git status --porcelain -- "${asset_dirs[@]}")
  if [ -n "$untracked" ]; then
    echo "untracked generated assets:" >&2
    echo "$untracked" >&2
    exit 1
  fi
  exit 0
fi

if [ -z "$output_dir" ]; then
  output_dir=$(mktemp -d "${RUNNER_TEMP:-/tmp}/assets-drift.XXXXXX")
fi
case "$output_dir" in
  /|.)
    echo "invalid output-dir input: $output_dir" >&2
    exit 2
    ;;
esac
for dir in "${asset_dirs[@]}"; do
  case "$output_dir" in
    "$dir"|"$dir"/*)
      echo "output-dir input is inside a committed asset directory: $output_dir" >&2
      exit 2
      ;;
  esac
done
mkdir -p "$output_dir"
cargo "${cargo_args[@]}" -- "$output_dir"
for dir in "${asset_dirs[@]}"; do
  diff -r "$dir" "$output_dir/$(basename "$dir")"
done
