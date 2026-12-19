#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$tmp/bin"
cat >"$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"/crates/aaa/"*) printf '200' ;;
  *"/crates/bbb/"*) printf '%s' "${FAKE_BBB:-404}" ;;
  *) printf '500' ;;
esac
EOF
cat >"$tmp/bin/cargo" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CARGO_LOG"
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
FAKE_BBB=500 run >"$tmp/log" 2>&1 && fail "unknown state published"
grep -q 'unknown state' "$tmp/log" || fail "unknown message"
VERSION=v1.2.3 PATH="$tmp/bin:$PATH" CARGO_LOG="$tmp/cargo.log" CRATES=aaa \
  CARGO_REGISTRY_TOKEN=test WORKING_DIRECTORY=. \
  bash "$here/crates-publish.sh" >"$tmp/log" 2>&1 && fail "v-prefixed version accepted"
echo "crates-publish tests passed"
