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
  if [ -n "${FAKE_NO_LICENSE:-}" ] || { [ -n "${FAKE_NO_LICENSE_BBB:-}" ] && [ "$4" = bbb ]; }; then
    printf 'Cargo.toml\nsrc/lib.rs\n'
  else
    printf 'Cargo.toml\n%s\nsrc/lib.rs\n' "${FAKE_LICENSE_FILE:-LICENSE}"
  fi
  exit 0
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
bbb' VERSION=1.2.3 CARGO_REGISTRY_TOKEN=test PUBLISH_ARGS=--locked \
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

echo "crates-publish tests passed"
