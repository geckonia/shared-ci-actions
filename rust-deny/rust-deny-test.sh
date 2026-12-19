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
INNER
chmod +x "$dir/cargo-deny"
tar -czf "$out" -C "$stage" "cargo-deny-$version-x86_64-unknown-linux-musl"
rm -rf "$stage"
EOF
cat >"$work/bin/cargo" <<'EOF'
#!/usr/bin/env bash
printf 'cargo %s\n' "$*" >>"$DENY_LOG"
mkdir -p "$CARGO_HOME/bin"
cat >"$CARGO_HOME/bin/cargo-audit" <<'INNER'
#!/usr/bin/env bash
printf 'cargo-audit %s\n' "$*" >>"$DENY_LOG"
INNER
chmod +x "$CARGO_HOME/bin/cargo-audit"
EOF
chmod +x "$work/bin/"*
: >"$work/Cargo.lock"
run_deny() {
  (cd "$work" && PATH="$work/bin:$PATH" DENY_LOG="$work/deny.log" \
    CARGO_HOME="$work/cargo-home" HOME="$work" "$@" bash "$here/rust-deny.sh")
}
: >"$work/deny.log"
run_deny env INPUT_ALL_FEATURES=true INPUT_AUDIT=true >"$work/log" 2>&1 \
  || { cat "$work/log"; fail "positive path"; }
grep -qx 'cargo-deny --version' "$work/deny.log" || fail "deny version argv"
grep -qx 'cargo-deny --manifest-path Cargo.toml check --all-features' "$work/deny.log" \
  || fail "deny check argv"
grep -qx 'cargo install cargo-audit@0.23.0 --locked --force' "$work/deny.log" \
  || fail "audit install argv"
grep -qx 'cargo-audit audit --file ./Cargo.lock' "$work/deny.log" || fail "audit argv"
: >"$work/deny.log"
run_deny env >"$work/log" 2>&1 || { cat "$work/log"; fail "plain path"; }
grep -qx 'cargo-deny --manifest-path Cargo.toml check' "$work/deny.log" \
  || fail "plain deny argv"
grep -q 'cargo-audit' "$work/deny.log" && fail "audit ran unasked"
run_deny env FAKE_SHA_FAIL=1 >"$work/log" 2>&1 && fail "sha mismatch accepted"
echo "rust-deny tests pass"
