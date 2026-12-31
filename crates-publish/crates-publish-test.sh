#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$tmp/bin"
cat >"$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
out=""; prev=""
for a in "$@"; do [ "$prev" = "-o" ] && out=$a; prev=$a; done
case "$*" in
  *"/crates/aaa/"*) printf '{"version":{"yanked":%s}}' "${FAKE_YANKED:-false}" >"$out"; printf '%s' "${FAKE_AAA:-200}" ;;
  *"/crates/bbb/"*) printf '%s' "${FAKE_BBB:-404}" ;;
  *) printf '500' ;;
esac
EOF
cat >"$tmp/bin/cargo" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CARGO_LOG"
if [ "$1" = package ]; then
  if [ -n "${FAKE_NO_LICENSE:-}" ] \
    || { [ -n "${FAKE_NO_LICENSE_AAA:-}" ] && [ "$4" = aaa ]; } \
    || { [ -n "${FAKE_NO_LICENSE_BBB:-}" ] && [ "$4" = bbb ]; }; then
    printf 'Cargo.toml\nsrc/lib.rs\n'
  else
    printf 'Cargo.toml\n%s\nsrc/lib.rs\n' "${FAKE_LICENSE_FILE:-LICENSE}"
  fi
  exit "${FAKE_PACKAGE_EXIT:-0}"
fi
if [ "$1" = metadata ]; then
  printf '{"packages":[{"name":"aaa","version":"%s"},{"name":"bbb","version":"%s"}]}' \
    "${FAKE_AAA_VERSION:-1.2.3}" "${FAKE_BBB_VERSION:-1.2.3}"
  exit 0
fi
EOF
chmod +x "$tmp/bin/curl" "$tmp/bin/cargo"
run() {
  PATH="$tmp/bin:$PATH" CARGO_LOG="$tmp/cargo.log" CRATES='aaa
bbb' VERSION=1.2.3 CARGO_REGISTRY_TOKEN=test PUBLISH_ARGS=${TEST_PUBLISH_ARGS---locked} \
    WORKING_DIRECTORY=. CRATES_PUBLISH_RETRY_SLEEP=0 \
    bash "$here/crates-publish.sh"
}
: >"$tmp/cargo.log"; run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "happy"; }
grep -qx 'publish -p bbb --locked' "$tmp/cargo.log" || fail "only unpublished crate publishes"
grep -qx 'metadata --no-deps --locked --format-version 1' "$tmp/cargo.log" \
  || fail "metadata does not run locked"
FAKE_BBB=500 run >"$tmp/log" 2>&1 && fail "unknown state published"
grep -q 'unknown state' "$tmp/log" || fail "unknown message"
VERSION=v1.2.3 PATH="$tmp/bin:$PATH" CARGO_LOG="$tmp/cargo.log" CRATES=aaa \
  CARGO_REGISTRY_TOKEN=test WORKING_DIRECTORY=. \
  bash "$here/crates-publish.sh" >"$tmp/log" 2>&1 && fail "v-prefixed version accepted"
FAKE_YANKED=true run >"$tmp/log" 2>&1 && fail "yanked counted as published"
grep -q yanked "$tmp/log" || fail "yanked message"
FAKE_BBB_VERSION=9.9.9 run >"$tmp/log" 2>&1 && fail "manifest mismatch published"
grep -q 'manifest version' "$tmp/log" || fail "manifest message"
CRATES='aaa
aaa' VERSION=1.2.3 CARGO_REGISTRY_TOKEN=test WORKING_DIRECTORY=. \
  PATH="$tmp/bin:$PATH" CARGO_LOG="$tmp/cargo.log" \
  bash "$here/crates-publish.sh" >"$tmp/log" 2>&1 && fail "duplicate crate accepted"
# A prerelease version publishes: check-version carries the
# full prerelease version into this input.
: >"$tmp/cargo.log"
FAKE_AAA_VERSION=1.2.3-rc.1 FAKE_BBB_VERSION=1.2.3-rc.1 \
  PATH="$tmp/bin:$PATH" CARGO_LOG="$tmp/cargo.log" CRATES='aaa
bbb' VERSION=1.2.3-rc.1 CARGO_REGISTRY_TOKEN=fake-token \
  PUBLISH_ARGS=--locked WORKING_DIRECTORY=. \
  CRATES_PUBLISH_RETRY_SLEEP=0 \
  bash "$here/crates-publish.sh" >"$tmp/log" 2>&1 \
  || { cat "$tmp/log"; fail "prerelease version"; }
grep -qx 'publish -p bbb --locked' "$tmp/cargo.log" || fail "prerelease did not publish"
VERSION=1.2.3+build PATH="$tmp/bin:$PATH" CARGO_LOG="$tmp/cargo.log" CRATES=aaa \
  CARGO_REGISTRY_TOKEN=fake-token WORKING_DIRECTORY=. \
  bash "$here/crates-publish.sh" >"$tmp/log" 2>&1 \
  && fail "build-metadata version accepted"
grep -q 'X.Y.Z-prerelease' "$tmp/log" || fail "version error does not name prerelease form"
# An inherited API override must not redirect the registry
# existence check.
: >"$tmp/cargo.log"
CRATES_PUBLISH_API=https://example.invalid run >"$tmp/log" 2>&1 \
  && fail "API override accepted"
grep -q 'CRATES_PUBLISH_API' "$tmp/log" || fail "API override unnamed"
grep -q '^publish' "$tmp/cargo.log" && fail "API override reached publish" || true
grep -qF 'CRATES_PUBLISH_API: "https://crates.io/api/v1"' "$here/action.yml" \
  || fail "action does not pin the API against inherited job env"

# The action pins the retry-sleep test hook empty against an
# inherited job environment hanging or killing the retry path.
grep -qF 'CRATES_PUBLISH_RETRY_SLEEP: ""' "$here/action.yml" \
  || fail "action does not pin the retry-sleep hook against inherited job env"

# A crate whose package ships no license file must not publish.
: >"$tmp/cargo.log"
FAKE_NO_LICENSE=1 run >"$tmp/log" 2>&1 && fail "license-less crate published"
grep -q 'ships no license file' "$tmp/log" || fail "license message"
grep -q '^publish' "$tmp/cargo.log" && fail "license-less crate reached publish" || true

grep -qx 'package --list -p bbb --locked' "$tmp/cargo.log" \
  || fail "package list argv"
# License file shapes beyond plain LICENSE pass.
for f in UNLICENSE LICENSES/MIT.txt LICENSE-MIT licence; do
  : >"$tmp/cargo.log"
  FAKE_LICENSE_FILE=$f run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "license shape $f refused"; }
done
# Preflight: a license-less later crate fails before any publish.
: >"$tmp/cargo.log"
FAKE_AAA=404 FAKE_NO_LICENSE_BBB=1 run >"$tmp/log" 2>&1 && fail "preflight license-less published"
grep -q '^publish' "$tmp/cargo.log" && fail "preflight reached publish" || true

# LICENCES/ is not an accepted license home.
FAKE_LICENSE_FILE=LICENCES/MIT.txt run >"$tmp/log" 2>&1 \
  && fail "LICENCES/ accepted"
grep -q 'ships no license file' "$tmp/log" || fail "LICENCES/ message"

# A listing that fails after naming a license file still
# fails: the exit status, not the partial output, judges.
: >"$tmp/cargo.log"
FAKE_PACKAGE_EXIT=101 run >"$tmp/log" 2>&1 \
  && fail "failed listing published"
grep -q 'cannot list package files' "$tmp/log" \
  || fail "failed listing message"
grep -q '^publish' "$tmp/cargo.log" \
  && fail "failed listing reached publish" || true

# Partial re-run: an already-published crate skips the
# license check, so its missing license cannot block the
# crate still to publish.
: >"$tmp/cargo.log"
FAKE_NO_LICENSE_AAA=1 run >"$tmp/log" 2>&1 \
  || { cat "$tmp/log"; fail "partial re-run blocked"; }
grep -q '^package --list -p aaa' "$tmp/cargo.log" \
  && fail "published crate license-checked" || true
grep -qx 'publish -p bbb --locked' "$tmp/cargo.log" \
  || fail "partial re-run did not publish"

# Two crates to publish: every license preflight runs
# before the first publish, publishes in the named order.
: >"$tmp/cargo.log"
FAKE_AAA=404 run >"$tmp/log" 2>&1 \
  || { cat "$tmp/log"; fail "two-crate publish"; }
order=$(grep -E '^(package|publish) ' "$tmp/cargo.log")
expected='package --list -p aaa --locked
package --list -p bbb --locked
publish -p aaa --locked
publish -p bbb --locked'
[ "$order" = "$expected" ] || fail "two-crate order: $order"

# publish-args override: packaging flags cargo package
# shares reach the preflight (no --locked is invented when
# the override drops it); publish-only flags stay out of
# the preflight and still reach publish.
: >"$tmp/cargo.log"
TEST_PUBLISH_ARGS='--allow-dirty --dry-run --registry example --features feat --token sekrit -vn' \
  run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "publish-args override"; }
grep -qx 'package --list -p bbb --allow-dirty --registry example --features feat -v' \
  "$tmp/cargo.log" || fail "preflight did not carry packaging flags"
grep -qx 'publish -p bbb --allow-dirty --dry-run --registry example --features feat --token sekrit -vn' \
  "$tmp/cargo.log" || fail "publish lost override flags"

# Empty publish-args: neither command invents --locked.
: >"$tmp/cargo.log"
TEST_PUBLISH_ARGS='' run >"$tmp/log" 2>&1 \
  || { cat "$tmp/log"; fail "empty publish-args"; }
grep -qx 'package --list -p bbb' "$tmp/cargo.log" \
  || fail "empty publish-args preflight argv"
grep -qx 'publish -p bbb' "$tmp/cargo.log" \
  || fail "empty publish-args publish argv"

# An unknown publish-args flag refuses before publishing
# rather than guessing its preflight form.
: >"$tmp/cargo.log"
TEST_PUBLISH_ARGS='--frobnicate' run >"$tmp/log" 2>&1 \
  && fail "unknown publish-args flag accepted"
grep -q 'not a known cargo publish flag' "$tmp/log" \
  || fail "unknown flag message"
grep -q '^publish' "$tmp/cargo.log" \
  && fail "unknown flag reached publish" || true

# Package selection belongs to the crates input: every
# selector form in publish-args refuses before the preflight
# lists or publish ships a crate the check never saw.
for selector in '-p bbb' '--package bbb' '--package=bbb' \
  '-pbbb' '-p=bbb' '--workspace' '--exclude bbb' \
  '--exclude=bbb'; do
  : >"$tmp/cargo.log"
  TEST_PUBLISH_ARGS=$selector run >"$tmp/log" 2>&1 \
    && fail "package selector '$selector' accepted"
  grep -q 'selects packages' "$tmp/log" \
    || fail "selector '$selector' message"
  grep -q '^package --list' "$tmp/cargo.log" \
    && fail "selector '$selector' reached preflight" || true
  grep -q '^publish' "$tmp/cargo.log" \
    && fail "selector '$selector' reached publish" || true
done

# Selector spellings cargo publish does not take refuse as
# unknown flags rather than reaching publish.
for selector in '-vpbbb' '--all' '-- -p bbb'; do
  : >"$tmp/cargo.log"
  TEST_PUBLISH_ARGS=$selector run >"$tmp/log" 2>&1 \
    && fail "package selector '$selector' accepted"
  grep -q 'not a known cargo publish flag' "$tmp/log" \
    || fail "selector '$selector' message"
  grep -q '^publish' "$tmp/cargo.log" \
    && fail "selector '$selector' reached publish" || true
done

# Attached values carry into the preflight exactly as
# publish receives them.
: >"$tmp/cargo.log"
TEST_PUBLISH_ARGS='--features=feat -j4' \
  run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "attached values"; }
grep -qx 'package --list -p bbb --features=feat -j4' \
  "$tmp/cargo.log" || fail "attached values preflight argv"
grep -qx 'publish -p bbb --features=feat -j4' \
  "$tmp/cargo.log" || fail "attached values publish argv"

# A value flag with no value and an unknown short flag in a
# bundle refuse before publishing.
: >"$tmp/cargo.log"
TEST_PUBLISH_ARGS='--registry' run >"$tmp/log" 2>&1 \
  && fail "valueless --registry accepted"
grep -q "flag '--registry' needs a value" "$tmp/log" \
  || fail "valueless --registry message"
grep -q '^publish' "$tmp/cargo.log" \
  && fail "valueless --registry reached publish" || true
: >"$tmp/cargo.log"
TEST_PUBLISH_ARGS='-vx' run >"$tmp/log" 2>&1 \
  && fail "unknown short flag -vx accepted"
grep -q 'not a known cargo publish flag' "$tmp/log" \
  || fail "-vx message"
grep -q '^publish' "$tmp/cargo.log" \
  && fail "-vx reached publish" || true

echo "crates-publish tests passed"
