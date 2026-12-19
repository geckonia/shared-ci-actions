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
printf '%s\n' "${RUSTDOCFLAGS:-}" >>"$CARGO_LOG.env"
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

(export EXTRA_CLIPPY_ARGS="-p x --locked"; run fmt,test) >"$tmp/log" 2>&1 && fail "ungated extra clippy accepted"
(export GEN_BIN=geectl-gen; run fmt) >"$tmp/log" 2>&1 && fail "gen-bin without test accepted"
(export EXTRA_TEST_ARGS="   "; run test) >"$tmp/log" 2>&1 && fail "whitespace extra-test accepted"
echo "rust-checks gating tests passed"

(export GEN_PACKAGE=geectl; run test) >"$tmp/log" 2>&1 && fail "gen-package without gen-bin accepted"
(export GEN_FEATURES=zzz; run test) >"$tmp/log" 2>&1 && fail "gen-features without gen-bin accepted"
(export GEN_BIN=geectl-gen GEN_FEATURES=""; run test) >"$tmp/log" 2>&1 && fail "empty gen-features accepted"
echo "rust-checks gen gating tests passed"

# Caller RUSTDOCFLAGS survive; -D warnings appends on both doc legs.
: >"$tmp/cargo.log"; : >"$tmp/cargo.log.env"
(export RUSTDOCFLAGS="--cfg docsrs" EXTRA_DOC_ARGS="--workspace --no-deps --locked"; run doc) \
  >/dev/null 2>&1 || fail "doc legs"
printf '%s\n' "--cfg docsrs -D warnings" "--cfg docsrs -D warnings" >"$tmp/expected"
diff "$tmp/expected" "$tmp/cargo.log.env" || fail "RUSTDOCFLAGS overwritten"
: >"$tmp/cargo.log.env"
run doc >/dev/null 2>&1 || fail "doc leg without caller flags"
grep -qx -- "-D warnings" "$tmp/cargo.log.env" || fail "RUSTDOCFLAGS default"
(export GEN_BIN=geectl-gen GEN_FEATURES="-x"; run test) >"$tmp/log" 2>&1 && fail "gen-features -x accepted"
(export GEN_BIN=geectl-gen GEN_FEATURES=".."; run test) >"$tmp/log" 2>&1 && fail "gen-features .. accepted"
(export GEN_BIN=geectl-gen GEN_FEATURES="gen,-x"; run test) >"$tmp/log" 2>&1 && fail "gen-features entry -x accepted"
(export GEN_BIN=geectl-gen GEN_FEATURES="pkg?/gen,dep:serde"; run test) >/dev/null 2>&1 || fail "gen-features scoped forms rejected"
echo "rust-checks rustdoc/gen-features tests passed"

# Gen-features split must not glob-expand against the checkout.
mkdir -p "$tmp/glob/pkg!/gen" "$tmp/glob2"
touch "$tmp/glob/gen" "$tmp/glob2/alpha" "$tmp/glob2/beta"
(cd "$tmp/glob2" && export GEN_BIN=geectl-gen GEN_FEATURES='*'; run test) \
  >"$tmp/log" 2>&1 && fail "gen-features * glob-accepted"
(cd "$tmp/glob" && export GEN_BIN=geectl-gen GEN_FEATURES='pkg?/gen'; run test) \
  >/dev/null 2>&1 || fail "gen-features pkg?/gen glob-rejected"
echo "rust-checks gen-features glob tests passed"

# nextest runs the main test leg; doctest stays cargo test.
: >"$tmp/cargo.log"
TEST_RUNNER=nextest run test,doctest >/dev/null 2>&1 || fail "nextest run"
printf '%s\n' "nextest run --workspace --all-targets --locked" \
  "test --workspace --doc --locked" >"$tmp/expected"
diff "$tmp/expected" "$tmp/cargo.log" || fail "nextest argv"
(export TEST_RUNNER=nextest TEST_ARGS='--workspace -- --test-threads=1'; run test) \
  >/dev/null 2>&1 && fail "nextest libtest args accepted"
(export TEST_RUNNER=bogus; run test) >/dev/null 2>&1 \
  && fail "bogus test-runner accepted"

# --timings lands in cargo position, before the -- separator.
: >"$tmp/cargo.log"
TIMINGS=true run clippy,check,test >/dev/null 2>&1 || fail "timings run"
printf '%s\n' \
  "clippy --workspace --all-targets --locked -- -D warnings" \
  "check --workspace --all-targets --locked --timings" \
  "test --workspace --all-targets --locked --timings" >"$tmp/expected"
diff "$tmp/expected" "$tmp/cargo.log" || fail "timings argv"
echo "rust-checks nextest/timings tests passed"

# Validate delegates cache defaults and the feature fragment.
: >"$tmp/out"
ACTION_PATH="$here" CLIPPY_ARGS='--workspace --features gen' \
  GITHUB_OUTPUT="$tmp/out" GITHUB_ENV="$tmp/env" \
  bash "$here/validate.sh" >/dev/null 2>&1 || fail "validate defaults"
grep -q '^shared-key=rust-[0-9a-f]\{16\}$' "$tmp/out" \
  || fail "validate shared key fragment"
ACTION_PATH="$here" TEST_RUNNER=bogus bash "$here/validate.sh" \
  >/dev/null 2>&1 && fail "validate bogus test-runner accepted"
ACTION_PATH="$here" ASSETS_PACKAGE=geectl bash "$here/validate.sh" \
  >/dev/null 2>&1 && fail "validate ungated assets accepted"
echo "rust-checks validate tests passed"
