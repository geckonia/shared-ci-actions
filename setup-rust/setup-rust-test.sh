#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# BSD sed reads the script after a bare -i as a backup suffix;
# the attached .bak suffix parses the same on GNU and BSD sed.
sed_i() {
  sed -i.bak "$1" "$2" && rm -f "$2.bak"
}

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
CACHE_KEY_EXTRA=abc123 run >/dev/null 2>&1 || fail "extra fragment run"
grep -qx 'shared-key=rust-abc123' "$tmp/out" || fail "extra fragment"

# sccache replaces rust-cache: cache off, wrapper exported.
: >"$tmp/out"; : >"$tmp/env"
CACHE=false SCCACHE=true run >/dev/null 2>&1 || fail "sccache"
grep -qx 'shared-key=rust' "$tmp/out" || fail "sccache shared key"
grep -qx 'RUSTC_WRAPPER=sccache' "$tmp/env" || fail "sccache wrapper"
grep -qx 'SCCACHE_GHA_ENABLED=true' "$tmp/env" || fail "sccache backend"
grep -qx 'CARGO_INCREMENTAL=0' "$tmp/env" || fail "sccache incremental"

: >"$tmp/out"; : >"$tmp/env"
CACHE_RESTORE_ONLY=true run >"$tmp/log" 2>&1 || fail "restore-only"
grep -q 'cache-restore-only=true' "$tmp/log" || fail "restore-only log"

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
  'SCCACHE=true' \
  'CACHE_RESTORE_ONLY=yes' \
  'CACHE=false CACHE_RESTORE_ONLY=true' \
  'CACHE_RESTORE_ONLY=true CACHE_SAVE_IF_MAIN=false' \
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

# Every cargo spelling of one scope fragments alike: attached
# -F, --config and -Z name their scope, and value flags naming
# no scope consume their value instead of fragmenting it.
for spelling in '-Fgen' '-F gen' '--features=gen' '-F=gen' \
    '--target-dir target --features gen' '-j4 -Fgen' \
    '--exclude other -Fgen' '-qFgen' '-vqF=gen' '-qj4 -Fgen' \
    '-qp tool -Fgen' '-q -F gen'; do
  got=$(CACHE_KEY_INPUTS="$spelling" python3 "$here/cache-key.py")
  [ "$got" = "$bare" ] || fail "spelling fragments apart: $spelling -> $got"
done
for spelling in '--release' '--profile release' '--profile=release' \
    '--cargo-profile release' '--cargo-profile=release' \
    '-r' '-qr' '-rq' '-vqr'; do
  got=$(CACHE_KEY_INPUTS="$spelling" python3 "$here/cache-key.py")
  [ "$got" != default ] || fail "profile not in fragment: $spelling"
  [ -z "${profile_fragment:-}" ] || [ "$got" = "$profile_fragment" ] \
    || fail "profile spellings differ: $spelling"
  profile_fragment=$got
done
config_a=$(CACHE_KEY_INPUTS='--config build.rustflags=-Cforce' \
  python3 "$here/cache-key.py")
config_b=$(CACHE_KEY_INPUTS='--config=build.rustflags=-Cforce' \
  python3 "$here/cache-key.py")
config_c=$(CACHE_KEY_INPUTS='--config build.rustflags=-Cdebuginfo=0' \
  python3 "$here/cache-key.py")
[ "$config_a" = "$config_b" ] || fail "config spellings differ"
[ "$config_a" != default ] && [ "$config_a" != "$config_c" ] \
  || fail "config scope not in fragment"
unstable_a=$(CACHE_KEY_INPUTS='-Zbuild-std' python3 "$here/cache-key.py")
unstable_b=$(CACHE_KEY_INPUTS='-Z build-std' python3 "$here/cache-key.py")
[ "$unstable_a" = "$unstable_b" ] && [ "$unstable_a" != default ] \
  || fail "unstable scope not in fragment"
for spelling in '-qZbuild-std' '-qZ=build-std' '-qZ build-std'; do
  got=$(CACHE_KEY_INPUTS="$spelling" python3 "$here/cache-key.py")
  [ "$got" = "$unstable_a" ] || fail "unstable cluster differs: $spelling"
done
# A bare feature list separates on space, comma, tab, or
# newline alike, matching the assets-drift features input.
sep_fragment=""
for sep in 'gen serde' 'gen,serde' 'gen, serde' \
    "$(printf 'gen\tserde')" "$(printf 'gen\nserde')"; do
  got=$(CACHE_KEY_FEATURES="$sep" python3 "$here/cache-key.py")
  [ "$got" != default ] && [ "$got" != "$bare" ] \
    || fail "feature list scope not in fragment"
  [ -z "$sep_fragment" ] || [ "$got" = "$sep_fragment" ] \
    || fail "feature separators differ"
  sep_fragment=$got
done
echo "setup-rust cache-key tests passed"

# Every cache action forwards the ref, outcome, and save
# policy to the shared cache report, and the save-if
# expression honors restore-only before save-if-main.
for action in "$here/action.yml" "$here/../rust-checks/action.yml" \
              "$here/../assets-drift/action.yml"; do
  # shellcheck disable=SC2016
  for line in 'REF: ${{ github.ref }}' \
              'CACHE_OUTCOME: ${{ steps.cache.outcome }}' \
              'CACHE_RESTORE_ONLY: ${{ inputs.cache-restore-only }}'; do
    # shellcheck disable=SC2016
    grep -qF "$line" "$action" \
      || fail "cache report input not forwarded: $line in $action"
  done
  grep -q "cache-restore-only != 'true'" "$action" \
    || fail "save-if does not honor restore-only: $action"
done

# The cache report names restore and save policy per ref in
# the log and the step summary. The save field is the policy
# for the ref: the save itself runs in the post step.
report() {
  GITHUB_STEP_SUMMARY="$tmp/summary.md" bash "$here/cache-report.sh"
}
: >"$tmp/summary.md"
CACHE_HIT=true CACHE_OUTCOME=success SHARED_KEY=rust-default \
  REF=refs/heads/main report >"$tmp/log" 2>&1 || fail "report hit main"
grep -qx 'cache rust shared-key=rust-default restore=hit save=save-main ref=refs/heads/main' \
  "$tmp/log" || fail "report hit main line"
grep -qx -- '- cache rust shared-key=rust-default restore=hit save=save-main ref=refs/heads/main' \
  "$tmp/summary.md" || fail "report hit main summary"
: >"$tmp/summary.md"
CACHE_HIT=false CACHE_OUTCOME=success SHARED_KEY=rust-default \
  REF=refs/pull/7/merge report >"$tmp/log" 2>&1 || fail "report miss pull"
grep -qx 'cache rust shared-key=rust-default restore=miss-or-partial save=restore-only ref=refs/pull/7/merge' \
  "$tmp/log" || fail "report miss pull line"
CACHE_HIT=true CACHE_OUTCOME=success SHARED_KEY=rust-default \
  CACHE_RESTORE_ONLY=true REF=refs/heads/main report >"$tmp/log" 2>&1 \
  || fail "report restore-only main"
grep -q 'restore=hit save=restore-only' "$tmp/log" \
  || fail "report restore-only main line"
CACHE_OUTCOME=skipped SHARED_KEY=rust-default REF=refs/tags/v1.0.0 \
  report >"$tmp/log" 2>&1 || fail "report tag"
grep -q 'restore=skipped-tag save=none-tag' "$tmp/log" \
  || fail "report tag line"
CACHE_OUTCOME=skipped SHARED_KEY=rust-default REF=refs/heads/main \
  report >"$tmp/log" 2>&1 || fail "report not-run"
grep -q 'restore=skipped-not-run save=none' "$tmp/log" \
  || fail "report not-run line"
mkdir -p "$tmp/sccache-bin"
printf '#!/usr/bin/env bash\nexit 0\n' >"$tmp/sccache-bin/sccache"
chmod +x "$tmp/sccache-bin/sccache"
CACHE=false SCCACHE=true REF=refs/heads/main \
  PATH="$tmp/sccache-bin:$PATH" report >"$tmp/log" 2>&1 \
  || fail "report sccache"
grep -q 'cache rust shared-key=unknown restore=off save=none' "$tmp/log" \
  || fail "report sccache rust line"
grep -q 'cache sccache backend=github-actions restore=per-object save=per-object' \
  "$tmp/log" || fail "report sccache line"
# Without the binary (validation or install failed first)
# the report must not claim per-object caching happened.
mkdir -p "$tmp/no-sccache-bin"
for tool in bash grep printf; do
  ln -sf "$(command -v "$tool")" "$tmp/no-sccache-bin/$tool"
done
CACHE=false SCCACHE=true REF=refs/heads/main \
  PATH="$tmp/no-sccache-bin" report >"$tmp/log" 2>&1 \
  || fail "report sccache absent"
grep -q 'cache sccache backend=github-actions restore=skipped-not-run save=none' \
  "$tmp/log" || fail "report sccache absent line"
CACHE_OUTCOME='' SHARED_KEY=rust-default REF=refs/heads/main \
  report >"$tmp/log" 2>&1 || fail "report empty outcome"
grep -q 'restore=unknown save=none' "$tmp/log" \
  || fail "report empty outcome line"
if CACHE_HIT=yes report >/dev/null 2>&1; then
  fail "report accepted an invalid cache-hit"
fi
echo "setup-rust cache-report tests passed"
# shellcheck disable=SC2016
grep -q 'INPUT_TIMINGS: ${{ inputs.timings }}' \
  "$here/../rust-checks/action.yml" \
  || fail "timings not forwarded to the assets leg"
echo "setup-rust cache summary tests passed"

# Pin guard: a minimal tree holding every required pin passes
# with no docker pin anywhere; a vanished pin, a second value,
# a script pin apart from its action pin, a missing outdated
# pin, an apt install outside the lld exemption, and a missing
# lld line each fail.
pins="$tmp/pins"
mkdir -p "$pins/freshness" "$pins/rust-deny" "$pins/setup-rust" \
  "$pins/rust-checks" "$pins/actionlint"
sha=$(printf '%040d' 0)
cat >"$pins/freshness/action.yml" <<EOF
runs:
  using: composite
  steps:
    - uses: taiki-e/install-action@$sha
      with:
        tool: cargo-machete@0.10.1
    - uses: taiki-e/install-action@$sha
      with:
        tool: cargo-audit@0.23.0
    - uses: taiki-e/install-action@$sha
      with:
        tool: cargo-deny@0.21.0
EOF
cat >"$pins/freshness/freshness.sh" <<'EOF'
machete_version=0.10.1
audit_version=0.23.0
deny_version=0.21.0
outdated_version=0.19.0
cargo install "cargo-outdated@$outdated_version" --locked
EOF
cat >"$pins/rust-deny/action.yml" <<'EOF'
runs:
  using: composite
  steps:
    - uses: taiki-e/install-action@0000000000000000000000000000000000000000
      with:
        tool: cargo-audit@0.23.0
EOF
cat >"$pins/rust-deny/rust-deny.sh" <<'EOF'
version=0.21.0
audit_version=0.23.0
EOF
cat >"$pins/setup-rust/action.yml" <<EOF
runs:
  using: composite
  steps:
    - uses: dtolnay/rust-toolchain@$sha
    - uses: Swatinem/rust-cache@$sha
    - uses: actions/github-script@$sha
    - uses: crate-ci/typos@$sha
    - uses: actions/dependency-review-action@$sha
    - uses: actions/attest-build-provenance@$sha
    - uses: github/codeql-action/init@$sha
    - uses: github/codeql-action/analyze@$sha
    - uses: taiki-e/install-action@$sha
      with:
        tool: cargo-nextest@0.9.154
    - uses: taiki-e/install-action@$sha
      with:
        tool: sccache@0.21.0
    - uses: taiki-e/install-action@$sha
      with:
        tool: mold@3.0.0
    - shell: bash
      run: sudo apt-get install -y -qq lld
EOF
cat >"$pins/rust-checks/action.yml" <<'EOF'
runs:
  using: composite
  steps:
    - shell: bash
      run: sudo apt-get install -y -qq lld
EOF
{
  echo 'runs:'
  echo '  using: composite'
  echo '  steps:'
  echo '    - shell: bash'
  echo '      env:'
  echo '        ACTIONLINT_VERSION: 1.7.12'
  printf '        ACTIONLINT_SHA256: %064d\n' 0
  echo '      run: "true"'
} >"$pins/actionlint/action.yml"
bash "$here/pin-guard.sh" "$pins" >"$tmp/log" 2>&1 \
  || { cat "$tmp/log"; fail "pin guard fixture"; }
pin_case() { # name mutation-command...
  local name=$1; shift
  rm -rf "$tmp/pins-case"
  cp -R "$pins" "$tmp/pins-case"
  "$@"
  if bash "$here/pin-guard.sh" "$tmp/pins-case" >/dev/null 2>&1; then
    fail "pin guard accepted: $name"
  fi
}
pin_case "rust-cache pin vanished" \
  sed_i '/Swatinem\/rust-cache/d' "$tmp/pins-case/setup-rust/action.yml"
pin_case "second sccache value" \
  bash -c "printf '    - uses: taiki-e/install-action@$sha\n      with:\n        tool: sccache@9.9.9\n' >>'$tmp/pins-case/rust-checks/action.yml'"
pin_case "script pin apart from action pin" \
  sed_i 's/^machete_version=.*/machete_version=0.0.1/' \
    "$tmp/pins-case/freshness/freshness.sh"
pin_case "outdated pin vanished" \
  sed_i '/^outdated_version=/d' "$tmp/pins-case/freshness/freshness.sh"
pin_case "apt install outside lld exemption" \
  bash -c "printf '    - shell: bash\n      run: sudo apt-get install -y -qq gcc\n' >>'$tmp/pins-case/rust-checks/action.yml'"
pin_case "lld line vanished" \
  sed_i '/apt-get install/d' "$tmp/pins-case/rust-checks/action.yml"
pin_case "incomplete typos copy" \
  bash -c "echo '    - uses: crate-ci/typos@v1' >>'$tmp/pins-case/rust-checks/action.yml'"
pin_case "incomplete tool copy" \
  bash -c "printf '    - uses: taiki-e/install-action@$sha\n      with:\n        tool: sccache@latest\n' >>'$tmp/pins-case/rust-checks/action.yml'"
pin_case "incomplete actionlint version copy" \
  bash -c "printf '    - shell: bash\n      env:\n        ACTIONLINT_VERSION: latest\n      run: true\n' >>'$tmp/pins-case/rust-checks/action.yml'"
pin_case "incomplete codeql copy" \
  bash -c "echo '    - uses: github/codeql-action/init@v3' >>'$tmp/pins-case/rust-checks/action.yml'"
pin_case "quoted typos copy" \
  bash -c "echo '    - \"uses\" : crate-ci/typos@v1' >>'$tmp/pins-case/rust-checks/action.yml'"
pin_case "flow tool copy" \
  bash -c "printf '    - uses: taiki-e/install-action@$sha\n      with: {tool: sccache@latest}\n' >>'$tmp/pins-case/rust-checks/action.yml'"
pin_case "quoted actionlint version copy" \
  bash -c "printf '    - shell: bash\n      env: {\"ACTIONLINT_VERSION\" : latest}\n      run: true\n' >>'$tmp/pins-case/rust-checks/action.yml'"
pin_case "codeql pair split" \
  sed_i "s|codeql-action/analyze@$sha|codeql-action/analyze@$(printf '%040d' 1)|" \
    "$tmp/pins-case/setup-rust/action.yml"
echo "setup-rust pin-guard tests passed"
echo "setup-rust tests passed"
