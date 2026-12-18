#!/usr/bin/env bash
# Tests for toolchain-pin.sh with a stub curl answering the GitHub
# API from fixed dates. TOOLCHAIN_PIN_NOW_EPOCH fixes "now" at
# 2026-12-18T00:00:00Z.
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/workflows"
cat > "$tmp/bin/curl" <<'STUB'
#!/usr/bin/env bash
url="${!#}"
case "$url" in
  */commits/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa)
    printf '{"commit":{"committer":{"date":"2026-12-10T00:00:00Z"}}}\n'
    ;;
  */commits/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb)
    printf '{"commit":{"committer":{"date":"2026-01-01T00:00:00Z"}}}\n'
    ;;
  */commits/stable|*/commits/master)
    printf '{"sha":"cccccccccccccccccccccccccccccccccccccccc"}\n'
    ;;
  *)
    exit 22
    ;;
esac
STUB
chmod +x "$tmp/bin/curl"
export PATH="$tmp/bin:$PATH"
export TOOLCHAIN_PIN_NOW_EPOCH=1797552000

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

pin_file() {
  printf '      - uses: dtolnay/rust-toolchain@%s # stable\n' "$2" > "$1"
}

cd "$tmp"
pin_file workflows/test.yml aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
pin_file workflows/release.yml aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa

# One fresh pin across two files passes.
INPUT_FILES="workflows/test.yml workflows/release.yml" \
  bash "$script_dir/toolchain-pin.sh" > /dev/null \
  || fail "fresh pin rejected"

# The default glob shape finds the same files; an unmatched .yaml
# glob contributes nothing.
INPUT_FILES="workflows/*.yml workflows/*.yaml" \
  bash "$script_dir/toolchain-pin.sh" > /dev/null \
  || fail "glob file list rejected"

# An old branch pin fails and names the current branch HEAD.
pin_file workflows/test.yml bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
pin_file workflows/release.yml bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
if INPUT_FILES="workflows/test.yml" \
    bash "$script_dir/toolchain-pin.sh" > "$tmp/out" 2>&1; then
  fail "old pin accepted"
fi
grep -q "cccccccccccccccccccccccccccccccccccccccc" "$tmp/out" \
  || fail "re-pin message lacks branch HEAD: $(cat "$tmp/out")"

# Resolve-only mode accepts the old pin.
INPUT_FILES="workflows/test.yml" INPUT_MAX_AGE_DAYS=0 \
  bash "$script_dir/toolchain-pin.sh" > /dev/null \
  || fail "resolve-only old pin rejected"

# Two different pins fail.
pin_file workflows/release.yml aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
if INPUT_FILES="workflows/test.yml workflows/release.yml" \
    INPUT_MAX_AGE_DAYS=0 bash "$script_dir/toolchain-pin.sh" \
    > /dev/null 2>&1; then
  fail "two pins accepted"
fi

# A non-SHA ref, a missing file, no pin, and an unresolvable pin
# all fail.
pin_file workflows/test.yml stable
if INPUT_FILES="workflows/test.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "branch ref accepted as pin"
fi
if INPUT_FILES="workflows/missing.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "missing file accepted"
fi
printf 'name: test\n' > workflows/test.yml
if INPUT_FILES="workflows/test.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "file without a pin accepted"
fi
pin_file workflows/test.yml dddddddddddddddddddddddddddddddddddddddd
if INPUT_FILES="workflows/test.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "unresolvable pin accepted"
fi

echo "toolchain-pin tests passed"
