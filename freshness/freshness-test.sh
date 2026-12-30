#!/usr/bin/env bash
# Tests for freshness.sh with stub cargo and stub check-tool
# binaries recording their calls, in a fixture project whose
# own-crate requirement matches its Cargo.lock. The tools live under a stub
# CARGO_HOME: freshness.sh runs them by installed path, so a stub
# cargo recording `machete`, `outdated`, `audit`, or `deny` as its
# first argument means the alias-shadowable form came back.
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
# Physical path: toml-lock.py refuses symlinked scan-path
# components, and a logical temporary path can carry one.
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/cargo-home/bin"
cat > "$tmp/bin/cargo" <<'STUB'
#!/usr/bin/env bash
printf 'cargo %s\n' "$*" >> "$CARGO_LOG"
if [ -n "${CARGO_FAIL_ON:-}" ] && [ "$1" = "$CARGO_FAIL_ON" ]; then
  exit 1
fi
STUB
chmod +x "$tmp/bin/cargo"
for tool in cargo-machete cargo-outdated cargo-audit cargo-deny; do
  cat > "$tmp/cargo-home/bin/$tool" <<'STUB'
#!/usr/bin/env bash
if { [ "$(basename "$0")" != cargo-outdated ] && [ "${1:-}" = --version ]; } || { [ "$(basename "$0")" = cargo-outdated ] && [ "${1:-}" = outdated ] && [ "${2:-}" = --version ]; }; then
  case "$(basename "$0")" in
    cargo-machete) version=0.10.1 ;;
    cargo-audit) version=0.23.0 ;;
    cargo-deny) version=0.21.0 ;;
    *) version=${STUB_VERSION:-0.19.0} ;;
  esac
  if [ "${STALE_TOOL:-}" = "$(basename "$0")" ]; then
    version=0.0.1-stale
  fi
  # cargo-machete --version prints the bare version.
  if [ "$(basename "$0")" = cargo-machete ]; then
    echo "$version"
  else
    echo "$(basename "$0") $version"
  fi
  exit 0
fi
printf '%s%s\n' "$(basename "$0")" "${*:+ $*}" >> "$CARGO_LOG"
if [ -n "${TOOL_FAIL_ON:-}" ] && [ "$(basename "$0")" = "$TOOL_FAIL_ON" ]; then
  exit 1
fi
STUB
  chmod +x "$tmp/cargo-home/bin/$tool"
done
export PATH="$tmp/bin:$PATH"
export CARGO_LOG="$tmp/cargo.log"
export CARGO_HOME="$tmp/cargo-home"

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

# toml-lock.py needs Python 3.11 or newer (tomllib) and
# the yaml-guards checks need PyYAML, and the host python3
# may be older while python qualifies: probe once, before
# any helper runs it, for an interpreter meeting both, and
# use it for every Python call in this test. The fallback
# fixture at the end links this same interpreter.
host_python=""
for candidate in python3 python; do
  candidate_path=$(type -P "$candidate" || true)
  [ -n "$candidate_path" ] || continue
  case $candidate_path in
    /*) ;;
    */*) candidate_path=$PWD/$candidate_path ;;
  esac
  if "$candidate_path" \
      -c 'import sys, yaml; sys.exit(sys.version_info < (3, 11))' \
      >/dev/null 2>&1; then
    host_python=$candidate_path
    break
  fi
done
[ -n "$host_python" ] \
  || fail "no host python3 or python meets Python 3.11 with PyYAML"

mkdir -p "$tmp/project"
cat > "$tmp/project/Cargo.toml" <<'EOF'
[package]
name = "fixture"
version = "0.1.0"

[dependencies]
opensuse-spec-model = "0.5.7"
serde = "1.0.0"
EOF
cat > "$tmp/project/Cargo.lock" <<'EOF'
[[package]]
name = "opensuse-spec-model"
version = "0.5.7"

[[package]]
name = "serde"
version = "1.0.219"
EOF
run_freshness() {
  (cd "$tmp/project" && bash "$script_dir/freshness.sh")
}

# All checks run in fixed order. The prebuilt tools are present
# as stubs and the pinned cargo-outdated skips its install. The
# check tools run by binary name, not through cargo.
: > "$CARGO_LOG"
INPUT_CHECKS="deny,audit,outdated,machete,lockfile" \
  run_freshness > /dev/null
cat > "$tmp/expected" <<'EOF'
cargo metadata --locked --format-version 1
cargo-machete
cargo-outdated outdated --exit-code 1
cargo-audit audit
cargo-deny check
EOF
diff "$tmp/expected" "$CARGO_LOG" || fail "all-checks call order"

# A subset runs only its tools.
: > "$CARGO_LOG"
INPUT_CHECKS="lockfile audit deny" run_freshness > /dev/null
cat > "$tmp/expected" <<'EOF'
cargo metadata --locked --format-version 1
cargo-audit audit
cargo-deny check
EOF
diff "$tmp/expected" "$CARGO_LOG" || fail "subset call order"

# An advisories-only deny run passes its categories through.
: > "$CARGO_LOG"
INPUT_CHECKS="deny" INPUT_DENY_ARGS="check advisories" \
  run_freshness > /dev/null
cat > "$tmp/expected" <<'EOF'
cargo-deny check advisories
EOF
diff "$tmp/expected" "$CARGO_LOG" || fail "deny-args call order"

# Unknown, empty, and repeated checks fail before any cargo call.
for bad in "bogus" "" "audit,audit"; do
  : > "$CARGO_LOG"
  if INPUT_CHECKS="$bad" run_freshness > /dev/null 2>&1; then
    fail "checks input accepted: '$bad'"
  fi
  [ ! -s "$CARGO_LOG" ] || fail "cargo called for bad input: '$bad'"
done

# deny-args outside the check categories fails before any cargo
# call: an option such as --allow weakens the enforced policy, and
# a non-check subcommand checks nothing.
for bad in "" "fetch" "check --allow unlicensed" "check --offline" \
    "check advisories advisories" "check all advisories" "check bogus"; do
  : > "$CARGO_LOG"
  if INPUT_CHECKS="deny" INPUT_DENY_ARGS="$bad" \
      run_freshness > /dev/null 2>&1; then
    fail "deny-args input accepted: '$bad'"
  fi
  [ ! -s "$CARGO_LOG" ] || fail "cargo called for bad deny-args: '$bad'"
done

# A failing check tool fails the script.
if TOOL_FAIL_ON=cargo-audit INPUT_CHECKS="audit" \
    run_freshness > /dev/null 2>&1; then
  fail "failing cargo-audit accepted"
fi

# A stale .exe beside the real tool runs nothing on a non-Windows
# runner: the installed binary is the check.
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) ;;
  *)
    cat > "$tmp/cargo-home/bin/cargo-audit.exe" <<'STUB'
#!/usr/bin/env bash
printf 'cargo-audit.exe\n' >> "$CARGO_LOG"
STUB
    chmod +x "$tmp/cargo-home/bin/cargo-audit.exe"
    : > "$CARGO_LOG"
    if TOOL_FAIL_ON=cargo-audit INPUT_CHECKS="audit" \
        run_freshness > /dev/null 2>&1; then
      fail "stale .exe masked a failing cargo-audit"
    fi
    if grep -q 'cargo-audit\.exe' "$CARGO_LOG"; then
      fail ".exe ran on a non-Windows runner"
    fi
    rm "$tmp/cargo-home/bin/cargo-audit.exe"
    ;;
esac

# On a Windows runner the .exe installed name is the tool.
cat > "$tmp/bin/uname" <<'STUB'
#!/usr/bin/env bash
printf 'MINGW64_NT-10.0\n'
STUB
chmod +x "$tmp/bin/uname"
cat > "$tmp/cargo-home/bin/cargo-audit.exe" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  echo "cargo-audit 0.23.0"
  exit 0
fi
printf 'cargo-audit.exe %s\n' "$*" >> "$CARGO_LOG"
STUB
chmod +x "$tmp/cargo-home/bin/cargo-audit.exe"
: > "$CARGO_LOG"
INPUT_CHECKS="audit" run_freshness > /dev/null \
  || fail "Windows .exe tool rejected"
grep -qx 'cargo-audit.exe audit' "$CARGO_LOG" \
  || fail "Windows .exe tool not run: $(cat "$CARGO_LOG")"
rm "$tmp/bin/uname" "$tmp/cargo-home/bin/cargo-audit.exe"

# check all is a deny category standing alone.
: > "$CARGO_LOG"
INPUT_CHECKS="deny" INPUT_DENY_ARGS="check all" \
  run_freshness > /dev/null \
  || fail "deny-args check all rejected"
grep -qx 'cargo-deny check all' "$CARGO_LOG" \
  || fail "deny check all not run: $(cat "$CARGO_LOG")"

# A Windows CARGO_HOME with backslash separators and a drive
# root is absolute: the tool path names the installed .exe under
# it, in either separator spelling. The fixture directory is
# named for the drive so the converted path resolves here.
cat > "$tmp/bin/uname" <<'STUB'
#!/usr/bin/env bash
printf 'MINGW64_NT-10.0\n'
STUB
chmod +x "$tmp/bin/uname"
mkdir -p "$tmp/C:/cargo-home/bin"
cat > "$tmp/C:/cargo-home/bin/cargo-audit.exe" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  echo "cargo-audit 0.23.0"
  exit 0
fi
printf 'windows cargo-audit.exe %s\n' "$*" >> "$CARGO_LOG"
STUB
chmod +x "$tmp/C:/cargo-home/bin/cargo-audit.exe"
for cargo_home in 'C:\cargo-home' 'C:/cargo-home'; do
  : > "$CARGO_LOG"
  (cd "$tmp" && CARGO_HOME="$cargo_home" INPUT_CHECKS="audit" \
    bash "$script_dir/freshness.sh" > /dev/null) \
    || fail "Windows CARGO_HOME rejected: $cargo_home"
  grep -qx 'windows cargo-audit.exe audit' "$CARGO_LOG" \
    || fail "Windows CARGO_HOME tool not run: $cargo_home"
done
# A drive-relative CARGO_HOME resolves under the working
# directory, not as an absolute path.
mkdir -p "$tmp/C:cargo-home/bin"
cat > "$tmp/C:cargo-home/bin/cargo-audit.exe" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  echo "cargo-audit 0.23.0"
  exit 0
fi
printf 'drive-relative cargo-audit.exe %s\n' "$*" >> "$CARGO_LOG"
STUB
chmod +x "$tmp/C:cargo-home/bin/cargo-audit.exe"
: > "$CARGO_LOG"
(cd "$tmp" && CARGO_HOME='C:cargo-home' INPUT_CHECKS="audit" \
  bash "$script_dir/freshness.sh" > /dev/null) \
  || fail "drive-relative CARGO_HOME rejected"
grep -qx 'drive-relative cargo-audit.exe audit' "$CARGO_LOG" \
  || fail "drive-relative CARGO_HOME tool not run"
rm "$tmp/bin/uname"

# A stale cargo-outdated installs the pin without --force.
: > "$CARGO_LOG"
STUB_VERSION=0.18.0 INPUT_CHECKS="outdated" \
  run_freshness > /dev/null
grep -qx 'cargo install cargo-outdated@0.19.0 --locked' "$CARGO_LOG" \
  || fail "stale cargo-outdated not installed: $(cat "$CARGO_LOG")"

# A stale prebuilt tool fails instead of running as the pin:
# the version assert runs before the check, so nothing logs.
for pair in "machete cargo-machete" "audit cargo-audit" "deny cargo-deny"; do
  # shellcheck disable=SC2086
  set -- $pair
  : > "$CARGO_LOG"
  if STALE_TOOL="$2" INPUT_CHECKS="$1" \
      run_freshness > /dev/null 2>&1; then
    fail "stale $2 accepted"
  fi
  [ ! -s "$CARGO_LOG" ] || fail "stale $2 ran its check"
done

# A missing prebuilt tool fails instead of skipping its check.
mv "$tmp/cargo-home/bin/cargo-audit" "$tmp/cargo-audit.bak"
if INPUT_CHECKS="audit" run_freshness > /dev/null 2>&1; then
  fail "missing cargo-audit accepted"
fi
mv "$tmp/cargo-audit.bak" "$tmp/cargo-home/bin/cargo-audit"

# Validate-only mode names the prebuilt tools to install.
: > "$tmp/out"
GITHUB_OUTPUT="$tmp/out" FRESHNESS_VALIDATE_ONLY=1 \
  INPUT_CHECKS="audit,lockfile" run_freshness > /dev/null
grep -qx 'audit=true' "$tmp/out" || fail "validate output audit"
grep -qx 'deny=false' "$tmp/out" || fail "validate output deny"

# The run step pins validate-only off against an inherited job
# environment, and an unknown value fails instead of running.
# Parsed env counts: a quoted or spaced env key is the same
# key to GitHub and invisible to a plain-spelling count.
[ "$("$host_python" "$script_dir/../yaml-guards/check.py" env-count \
    "$script_dir/action.yml" FRESHNESS_VALIDATE_ONLY 1)" -eq 1 ] \
  || fail "validate step does not pin validate-only on"
[ "$("$host_python" "$script_dir/../yaml-guards/check.py" env-count \
    "$script_dir/action.yml" FRESHNESS_VALIDATE_ONLY 0)" -eq 1 ] \
  || fail "run step does not pin validate-only off against inherited job env"
[ "$("$host_python" "$script_dir/../yaml-guards/check.py" env-values \
    FRESHNESS_VALIDATE_ONLY "$script_dir/action.yml" \
    | wc -l | tr -d ' ')" -eq 2 ] \
  || fail "validate-only env occurrences"
if FRESHNESS_VALIDATE_ONLY=yes INPUT_CHECKS="lockfile" \
    run_freshness > /dev/null 2>&1; then
  fail "unknown validate-only value accepted"
fi
: > "$CARGO_LOG"
FRESHNESS_VALIDATE_ONLY=0 INPUT_CHECKS="lockfile" \
  run_freshness > /dev/null
grep -qx 'cargo metadata --locked --format-version 1' "$CARGO_LOG" \
  || fail "validate-only 0 did not run the check"

# Own-crate requirements hold to the Cargo.lock version: a
# diverged requirement fails the lockfile check naming the
# requirement and the locked version, and a requirement outside
# the plain X.Y.Z shape fails closed.
toml_lock() { "$host_python" "$script_dir/toml-lock.py" "$@"; }
expect_fail_named() {
  local name=$1 pattern=$2
  shift 2
  if "$@" > "$tmp/toml-lock.log" 2>&1; then
    fail "$name accepted"
  fi
  grep -qF "$pattern" "$tmp/toml-lock.log" \
    || fail "$name message: $(cat "$tmp/toml-lock.log")"
}
make_case() {
  case_dir="$tmp/case-$1"
  rm -rf "$case_dir"
  mkdir -p "$case_dir"
}
run_lockfile_in() {
  (cd "$1" && INPUT_CHECKS=lockfile bash "$script_dir/freshness.sh")
}

make_case diverged
cat > "$case_dir/Cargo.toml" <<'EOF'
[package]
name = "fixture"
version = "0.1.0"

[dependencies]
opensuse-spec-model = "0.5.1"
EOF
cat > "$case_dir/Cargo.lock" <<'EOF'
[[package]]
name = "opensuse-spec-model"
version = "0.5.7"
EOF
expect_fail_named "diverged own crate" \
  "requires opensuse-spec-model 0.5.1, Cargo.lock has 0.5.7" \
  run_lockfile_in "$case_dir"
toml_lock rewrite "$case_dir" > /dev/null \
  || fail "diverged rewrite"
grep -qx 'opensuse-spec-model = "0.5.7"' "$case_dir/Cargo.toml" \
  || fail "diverged rewrite content: $(cat "$case_dir/Cargo.toml")"
run_lockfile_in "$case_dir" > /dev/null \
  || fail "aligned lockfile check after rewrite"

# A commented requirement keeps its trailing whitespace:
# only the version inside the quotes changes, in the string
# and inline-table forms alike.
make_case trailing-ws
printf '%s\n' '[package]' 'name = "fixture"' 'version = "0.1.0"' \
  '' '[dependencies]' > "$case_dir/Cargo.toml"
printf 'geectl = "0.5.1" # keep   \n' >> "$case_dir/Cargo.toml"
printf 'rpmcrab = { version = "0.4.0" } # keep\t \n' \
  >> "$case_dir/Cargo.toml"
cat > "$case_dir/Cargo.lock" <<'EOF'
[[package]]
name = "geectl"
version = "0.5.10"

[[package]]
name = "rpmcrab"
version = "0.4.8"
EOF
toml_lock rewrite "$case_dir" > /dev/null \
  || fail "trailing whitespace rewrite"
printf '%s\n' '[package]' 'name = "fixture"' 'version = "0.1.0"' \
  '' '[dependencies]' > "$case_dir/want.toml"
printf 'geectl = "0.5.10" # keep   \n' >> "$case_dir/want.toml"
printf 'rpmcrab = { version = "0.4.8" } # keep\t \n' \
  >> "$case_dir/want.toml"
cmp "$case_dir/want.toml" "$case_dir/Cargo.toml" \
  || fail "trailing whitespace not preserved: $(sed -n l "$case_dir/Cargo.toml")"

for req in '>=0.5.1, <0.6' '0.5' '0.5.*' '~0.5.1'; do
  make_case complex
  cat > "$case_dir/Cargo.toml" <<EOF
[package]
name = "fixture"
version = "0.1.0"

[dependencies]
opensuse-spec-model = "$req"
EOF
  cat > "$case_dir/Cargo.lock" <<'EOF'
[[package]]
name = "opensuse-spec-model"
version = "0.5.7"
EOF
  expect_fail_named "non-plain requirement $req" \
    "is not a plain X.Y.Z requirement" \
    toml_lock check "$case_dir"
  expect_fail_named "non-plain rewrite $req" \
    "is not a plain X.Y.Z requirement" \
    toml_lock rewrite "$case_dir"
done

# A renamed inline-table path dependency rewrites its version
# in place, prefix and path preserved.
make_case rename
cat > "$case_dir/Cargo.toml" <<'EOF'
[package]
name = "fixture"
version = "0.1.0"

[dependencies]
model = { package = "opensuse-spec-model", path = "../model", version = "^0.5.1" }
EOF
cat > "$case_dir/Cargo.lock" <<'EOF'
[[package]]
name = "opensuse-spec-model"
version = "0.5.7"
EOF
toml_lock rewrite "$case_dir" > /dev/null || fail "rename rewrite"
grep -qF 'version = "^0.5.7"' "$case_dir/Cargo.toml" \
  || fail "rename rewrite version: $(cat "$case_dir/Cargo.toml")"
grep -qF 'path = "../model"' "$case_dir/Cargo.toml" \
  || fail "rename rewrite path"
toml_lock check "$case_dir" > /dev/null || fail "rename check"

# A workspace.dependencies requirement is judged at its
# definition; the inheriting member names no version.
make_case workspace
mkdir -p "$case_dir/member"
cat > "$case_dir/Cargo.toml" <<'EOF'
[workspace]
members = ["member"]

[workspace.dependencies]
geectl = "0.5.1"
EOF
cat > "$case_dir/member/Cargo.toml" <<'EOF'
[package]
name = "member"
version = "0.1.0"

[dependencies]
geectl = { workspace = true }
EOF
cat > "$case_dir/Cargo.lock" <<'EOF'
[[package]]
name = "geectl"
version = "0.5.10"
EOF
expect_fail_named "workspace divergence" \
  "Cargo.toml: workspace.dependencies.geectl requires geectl 0.5.1" \
  toml_lock check "$case_dir"
toml_lock rewrite "$case_dir" > /dev/null || fail "workspace rewrite"
grep -qx 'geectl = "0.5.10"' "$case_dir/Cargo.toml" \
  || fail "workspace rewrite content"
grep -qx 'geectl = { workspace = true }' "$case_dir/member/Cargo.toml" \
  || fail "workspace member rewritten"
toml_lock check "$case_dir" > /dev/null || fail "workspace check"

# An inherited own crate with no workspace.dependencies entry
# fails closed.
make_case inherited-missing
cat > "$case_dir/Cargo.toml" <<'EOF'
[package]
name = "fixture"
version = "0.1.0"

[dependencies]
geectl = { workspace = true }
EOF
cat > "$case_dir/Cargo.lock" <<'EOF'
[[package]]
name = "geectl"
version = "0.5.10"
EOF
expect_fail_named "inherited without definition" \
  "defines no geectl entry" toml_lock check "$case_dir"

# Target dependency tables and the dependency-table form
# rewrite; an exact prefix is preserved.
make_case target-table
cat > "$case_dir/Cargo.toml" <<'EOF'
[package]
name = "fixture"
version = "0.1.0"

[target.'cfg(unix)'.dependencies]
geectl = "=0.5.1"

[dev-dependencies.rpmcrab]
version = "0.4.0"
EOF
cat > "$case_dir/Cargo.lock" <<'EOF'
[[package]]
name = "geectl"
version = "0.5.10"

[[package]]
name = "rpmcrab"
version = "0.4.8"
EOF
toml_lock rewrite "$case_dir" > /dev/null || fail "target rewrite"
grep -qx 'geectl = "=0.5.10"' "$case_dir/Cargo.toml" \
  || fail "target rewrite content: $(cat "$case_dir/Cargo.toml")"
grep -qx 'version = "0.4.8"' "$case_dir/Cargo.toml" \
  || fail "table-form rewrite content"
toml_lock check "$case_dir" > /dev/null || fail "target check"

# Missing and repeated lock entries, malformed TOML, and a
# missing lockfile or manifest fail closed.
make_case missing-lock-entry
cat > "$case_dir/Cargo.toml" <<'EOF'
[package]
name = "fixture"
version = "0.1.0"

[dependencies]
geectl = "0.5.10"
EOF
cat > "$case_dir/Cargo.lock" <<'EOF'
[[package]]
name = "fixture"
version = "0.1.0"
EOF
expect_fail_named "missing lock entry" \
  "has no Cargo.lock entry" toml_lock check "$case_dir"
cat >> "$case_dir/Cargo.lock" <<'EOF'

[[package]]
name = "geectl"
version = "0.5.9"

[[package]]
name = "geectl"
version = "0.5.10"
EOF
expect_fail_named "repeated lock entry" \
  "has 2 Cargo.lock entries" toml_lock check "$case_dir"
printf '%s\n' '[dependencies]' 'geectl =' > "$case_dir/Cargo.toml"
expect_fail_named "malformed manifest" \
  "is not valid TOML" toml_lock check "$case_dir"
make_case missing-files
expect_fail_named "missing lockfile" \
  "Cargo.lock is missing" toml_lock check "$case_dir"
cat > "$case_dir/Cargo.lock" <<'EOF'
[[package]]
name = "fixture"
version = "0.1.0"
EOF
expect_fail_named "missing manifest" \
  "no Cargo.toml" toml_lock check "$case_dir"

# A diverged entry outside the rewritable shapes refuses the
# whole rewrite: the rewritable entry stays untouched.
make_case unrecognized
mkdir -p "$case_dir/member"
cat > "$case_dir/Cargo.toml" <<'EOF'
[package]
name = "fixture"
version = "0.1.0"

[dependencies]
geectl = "0.5.1"
EOF
cat > "$case_dir/member/Cargo.toml" <<'EOF'
dependencies = { rpmcrab = "0.4.0" }

[package]
name = "member"
version = "0.1.0"
EOF
cat > "$case_dir/Cargo.lock" <<'EOF'
[[package]]
name = "geectl"
version = "0.5.10"

[[package]]
name = "rpmcrab"
version = "0.4.8"
EOF
expect_fail_named "unrecognized rewrite shape" \
  "is not in a rewritable shape" toml_lock rewrite "$case_dir"
grep -qx 'geectl = "0.5.1"' "$case_dir/Cargo.toml" \
  || fail "unrecognized shape rewrote another manifest"

# Nested manifests are scanned; target and .git manifests are
# not.
make_case nested
mkdir -p "$case_dir/crates/member" "$case_dir/target/fixture" \
  "$case_dir/.git"
cat > "$case_dir/Cargo.toml" <<'EOF'
[package]
name = "fixture"
version = "0.1.0"

[dependencies]
geectl = "0.5.10"
EOF
cat > "$case_dir/crates/member/Cargo.toml" <<'EOF'
[package]
name = "member"
version = "0.1.0"

[dependencies]
rpmcrab = "0.4.0"
EOF
cat > "$case_dir/Cargo.lock" <<'EOF'
[[package]]
name = "geectl"
version = "0.5.10"

[[package]]
name = "rpmcrab"
version = "0.4.8"
EOF
expect_fail_named "nested divergence" \
  "crates/member/Cargo.toml: dependencies.rpmcrab" \
  toml_lock check "$case_dir"
printf '%s\n' '[package]' 'name = "member"' 'version = "0.1.0"' \
  '' '[dependencies]' 'rpmcrab = "0.4.8"' \
  > "$case_dir/crates/member/Cargo.toml"
printf '%s\n' '[dependencies]' 'geectl = "0.5.1"' \
  > "$case_dir/target/fixture/Cargo.toml"
printf '%s\n' '[dependencies]' 'geectl = "0.5.1"' \
  > "$case_dir/.git/Cargo.toml"
toml_lock check "$case_dir" > /dev/null \
  || fail "target or .git manifest scanned"

# A path-only own-crate dependency and an own-crate key renamed
# to another crate name no floor here; an own-crate dependency
# with neither version nor path fails closed.
make_case path-only
cat > "$case_dir/Cargo.toml" <<'EOF'
[package]
name = "fixture"
version = "0.1.0"

[dependencies]
geectl = { path = "../geectl" }
rpmcrab = { package = "serde", version = "1.0.0" }
EOF
cat > "$case_dir/Cargo.lock" <<'EOF'
[[package]]
name = "serde"
version = "1.0.219"
EOF
toml_lock check "$case_dir" > /dev/null || fail "path-only check"
cat > "$case_dir/Cargo.toml" <<'EOF'
[package]
name = "fixture"
version = "0.1.0"

[dependencies]
geectl = { git = "https://example.invalid/geectl" }
EOF
expect_fail_named "versionless own crate" \
  "names no version requirement" toml_lock check "$case_dir"

# Dotted keys and quoted keys rewrite in the same bounded
# forms.
make_case dotted
cat > "$case_dir/Cargo.toml" <<'EOF'
[package]
name = "fixture"
version = "0.1.0"

[dependencies]
geectl.version = "0.5.1"
"rpmcrab" = '0.4.0'
EOF
cat > "$case_dir/Cargo.lock" <<'EOF'
[[package]]
name = "geectl"
version = "0.5.10"

[[package]]
name = "rpmcrab"
version = "0.4.8"
EOF
toml_lock rewrite "$case_dir" > /dev/null || fail "dotted rewrite"
grep -qx 'geectl.version = "0.5.10"' "$case_dir/Cargo.toml" \
  || fail "dotted rewrite content: $(cat "$case_dir/Cargo.toml")"
grep -qx "\"rpmcrab\" = '0.4.8'" "$case_dir/Cargo.toml" \
  || fail "quoted rewrite content"
toml_lock check "$case_dir" > /dev/null || fail "dotted check"

# An aligned rewrite writes nothing, and an unknown mode fails.
cp "$tmp/project/Cargo.toml" "$tmp/project-before.toml"
toml_lock rewrite "$tmp/project" > /dev/null || fail "aligned rewrite"
cmp "$tmp/project-before.toml" "$tmp/project/Cargo.toml" \
  || fail "aligned rewrite changed the manifest"
expect_fail_named "unknown mode" "usage:" toml_lock bogus "$tmp/project"

# A missing toml-lock.py sibling fails the lockfile check
# instead of skipping the own-crate comparison.
mkdir -p "$tmp/no-sibling"
cp "$script_dir/freshness.sh" "$tmp/no-sibling/freshness.sh"
run_no_sibling() {
  (cd "$tmp/project" && INPUT_CHECKS=lockfile \
    bash "$tmp/no-sibling/freshness.sh")
}
expect_fail_named "missing toml-lock sibling" \
  "toml-lock.py is missing beside freshness.sh" run_no_sibling

# A symlinked manifest refuses check and rewrite, and the link
# and its target stay untouched. A manifest behind a symlinked
# directory refuses instead of being skipped.
make_case symlinked-manifest
mkdir -p "$case_dir/real"
printf '%s\n' '[package]' 'name = "fixture"' 'version = "0.1.0"' \
  '' '[dependencies]' 'geectl = "0.5.1"' > "$case_dir/real/Cargo.toml"
printf '[[package]]\nname = "geectl"\nversion = "0.5.10"\n' \
  > "$case_dir/Cargo.lock"
ln -s real/Cargo.toml "$case_dir/Cargo.toml"
expect_fail_named "symlinked manifest check" \
  "Cargo.toml is a symlinked manifest" toml_lock check "$case_dir"
expect_fail_named "symlinked manifest rewrite" \
  "Cargo.toml is a symlinked manifest" toml_lock rewrite "$case_dir"
[ -L "$case_dir/Cargo.toml" ] || fail "symlinked manifest link replaced"
grep -qx 'geectl = "0.5.1"' "$case_dir/real/Cargo.toml" \
  || fail "symlinked manifest target rewritten"

make_case symlinked-dir
mkdir -p "$case_dir/real-member"
printf '%s\n' '[package]' 'name = "fixture"' 'version = "0.1.0"' \
  '' '[dependencies]' 'geectl = "0.5.10"' > "$case_dir/Cargo.toml"
printf '%s\n' '[package]' 'name = "member"' 'version = "0.1.0"' \
  '' '[dependencies]' 'geectl = "0.5.1"' \
  > "$case_dir/real-member/Cargo.toml"
printf '[[package]]\nname = "geectl"\nversion = "0.5.10"\n' \
  > "$case_dir/Cargo.lock"
ln -s real-member "$case_dir/member"
expect_fail_named "symlinked directory check" \
  "member is a symlinked directory" toml_lock check "$case_dir"
expect_fail_named "symlinked directory rewrite" \
  "member is a symlinked directory" toml_lock rewrite "$case_dir"
grep -qx 'geectl = "0.5.1"' "$case_dir/real-member/Cargo.toml" \
  || fail "symlinked directory manifest rewritten"


make_case broken-symlink
printf '%s\n' '[package]' 'name = "fixture"' 'version = "0.1.0"' \
  '' '[dependencies]' 'geectl = "0.5.10"' > "$case_dir/Cargo.toml"
printf '[[package]]\nname = "geectl"\nversion = "0.5.10"\n' \
  > "$case_dir/Cargo.lock"
ln -s no-such-member "$case_dir/member"
expect_fail_named "broken symlink check" \
  "member is a symlink that cannot be resolved" \
  toml_lock check "$case_dir"

# A symlinked scan root, or a symlink component inside the
# supplied scan path, refuses check and rewrite before any
# walking, and the target manifest stays unchanged.
make_case symlinked-scan-root
mkdir -p "$case_dir/real" "$case_dir/wrap"
printf '%s\n' '[package]' 'name = "fixture"' 'version = "0.1.0"' \
  '' '[dependencies]' 'rpmcrab = "0.4.8"' \
  > "$case_dir/real/Cargo.toml"
printf '[[package]]\nname = "rpmcrab"\nversion = "0.4.9"\n' \
  > "$case_dir/real/Cargo.lock"
ln -s real "$case_dir/link"
ln -s ../real "$case_dir/wrap/link"
for scan_path in "$case_dir/link" "$case_dir/wrap/link"; do
  expect_fail_named "symlinked scan root check" \
    "has a symlinked component" toml_lock check "$scan_path"
  expect_fail_named "symlinked scan root rewrite" \
    "has a symlinked component" toml_lock rewrite "$scan_path"
done
(cd "$case_dir" && toml_lock rewrite link) > /dev/null 2>&1 \
  && fail "relative symlinked scan root rewrite accepted"
grep -qx 'rpmcrab = "0.4.8"' "$case_dir/real/Cargo.toml" \
  || fail "symlinked scan root target rewritten"

# A symlinked Cargo.lock refuses check and rewrite instead
# of judging through the link.
make_case symlinked-lockfile
printf '%s\n' '[package]' 'name = "fixture"' 'version = "0.1.0"' \
  '' '[dependencies]' 'geectl = "0.5.10"' > "$case_dir/Cargo.toml"
printf '[[package]]\nname = "geectl"\nversion = "0.5.10"\n' \
  > "$case_dir/real.lock"
ln -s real.lock "$case_dir/Cargo.lock"
expect_fail_named "symlinked lockfile check" \
  "Cargo.lock is a symlinked lockfile" toml_lock check "$case_dir"
expect_fail_named "symlinked lockfile rewrite" \
  "Cargo.lock is a symlinked lockfile" \
  toml_lock rewrite "$case_dir"

# A hardlinked diverged manifest refuses rewrite instead of
# breaking the link; check still judges it.
make_case hardlinked-manifest
printf '%s\n' '[package]' 'name = "fixture"' 'version = "0.1.0"' \
  '' '[dependencies]' 'geectl = "0.5.1"' > "$case_dir/Cargo.toml"
ln "$case_dir/Cargo.toml" "$case_dir/Cargo.toml.hardlink"
printf '[[package]]\nname = "geectl"\nversion = "0.5.10"\n' \
  > "$case_dir/Cargo.lock"
expect_fail_named "hardlinked manifest check" \
  "requires geectl 0.5.1, Cargo.lock has 0.5.10" \
  toml_lock check "$case_dir"
expect_fail_named "hardlinked manifest rewrite" \
  "is hardlinked" toml_lock rewrite "$case_dir"
grep -qx 'geectl = "0.5.1"' "$case_dir/Cargo.toml" \
  || fail "hardlinked manifest rewritten"

# Workspace inheritance judges only against the root manifest
# definition, and workspace = true inside workspace.dependencies
# itself fails closed.
make_case workspace-self-inherit
printf '%s\n' '[workspace]' 'members = []' '' \
  '[workspace.dependencies]' 'geectl = { workspace = true }' \
  > "$case_dir/Cargo.toml"
printf '[[package]]\nname = "geectl"\nversion = "0.5.10"\n' \
  > "$case_dir/Cargo.lock"
expect_fail_named "workspace self-inherit" \
  "inside workspace.dependencies itself" toml_lock check "$case_dir"

make_case workspace-definition-elsewhere
mkdir -p "$case_dir/member" "$case_dir/other"
printf '%s\n' '[package]' 'name = "fixture"' 'version = "0.1.0"' \
  > "$case_dir/Cargo.toml"
printf '%s\n' '[package]' 'name = "member"' 'version = "0.1.0"' \
  '' '[dependencies]' 'geectl = { workspace = true }' \
  > "$case_dir/member/Cargo.toml"
printf '%s\n' '[workspace]' 'members = []' '' \
  '[workspace.dependencies]' 'geectl = "0.5.10"' \
  > "$case_dir/other/Cargo.toml"
printf '[[package]]\nname = "geectl"\nversion = "0.5.10"\n' \
  > "$case_dir/Cargo.lock"
expect_fail_named "workspace definition elsewhere" \
  "defines no geectl entry" toml_lock check "$case_dir"

# A renamed inherited own crate judges at the root definition
# carrying the same package name.
make_case workspace-renamed-inherit
mkdir -p "$case_dir/member"
printf '%s\n' '[workspace]' 'members = ["member"]' '' \
  '[workspace.dependencies]' \
  'model = { package = "geectl", version = "0.5.10" }' \
  > "$case_dir/Cargo.toml"
printf '%s\n' '[package]' 'name = "member"' 'version = "0.1.0"' \
  '' '[dependencies]' \
  'model = { package = "geectl", workspace = true }' \
  > "$case_dir/member/Cargo.toml"
printf '[[package]]\nname = "geectl"\nversion = "0.5.10"\n' \
  > "$case_dir/Cargo.lock"
toml_lock check "$case_dir" > /dev/null \
  || fail "renamed workspace inheritance check"

# A member omitting package inherits the root definition's
# package: an own-crate key aliasing another crate names no
# own-crate floor, and a plain key aliasing an own crate
# judges at the root definition.
make_case workspace-alias-non-own
mkdir -p "$case_dir/member"
printf '%s\n' '[workspace]' 'members = ["member"]' '' \
  '[workspace.dependencies]' \
  'rpmcrab = { package = "serde", version = "1.0.0" }' \
  > "$case_dir/Cargo.toml"
printf '%s\n' '[package]' 'name = "member"' 'version = "0.1.0"' \
  '' '[dependencies]' 'rpmcrab = { workspace = true }' \
  > "$case_dir/member/Cargo.toml"
printf '[[package]]\nname = "serde"\nversion = "1.0.0"\n' \
  > "$case_dir/Cargo.lock"
toml_lock check "$case_dir" > /dev/null \
  || fail "inherited non-own alias check"
toml_lock rewrite "$case_dir" > /dev/null \
  || fail "inherited non-own alias rewrite"

make_case workspace-alias-own
mkdir -p "$case_dir/member"
printf '%s\n' '[workspace]' 'members = ["member"]' '' \
  '[workspace.dependencies]' \
  'model = { package = "geectl", version = "0.5.1" }' \
  > "$case_dir/Cargo.toml"
printf '%s\n' '[package]' 'name = "member"' 'version = "0.1.0"' \
  '' '[dependencies]' 'model = { workspace = true }' \
  > "$case_dir/member/Cargo.toml"
printf '[[package]]\nname = "geectl"\nversion = "0.5.10"\n' \
  > "$case_dir/Cargo.lock"
expect_fail_named "inherited own alias divergence" \
  "Cargo.toml: workspace.dependencies.model requires geectl 0.5.1" \
  toml_lock check "$case_dir"
toml_lock rewrite "$case_dir" > /dev/null \
  || fail "inherited own alias rewrite"
grep -qx 'model = { package = "geectl", version = "0.5.10" }' \
  "$case_dir/Cargo.toml" \
  || fail "inherited own alias root not aligned"
grep -qx 'model = { workspace = true }' \
  "$case_dir/member/Cargo.toml" \
  || fail "inherited own alias member rewritten"

# An explicit member package contradicting the root
# definition fails closed, own crate or not.
make_case workspace-alias-mismatch
mkdir -p "$case_dir/member"
printf '%s\n' '[workspace]' 'members = ["member"]' '' \
  '[workspace.dependencies]' 'rpmcrab = "0.4.8"' \
  > "$case_dir/Cargo.toml"
printf '%s\n' '[package]' 'name = "member"' 'version = "0.1.0"' \
  '' '[dependencies]' \
  'rpmcrab = { package = "serde", workspace = true }' \
  > "$case_dir/member/Cargo.toml"
printf '[[package]]\nname = "rpmcrab"\nversion = "0.4.8"\n' \
  > "$case_dir/Cargo.lock"
expect_fail_named "inherited alias mismatch" \
  "which defines rpmcrab" toml_lock check "$case_dir"

# [patch] own-crate entries are outside the judged surface: a
# patch entry beside an aligned requirement passes check.
make_case patch-not-judged
printf '%s\n' '[package]' 'name = "fixture"' 'version = "0.1.0"' \
  '' '[dependencies]' 'geectl = "0.5.10"' '' \
  '[patch.crates-io]' 'geectl = { path = "../geectl" }' \
  > "$case_dir/Cargo.toml"
printf '[[package]]\nname = "geectl"\nversion = "0.5.10"\n' \
  > "$case_dir/Cargo.lock"
toml_lock check "$case_dir" > /dev/null || fail "patch entry judged"

# A diverged entry in an unrewritable shape (inline table with
# a multiline features array) refuses rewrite untouched.
make_case unrewritable-multiline
printf '%s\n' '[package]' 'name = "fixture"' 'version = "0.1.0"' \
  '' '[dependencies]' \
  'geectl = { version = "0.5.1", features = [' '  "full",' '] }' \
  > "$case_dir/Cargo.toml"
printf '[[package]]\nname = "geectl"\nversion = "0.5.10"\n' \
  > "$case_dir/Cargo.lock"
expect_fail_named "unrewritable multiline shape" \
  "is not in a rewritable shape" toml_lock rewrite "$case_dir"
grep -qxF 'geectl = { version = "0.5.1", features = [' \
  "$case_dir/Cargo.toml" || fail "unrewritable shape rewritten"

# The alignment mode accepts exactly the rewrite of the old
# manifest against the lock, and nothing else: a comment change
# beside the alignment, a wrong version, and an unchanged
# manifest all refuse.
make_case alignment
printf '%s\n' '[package]' 'name = "fixture"' 'version = "0.1.0"' \
  '' '[dependencies]' 'geectl = "0.5.1"' > "$case_dir/old.toml"
printf '%s\n' '[package]' 'name = "fixture"' 'version = "0.1.0"' \
  '' '[dependencies]' 'geectl = "0.5.10"' > "$case_dir/new.toml"
printf '[[package]]\nname = "geectl"\nversion = "0.5.10"\n' \
  > "$case_dir/Cargo.lock"
toml_lock alignment "$case_dir/old.toml" "$case_dir/new.toml" \
  "$case_dir/Cargo.lock" Cargo.toml > /dev/null \
  || fail "exact alignment refused"
printf '%s\n' '# maintainer note' >> "$case_dir/new.toml"
expect_fail_named "alignment plus comment" \
  "is not an own-crate requirement alignment" \
  toml_lock alignment "$case_dir/old.toml" "$case_dir/new.toml" \
  "$case_dir/Cargo.lock" Cargo.toml
printf '%s\n' '[package]' 'name = "fixture"' 'version = "0.1.0"' \
  '' '[dependencies]' 'geectl = "0.5.9"' > "$case_dir/new.toml"
expect_fail_named "alignment to wrong version" \
  "is not an own-crate requirement alignment" \
  toml_lock alignment "$case_dir/old.toml" "$case_dir/new.toml" \
  "$case_dir/Cargo.lock" Cargo.toml
cp "$case_dir/old.toml" "$case_dir/new.toml"
expect_fail_named "unchanged manifest alignment" \
  "is not an own-crate requirement alignment" \
  toml_lock alignment "$case_dir/old.toml" "$case_dir/new.toml" \
  "$case_dir/Cargo.lock" Cargo.toml

# Rewrite is all-or-nothing across manifests: a staging or
# rename failure on a later manifest leaves every manifest at
# its original content, reported rather than raised.
make_case write-atomicity
mkdir -p "$case_dir/member"
printf '%s\n' '[dependencies]' 'geectl = "0.5.10"' \
  > "$case_dir/Cargo.toml"
printf '%s\n' '[dependencies]' 'rpmcrab = "0.4.8"' \
  > "$case_dir/member/Cargo.toml"
"$host_python" - "$script_dir/toml-lock.py" "$case_dir" <<'PYEOF' \
  || fail "write atomicity"
import importlib.util
import os
import sys
import tempfile
from pathlib import Path

spec = importlib.util.spec_from_file_location("toml_lock", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
root = Path(sys.argv[2])
first = root / "Cargo.toml"
second = root / "member" / "Cargo.toml"
originals = {path: path.read_text() for path in (first, second)}
new_texts = {
    first: '[dependencies]\ngeectl = "0.5.11"\n',
    second: '[dependencies]\nrpmcrab = "0.4.9"\n',
}

real_mkstemp = tempfile.mkstemp
calls = {"count": 0}
def failing_mkstemp(*args, **kwargs):
    calls["count"] += 1
    if calls["count"] == 2:
        raise OSError("staging failed")
    return real_mkstemp(*args, **kwargs)

module.tempfile.mkstemp = failing_mkstemp
errors = []
assert module.write_texts(new_texts, errors) is False, errors
assert errors and "staging failed" in errors[0], errors
module.tempfile.mkstemp = real_mkstemp
for path, text in originals.items():
    assert path.read_text() == text, path

real_replace = os.replace
calls = {"count": 0}
def failing_replace(source, destination):
    calls["count"] += 1
    if calls["count"] == 2:
        raise OSError("rename failed")
    return real_replace(source, destination)

module.os.replace = failing_replace
errors = []
assert module.write_texts(new_texts, errors) is False, errors
assert errors and "rename failed" in errors[0], errors
module.os.replace = real_replace
for path, text in originals.items():
    assert path.read_text() == text, path
leftovers = [
    str(path)
    for path in root.rglob("*")
    if path.name.startswith(".Cargo.toml.")
]
assert not leftovers, leftovers

# A rollback that itself fails preserves the original
# backup and reports its path: the rewritten manifest stays
# in place, but its original bytes stay recoverable.
calls = {"count": 0}
def failing_rollback(source, destination):
    calls["count"] += 1
    if calls["count"] in (2, 3):
        raise OSError("rename failed %d" % calls["count"])
    return real_replace(source, destination)

module.os.replace = failing_rollback
errors = []
assert module.write_texts(new_texts, errors) is False, errors
module.os.replace = real_replace
assert first.read_text() == new_texts[first], first.read_text()
assert second.read_text() == originals[second], second.read_text()
preserved = [
    path
    for path in root.rglob("*")
    if path.name.startswith(".Cargo.toml.orig.")
]
assert len(preserved) == 1, preserved
assert preserved[0].read_text() == originals[first], preserved
assert any(str(preserved[0]) in error for error in errors), errors
preserved[0].unlink()
first.write_text(originals[first])
leftovers = [
    str(path)
    for path in root.rglob("*")
    if path.name.startswith(".Cargo.toml.")
]
assert not leftovers, leftovers
PYEOF

# The lockfile check probes for Python 3.11 or newer before
# cargo runs, naming the requirement when no interpreter fits.
mkdir -p "$tmp/old-python"
for old_python in python3 python; do
  printf '%s\n' '#!/usr/bin/env bash' 'exit 1' \
    > "$tmp/old-python/$old_python"
  chmod +x "$tmp/old-python/$old_python"
done
run_old_python() {
  (cd "$tmp/project" && PATH="$tmp/old-python:$PATH" \
    INPUT_CHECKS=lockfile bash "$script_dir/freshness.sh")
}
: > "$CARGO_LOG"
expect_fail_named "old python lockfile check" \
  "needs Python 3.11 or newer as python3 or python on PATH" \
  run_old_python
[ ! -s "$CARGO_LOG" ] || fail "old python still ran cargo"

# A too-old python3 falls back to a python meeting the
# minimum instead of refusing. The linked interpreter is
# the host interpreter probed at the top of this test:
# linking host python3 unprobed links a too-old python3
# even when host python qualifies, and both then fail.
mkdir -p "$tmp/python-fallback"
printf '%s\n' '#!/usr/bin/env bash' 'exit 1' \
  > "$tmp/python-fallback/python3"
chmod +x "$tmp/python-fallback/python3"
ln -s "$host_python" "$tmp/python-fallback/python"
(cd "$tmp/project" && PATH="$tmp/python-fallback:$PATH" \
  INPUT_CHECKS=lockfile bash "$script_dir/freshness.sh") \
  > /dev/null || fail "python fallback lockfile check"


echo "freshness tests passed"
