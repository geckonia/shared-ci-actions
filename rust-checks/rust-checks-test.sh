#!/usr/bin/env bash
# Subshell exports scope one case each; the lost change is the point.
# shellcheck disable=SC2030,SC2031
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$tmp/bin"
cat >"$tmp/bin/cargo" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CARGO_LOG"
[ "${FAKE_FAIL:-}" = "$1" ] && exit 1
exit 0
EOF
chmod +x "$tmp/bin/cargo"
run() {
  PATH="$tmp/bin:$PATH" CARGO_LOG="$tmp/cargo.log" CHECKS="$1" WORKING_DIRECTORY=. \
    bash "$here/rust-checks.sh"
}
: >"$tmp/cargo.log"; run test,fmt,doctest >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "happy"; }
printf '%s\n' "fmt --all -- --check" "test --workspace --all-targets --locked" "test --workspace --doc --locked" >"$tmp/expected"
diff "$tmp/expected" "$tmp/cargo.log" || fail "fixed order or defaults"
run bogus >"$tmp/log" 2>&1 && fail "unknown accepted"
run fmt,fmt >"$tmp/log" 2>&1 && fail "repeat accepted"
run "" >"$tmp/log" 2>&1 && fail "empty accepted"
: >"$tmp/cargo.log"
CLIPPY_ARGS="--all-targets --features gen --locked -- -D warnings" run clippy >/dev/null 2>&1 || fail "custom args"
grep -qx 'clippy --all-targets --features gen --locked -- -D warnings' "$tmp/cargo.log" || fail "custom args not passed"
FAKE_FAIL=clippy run fmt,clippy,test >"$tmp/log" 2>&1 && fail "failing check passed"
run fmt, >"$tmp/log" 2>&1 && fail "trailing comma accepted"
: >"$tmp/cargo.log"; touch "$tmp/alpha.rs"
(cd "$tmp" && PATH="$tmp/bin:$PATH" CARGO_LOG="$tmp/cargo.log" CHECKS=clippy \
  CLIPPY_ARGS='--features *' WORKING_DIRECTORY=. bash "$here/rust-checks.sh") >/dev/null 2>&1 || fail "glob args run"
grep -qx 'clippy --features \*' "$tmp/cargo.log" || fail "args glob-expanded"
: >"$tmp/cargo.log"
FMT_ARGS='' run fmt >/dev/null 2>&1 || fail "empty fmt args"
grep -qx 'fmt' "$tmp/cargo.log" || fail "empty args resurrected defaults"
echo "rust-checks tests passed"

# Extra scoped runs, generator tests, extra test lines, package.
: >"$tmp/cargo.log"
EXTRA_CLIPPY_ARGS="-p bugwarden --features gen --all-targets --locked -- -D warnings" \
GEN_BIN=geectl-gen EXTRA_TEST_ARGS="--lib http --features ureq/gzip" \
  run clippy,test,package >/dev/null 2>&1 || fail "extra legs"
printf '%s\n' \
  "clippy --workspace --all-targets --locked -- -D warnings" \
  "clippy -p bugwarden --features gen --all-targets --locked -- -D warnings" \
  "test --workspace --all-targets --locked" \
  "test --locked --features gen --bin geectl-gen" \
  "test --locked --lib http --features ureq/gzip" \
  "package --workspace --locked" >"$tmp/expected"
diff "$tmp/expected" "$tmp/cargo.log" || fail "extra legs argv"
(export GEN_BIN="a b"; run test) >"$tmp/log" 2>&1 && fail "gen-bin with space accepted"
(export EXTRA_TEST_ARGS="--lib; rm"; run test) >"$tmp/log" 2>&1 && fail "extra-test shell syntax accepted"
echo "rust-checks extra-leg tests passed"

run fmt, >"$tmp/log" 2>&1 && fail "trailing comma accepted"
(export EXTRA_CLIPPY_ARGS="-p x --locked"; run fmt,test) >"$tmp/log" 2>&1 && fail "ungated extra clippy accepted"
(export GEN_BIN=geectl-gen; run fmt) >"$tmp/log" 2>&1 && fail "gen-bin without test accepted"
(export EXTRA_TEST_ARGS="   "; run test) >"$tmp/log" 2>&1 && fail "whitespace extra-test accepted"
echo "rust-checks gating tests passed"

(export GEN_PACKAGE=geectl; run test) >"$tmp/log" 2>&1 && fail "gen-package without gen-bin accepted"
(export GEN_FEATURES=zzz; run test) >"$tmp/log" 2>&1 && fail "gen-features without gen-bin accepted"
(export GEN_BIN=geectl-gen GEN_FEATURES=""; run test) >"$tmp/log" 2>&1 && fail "empty gen-features accepted"
echo "rust-checks gen gating tests passed"
