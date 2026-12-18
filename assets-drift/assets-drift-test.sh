#!/usr/bin/env bash
# Tests for assets-drift.sh with a stub cargo. The stub copies the
# STUB_ASSETS tree into the output directory argument, or into the
# working directory in in-place mode (no argument).
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/stub/man" "$tmp/stub/completions"
printf 'page\n' > "$tmp/stub/man/tool.1"
printf 'complete\n' > "$tmp/stub/completions/tool.bash"
cat > "$tmp/bin/cargo" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CARGO_LOG"
out="."
for arg in "$@"; do
  if [ "$arg" = "--" ]; then
    out="next"
  elif [ "$out" = "next" ]; then
    out="$arg"
  fi
done
if [ "$out" = "." ]; then
  out="${STUB_INPLACE_PARENT:-.}"
fi
if [ -n "${STUB_SKIP_MAN:-}" ]; then
  cp -r "$STUB_ASSETS/completions" "$out/"
else
  cp -r "$STUB_ASSETS/man" "$STUB_ASSETS/completions" "$out/"
fi
if [ -n "${STUB_EXTRA_IGNORED:-}" ]; then
  printf 'extra\n' > "$out/man/extra.1"
fi
STUB
chmod +x "$tmp/bin/cargo"
export PATH="$tmp/bin:$PATH"
export CARGO_LOG="$tmp/cargo.log"
export STUB_ASSETS="$tmp/stub"
export INPUT_FEATURES=gen

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

make_repo() {
  local repo="$1"
  mkdir -p "$repo/crates/tool/man" "$repo/crates/tool/completions"
  printf 'page\n' > "$repo/crates/tool/man/tool.1"
  printf 'complete\n' > "$repo/crates/tool/completions/tool.bash"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.name Test
  git -C "$repo" config user.email test@example.invalid
  git -C "$repo" add -A
  git -C "$repo" commit -q -m base
}

# output-dir mode with a package and nested asset directories.
repo="$tmp/repo-output"
make_repo "$repo"
: > "$CARGO_LOG"
(cd "$repo" && INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
  INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
  bash "$script_dir/assets-drift.sh") \
  || fail "output-dir mode rejected matching assets"
grep -qx "run --locked -p tool --features gen --bin tool-gen -- .*" \
  "$CARGO_LOG" || fail "output-dir cargo arguments: $(cat "$CARGO_LOG")"

# Drift in output-dir mode fails.
printf 'changed\n' > "$repo/crates/tool/man/tool.1"
git -C "$repo" commit -q -am changed
if (cd "$repo" && INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
    INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
    bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
  fail "output-dir drift accepted"
fi
git -C "$repo" reset -q --hard HEAD~1

# An output directory overlapping the committed assets fails
# before any cargo call: an ancestor makes the generator
# overwrite the committed assets and compare them to themselves.
for output_dir in . crates crates/tool crates/tool/man \
    crates/tool/man/gen ./crates/tool/../tool; do
  : > "$CARGO_LOG"
  if (cd "$repo" && INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
      INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
      INPUT_OUTPUT_DIR="$output_dir" \
      bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
    fail "overlapping output-dir accepted: $output_dir"
  fi
  [ ! -s "$CARGO_LOG" ] || fail "cargo called for output-dir: $output_dir"
done

# A supplied output directory starts empty per generated
# subdirectory: a stale asset from a previous run does not mask
# the generator stopping emitting it, and does not fail a
# matching run either.
mkdir -p "$tmp/supplied/man" "$tmp/supplied/completions"
printf 'page\n' > "$tmp/supplied/man/tool.1"
printf 'stale\n' > "$tmp/supplied/man/stale.1"
(cd "$repo" && INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
  INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
  INPUT_OUTPUT_DIR="$tmp/supplied" \
  bash "$script_dir/assets-drift.sh") \
  || fail "supplied output-dir with stale file rejected"
mkdir -p "$tmp/supplied/man"
printf 'page\n' > "$tmp/supplied/man/tool.1"
if (cd "$repo" && STUB_SKIP_MAN=1 INPUT_GEN_BIN=tool-gen \
    INPUT_PACKAGE=tool \
    INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
    INPUT_OUTPUT_DIR="$tmp/supplied" \
    bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
  fail "stale supplied output masked stopped emission"
fi

# A mode change on a committed asset fails output-dir mode.
chmod +x "$repo/crates/tool/man/tool.1"
git -C "$repo" add -A
git -C "$repo" commit -q -m mode
if (cd "$repo" && INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
    INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
    bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
  fail "mode drift accepted"
fi
chmod -x "$repo/crates/tool/man/tool.1"
git -C "$repo" add -A
git -C "$repo" commit -q -m mode-revert

# A dirty asset directory fails before regeneration, and the
# uncommitted edit survives.
printf 'dirty\n' > "$repo/crates/tool/man/tool.1"
: > "$CARGO_LOG"
if (cd "$repo" && INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
    INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
    bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
  fail "dirty asset directory accepted"
fi
[ ! -s "$CARGO_LOG" ] || fail "cargo called for dirty assets"
grep -qx dirty "$repo/crates/tool/man/tool.1" \
  || fail "dirty asset edit destroyed"
git -C "$repo" checkout -q -- crates/tool/man/tool.1

# in-place mode regenerates and passes on a clean tree.
repo="$tmp/repo-inplace"
make_repo "$repo"
(cd "$repo" && STUB_INPLACE_PARENT=crates/tool INPUT_GEN_BIN=tool-gen \
  INPUT_PACKAGE=tool INPUT_MODE=in-place \
  INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
  bash "$script_dir/assets-drift.sh") \
  || fail "in-place mode rejected matching assets"

# in-place mode fails when regeneration changes a committed asset:
# the stub writes the stub page over a different committed page.
repo="$tmp/repo-inplace-drift"
make_repo "$repo"
printf 'other\n' > "$repo/crates/tool/man/tool.1"
git -C "$repo" commit -q -am other
if (cd "$repo" && STUB_INPLACE_PARENT=crates/tool INPUT_GEN_BIN=tool-gen \
    INPUT_PACKAGE=tool INPUT_MODE=in-place \
    INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
    bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
  fail "in-place drift accepted"
fi

# in-place mode fails on a generated file matching a .gitignore
# pattern: ignored is still uncommitted.
repo="$tmp/repo-inplace-ignored"
make_repo "$repo"
printf 'extra.1\n' > "$repo/.gitignore"
git -C "$repo" add -A
git -C "$repo" commit -q -m ignore
if (cd "$repo" && STUB_INPLACE_PARENT=crates/tool STUB_EXTRA_IGNORED=1 \
    INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool INPUT_MODE=in-place \
    INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
    bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
  fail "ignored generated asset accepted"
fi

# Invalid inputs fail before any cargo call.
repo="$tmp/repo-invalid"
make_repo "$repo"
for spec in \
  "INPUT_GEN_BIN=../tool" \
  "INPUT_GEN_BIN=-tool" \
  "INPUT_GEN_BIN=tool-gen INPUT_MODE=" \
  "INPUT_GEN_BIN=tool-gen INPUT_MODE=sideways" \
  "INPUT_GEN_BIN=tool-gen INPUT_ASSET_DIRS=../man" \
  "INPUT_GEN_BIN=tool-gen INPUT_ASSET_DIRS=missing" \
  "INPUT_GEN_BIN=tool-gen INPUT_ASSET_DIRS=crates/tool/man,crates/tool/man" \
  "INPUT_GEN_BIN=tool-gen INPUT_FEATURES=gen,../x"; do
  : > "$CARGO_LOG"
  # The unquoted expansion splits the NAME=value list for env.
  # shellcheck disable=SC2086
  if (cd "$repo" && env $spec bash "$script_dir/assets-drift.sh") \
      > /dev/null 2>&1; then
    fail "invalid input accepted: $spec"
  fi
  [ ! -s "$CARGO_LOG" ] || fail "cargo called for invalid input: $spec"
done

echo "assets-drift tests passed"
