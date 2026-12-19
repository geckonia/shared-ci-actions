#!/usr/bin/env bash
# Tests for freshness.sh with stub cargo and stub check-tool
# binaries recording their calls. The tools live under a stub
# CARGO_HOME: freshness.sh runs them by installed path, so a stub
# cargo recording `machete`, `outdated`, `audit`, or `deny` as its
# first argument means the alias-shadowable form came back.
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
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

# All checks: installs first, then checks in fixed order. The check
# tools run by binary name, not through cargo.
: > "$CARGO_LOG"
INPUT_CHECKS="deny,audit,outdated,machete,lockfile" \
  bash "$script_dir/freshness.sh" > /dev/null
cat > "$tmp/expected" <<'EOF'
cargo install cargo-machete@0.10.1 --locked --force
cargo install cargo-outdated@0.19.0 --locked --force
cargo install cargo-audit@0.23.0 --locked --force
cargo install cargo-deny@0.21.0 --locked --force
cargo metadata --locked --format-version 1
cargo-machete
cargo-outdated --exit-code 1
cargo-audit audit
cargo-deny check
EOF
diff "$tmp/expected" "$CARGO_LOG" || fail "all-checks call order"

# A subset installs and runs only its tools.
: > "$CARGO_LOG"
INPUT_CHECKS="lockfile audit deny" bash "$script_dir/freshness.sh" > /dev/null
cat > "$tmp/expected" <<'EOF'
cargo install cargo-audit@0.23.0 --locked --force
cargo install cargo-deny@0.21.0 --locked --force
cargo metadata --locked --format-version 1
cargo-audit audit
cargo-deny check
EOF
diff "$tmp/expected" "$CARGO_LOG" || fail "subset call order"

# An advisories-only deny run passes its categories through.
: > "$CARGO_LOG"
INPUT_CHECKS="deny" INPUT_DENY_ARGS="check advisories" \
  bash "$script_dir/freshness.sh" > /dev/null
cat > "$tmp/expected" <<'EOF'
cargo install cargo-deny@0.21.0 --locked --force
cargo-deny check advisories
EOF
diff "$tmp/expected" "$CARGO_LOG" || fail "deny-args call order"

# Unknown, empty, and repeated checks fail before any cargo call.
for bad in "bogus" "" "audit,audit"; do
  : > "$CARGO_LOG"
  if INPUT_CHECKS="$bad" bash "$script_dir/freshness.sh" > /dev/null 2>&1; then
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
      bash "$script_dir/freshness.sh" > /dev/null 2>&1; then
    fail "deny-args input accepted: '$bad'"
  fi
  [ ! -s "$CARGO_LOG" ] || fail "cargo called for bad deny-args: '$bad'"
done

# A failing check tool fails the script.
if TOOL_FAIL_ON=cargo-audit INPUT_CHECKS="audit" \
    bash "$script_dir/freshness.sh" > /dev/null 2>&1; then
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
        bash "$script_dir/freshness.sh" > /dev/null 2>&1; then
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
printf 'cargo-audit.exe %s\n' "$*" >> "$CARGO_LOG"
STUB
chmod +x "$tmp/cargo-home/bin/cargo-audit.exe"
: > "$CARGO_LOG"
INPUT_CHECKS="audit" bash "$script_dir/freshness.sh" > /dev/null \
  || fail "Windows .exe tool rejected"
grep -qx 'cargo-audit.exe audit' "$CARGO_LOG" \
  || fail "Windows .exe tool not run: $(cat "$CARGO_LOG")"
rm "$tmp/bin/uname" "$tmp/cargo-home/bin/cargo-audit.exe"

# check all is a deny category standing alone.
: > "$CARGO_LOG"
INPUT_CHECKS="deny" INPUT_DENY_ARGS="check all" \
  bash "$script_dir/freshness.sh" > /dev/null \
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

echo "freshness tests passed"
