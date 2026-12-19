#!/usr/bin/env bash
# Validation tests fail before download; stubbed positive
# path covers download, checksum, extract, deny and audit argv.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
printf '[package]\nname = "fixture"\n' > "$work/Cargo.toml"

fail() { echo "FAIL: $*" >&2; exit 1; }
expect_fail() {
  if (cd "$work" && env "$@" bash "$here/rust-deny.sh") 2>/dev/null; then
    echo "expected failure: $*" >&2
    exit 1
  fi
}

expect_fail INPUT_AUDIT=yes
expect_fail INPUT_ALL_FEATURES=yes
expect_fail INPUT_MANIFEST=/etc/passwd
expect_fail INPUT_MANIFEST=../Cargo.toml
expect_fail INPUT_MANIFEST=missing.toml


# Positive path: stub curl/uname/sha256sum/cargo, real tar.
mkdir -p "$work/bin" "$work/cargo-home"
cat >"$work/bin/uname" <<'EOF'
#!/usr/bin/env bash
case "$1" in -s) echo Linux ;; -m) echo x86_64 ;; esac
EOF
cat >"$work/bin/sha256sum" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
[ "${FAKE_SHA_FAIL:-}" = 1 ] && exit 1
exit 0
EOF
cat >"$work/bin/curl" <<'EOF'
#!/usr/bin/env bash
out=""; url=""
while [ $# -gt 0 ]; do
  case "$1" in -o) out=$2; shift 2 ;; *) url=$1; shift ;; esac
done
version=$(printf '%s' "$url" | sed -n 's|.*/download/\([^/]*\)/.*|\1|p')
stage=$(mktemp -d)
dir="$stage/cargo-deny-$version-x86_64-unknown-linux-musl"
mkdir -p "$dir"
cat >"$dir/cargo-deny" <<'INNER'
#!/usr/bin/env bash
printf 'cargo-deny %s\n' "$*" >>"$DENY_LOG"
if [ "${1:-}" = --version ]; then
  stub_version=$(basename "$(dirname "$0")" \
    | sed 's/^cargo-deny-//;s/-x86_64.*//')
  echo "cargo-deny ${DENY_STUB_VERSION:-$stub_version}"
fi
INNER
chmod +x "$dir/cargo-deny"
tar -czf "$out" -C "$stage" "cargo-deny-$version-x86_64-unknown-linux-musl"
rm -rf "$stage"
EOF
mkdir -p "$work/cargo-home/bin"
cat >"$work/cargo-home/bin/cargo-audit" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  echo "cargo-audit ${AUDIT_STUB_VERSION:-0.23.0}"
  exit 0
fi
printf 'cargo-audit %s\n' "$*" >>"$DENY_LOG"
EOF
chmod +x "$work/cargo-home/bin/cargo-audit"
chmod +x "$work/bin/"*
: >"$work/Cargo.lock"
run_deny() {
  (cd "$work" && PATH="$work/bin:$PATH" DENY_LOG="$work/deny.log" \
    CARGO_HOME="$work/cargo-home" HOME="$work" "$@" bash "$here/rust-deny.sh")
}
check_combo() {
  # $1 all-features, $2 audit, $3 expected deny check argv line,
  # $4 audit expected: yes or no. The whole stub log must match.
  : >"$work/deny.log"
  run_deny env INPUT_ALL_FEATURES="$1" INPUT_AUDIT="$2" >"$work/log" 2>&1 \
    || { cat "$work/log"; fail "combo all-features=$1 audit=$2"; }
  {
    echo 'cargo-deny --version'
    echo "$3"
    if [ "$4" = yes ]; then
      echo 'cargo-audit audit --file ./Cargo.lock'
    fi
  } >"$work/expected"
  diff "$work/expected" "$work/deny.log" \
    || fail "argv all-features=$1 audit=$2"
}
# --all-features is a cargo-deny global option: it precedes check.
check_combo true true \
  'cargo-deny --manifest-path Cargo.toml --all-features check' yes
check_combo true false \
  'cargo-deny --manifest-path Cargo.toml --all-features check' no
check_combo false true \
  'cargo-deny --manifest-path Cargo.toml check' yes
check_combo false false \
  'cargo-deny --manifest-path Cargo.toml check' no
# Unset inputs default to all-features and audit off.
: >"$work/deny.log"
run_deny env >"$work/log" 2>&1 || { cat "$work/log"; fail "default path"; }
{
  echo 'cargo-deny --version'
  echo 'cargo-deny --manifest-path Cargo.toml check'
} >"$work/expected"
diff "$work/expected" "$work/deny.log" || fail "default argv"
# A manifest in a subdirectory moves the audit lockfile with it.
mkdir -p "$work/sub"
printf '[package]\nname = "fixture"\n' >"$work/sub/Cargo.toml"
: >"$work/deny.log"
run_deny env INPUT_MANIFEST=sub/Cargo.toml INPUT_ALL_FEATURES=true \
  INPUT_AUDIT=true >"$work/log" 2>&1 \
  || { cat "$work/log"; fail "subdir manifest path"; }
{
  echo 'cargo-deny --version'
  echo 'cargo-deny --manifest-path sub/Cargo.toml --all-features check'
  echo 'cargo-audit audit --file sub/Cargo.lock'
} >"$work/expected"
diff "$work/expected" "$work/deny.log" || fail "subdir manifest argv"
run_deny env FAKE_SHA_FAIL=1 >"$work/log" 2>&1 && fail "sha mismatch accepted"
# A stale downloaded cargo-deny or installed cargo-audit fails
# the version assert instead of running as the pin.
run_deny env DENY_STUB_VERSION=0.0.1-stale >"$work/log" 2>&1 \
  && fail "stale cargo-deny accepted"
run_deny env INPUT_AUDIT=true AUDIT_STUB_VERSION=0.0.1-stale \
  >"$work/log" 2>&1 && fail "stale cargo-audit accepted"
echo "rust-deny tests pass"
