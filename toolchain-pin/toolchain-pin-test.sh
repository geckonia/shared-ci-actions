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
printf '%s\n' "$*" >> "$CURL_LOG"
cat >> "$CURL_STDIN_LOG"
url="${!#}"
case "$url" in
  */commits/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa)
    printf '{"commit":{"committer":{"date":"2026-12-10T00:00:00Z"}}}\n'
    ;;
  */commits/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb)
    printf '{"commit":{"committer":{"date":"2026-01-01T00:00:00Z"}}}\n'
    ;;
  */commits/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee)
    printf '{"commit":{"committer":{"date":"2027-06-01T00:00:00Z"}}}\n'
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
export CURL_LOG="$tmp/curl.log"
export CURL_STDIN_LOG="$tmp/curl-stdin.log"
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

# A quoted uses value, an uppercase SHA, and a commented-out pin
# beside the real one all parse as the one pin.
printf '%s\n' \
  '# - uses: dtolnay/rust-toolchain@stable' \
  '      - uses: "dtolnay/rust-toolchain@AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"' \
  > workflows/test.yml
INPUT_FILES="workflows/test.yml" \
  bash "$script_dir/toolchain-pin.sh" > /dev/null \
  || fail "quoted uppercase pin rejected"

# The token reaches curl on stdin, never in argv.
: > "$CURL_LOG"
: > "$CURL_STDIN_LOG"
INPUT_FILES="workflows/test.yml" INPUT_TOKEN=fixture-token \
  bash "$script_dir/toolchain-pin.sh" > /dev/null \
  || fail "token run rejected"
if grep -q "fixture-token" "$CURL_LOG"; then
  fail "token in curl argv"
fi
grep -q "Authorization: Bearer fixture-token" "$CURL_STDIN_LOG" \
  || fail "token not in curl stdin config"

# A case-variant owner still names the pin: a branch ref under it
# fails the one-SHA check.
printf '      - uses: Dtolnay/Rust-Toolchain@stable\n' > workflows/test.yml
if INPUT_FILES="workflows/test.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "case-variant branch pin accepted"
fi

# A directory and a binary file beside a good pin fail: an
# unreadable workflow file is unchecked, never skipped.
pin_file workflows/test.yml aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
mkdir -p workflows/dir.yml
if INPUT_FILES="workflows/test.yml workflows/dir.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "directory accepted as workflow file"
fi
printf '\xff\xfe\x00binary\n' > workflows/binary.yml
if INPUT_FILES="workflows/test.yml workflows/binary.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "binary workflow file accepted"
fi

# A pin dated in the future fails.
pin_file workflows/test.yml eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
if INPUT_FILES="workflows/test.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "future-dated pin accepted"
fi

# An old branch pin fails and names the current branch HEAD.
pin_file workflows/test.yml bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
pin_file workflows/release.yml bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
if INPUT_FILES="workflows/test.yml" \
    bash "$script_dir/toolchain-pin.sh" > "$tmp/out" 2>&1; then
  fail "old pin accepted"
fi
grep -q "cccccccccccccccccccccccccccccccccccccccc" "$tmp/out" \
  || fail "re-pin message lacks branch HEAD: $(cat "$tmp/out")"

# A huge or empty max-age-days fails instead of passing the old
# pin; empty branch and upstream inputs fail instead of silently
# taking defaults; a dot-segment upstream fails.
for spec in "INPUT_MAX_AGE_DAYS=99999999999999999999999" \
    "INPUT_MAX_AGE_DAYS=" "INPUT_BRANCH=" \
    "INPUT_UPSTREAM_REPOSITORY=" "INPUT_UPSTREAM_REPOSITORY=../.." \
    "INPUT_UPSTREAM_REPOSITORY=owner/.."; do
  # The unquoted expansion splits the NAME=value list for env.
  # shellcheck disable=SC2086
  if INPUT_FILES="workflows/test.yml" env $spec \
      bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
    fail "invalid input accepted: $spec"
  fi
done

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
