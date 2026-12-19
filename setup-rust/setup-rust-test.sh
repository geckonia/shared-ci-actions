#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

run() {
  GITHUB_OUTPUT="$tmp/out" GITHUB_ENV="$tmp/env" bash "$here/setup-rust.sh"
}

: >"$tmp/out"; : >"$tmp/env"
TOOLCHAIN=stable run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "defaults"; }
grep -qx 'shared-key=rust' "$tmp/out" || fail "default shared key"
[ ! -s "$tmp/env" ] || fail "defaults wrote job environment"

: >"$tmp/out"; : >"$tmp/env"
CACHE=false run >/dev/null 2>&1 || fail "cache off"
grep -qx 'CARGO_INCREMENTAL=0' "$tmp/env" || fail "cache off keeps incremental"

: >"$tmp/out"; : >"$tmp/env"
CACHE_KEY_EXTRA=abc123 SCCACHE=true run >/dev/null 2>&1 || fail "sccache"
grep -qx 'shared-key=rust-abc123' "$tmp/out" || fail "extra fragment"
grep -qx 'RUSTC_WRAPPER=sccache' "$tmp/env" || fail "sccache wrapper"
grep -qx 'SCCACHE_GHA_ENABLED=true' "$tmp/env" || fail "sccache backend"
grep -qx 'CARGO_INCREMENTAL=0' "$tmp/env" || fail "sccache incremental"

case "$(uname -s)" in
  Linux)
    : >"$tmp/out"; : >"$tmp/env"
    LINKER=mold RUSTFLAGS='-C debuginfo=0' run >/dev/null 2>&1 || fail "mold"
    grep -qx 'RUSTFLAGS=-C debuginfo=0 -C link-arg=-fuse-ld=mold' "$tmp/env" \
      || fail "mold rustflags"
    ;;
esac

for bad in \
  'TOOLCHAIN=stable;rm' \
  'CACHE=yes' \
  'SCCACHE=yes' \
  'NEXTEST=yes' \
  'LINKER=gold' \
  'CACHE_SHARED_KEY=bad/key' \
  'CACHE_KEY_EXTRA=bad/key' \
  'CACHE=false CACHE_PREFIX_KEY=x' \
  'CACHE=false CACHE_SHARED_KEY=other' \
  'COMPONENTS=clippy TOOLCHAIN=' \
  'TARGETS=x86_64-unknown-linux-gnu TOOLCHAIN=' \
  'COMPONENTS=clippy;rm'; do
  # shellcheck disable=SC2086
  if env $bad GITHUB_OUTPUT="$tmp/out" GITHUB_ENV="$tmp/env" \
      bash "$here/setup-rust.sh" >/dev/null 2>&1; then
    fail "accepted: $bad"
  fi
done

# The cache-key fragment names scope and features, not the
# check: clippy and test argument sets with one feature scope
# share a fragment, another feature scope does not.
clippy=$(CACHE_KEY_INPUTS='--workspace --all-targets --features gen,serde --locked -- -D warnings' \
  python3 "$here/cache-key.py")
test=$(CACHE_KEY_INPUTS='--workspace --all-targets --locked --features serde,gen' \
  python3 "$here/cache-key.py")
[ "$clippy" = "$test" ] || fail "clippy/test fragments differ"
other=$(CACHE_KEY_INPUTS='--workspace --features other --locked' \
  python3 "$here/cache-key.py")
[ "$clippy" != "$other" ] || fail "feature scope not in fragment"
pkg=$(CACHE_KEY_INPUTS='-p geectl --features gen' python3 "$here/cache-key.py")
bare=$(CACHE_KEY_FEATURES=gen python3 "$here/cache-key.py")
[ "$pkg" = "$bare" ] || fail "assets fragment differs from package fragment"
ws=$(CACHE_KEY_INPUTS='--workspace --features gen' python3 "$here/cache-key.py")
[ "$pkg" = "$ws" ] || fail "workspace and package fragments differ"
[ "$(python3 "$here/cache-key.py")" = default ] || fail "empty fragment"
echo "setup-rust tests passed"
