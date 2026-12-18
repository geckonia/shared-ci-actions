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
cp -r "$STUB_ASSETS/man" "$STUB_ASSETS/completions" "$out/"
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
if (cd "$repo" && INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
    INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
    bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
  fail "output-dir drift accepted"
fi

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

# Invalid inputs fail before any cargo call.
repo="$tmp/repo-invalid"
make_repo "$repo"
for spec in \
  "INPUT_GEN_BIN=../tool" \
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
