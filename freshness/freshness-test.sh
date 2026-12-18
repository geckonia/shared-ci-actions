#!/usr/bin/env bash
# Tests for freshness.sh with a stub cargo recording its calls.
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
cat > "$tmp/bin/cargo" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CARGO_LOG"
if [ -n "${CARGO_FAIL_ON:-}" ] && [ "$1" = "$CARGO_FAIL_ON" ]; then
  exit 1
fi
STUB
chmod +x "$tmp/bin/cargo"
export PATH="$tmp/bin:$PATH"
export CARGO_LOG="$tmp/cargo.log"

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

# All checks: installs first, then checks in fixed order.
: > "$CARGO_LOG"
INPUT_CHECKS="deny,audit,outdated,machete,lockfile" \
  bash "$script_dir/freshness.sh" > /dev/null
cat > "$tmp/expected" <<'EOF'
install cargo-machete@0.10.1 --locked
install cargo-outdated@0.19.0 --locked
install cargo-audit@0.23.0 --locked
install cargo-deny@0.21.0 --locked
metadata --locked --format-version 1
machete
outdated --exit-code 1
audit
deny check
EOF
diff "$tmp/expected" "$CARGO_LOG" || fail "all-checks call order"

# A subset installs and runs only its tools.
: > "$CARGO_LOG"
INPUT_CHECKS="lockfile audit deny" bash "$script_dir/freshness.sh" > /dev/null
cat > "$tmp/expected" <<'EOF'
install cargo-audit@0.23.0 --locked
install cargo-deny@0.21.0 --locked
metadata --locked --format-version 1
audit
deny check
EOF
diff "$tmp/expected" "$CARGO_LOG" || fail "subset call order"

# An advisories-only deny run passes its arguments through.
: > "$CARGO_LOG"
INPUT_CHECKS="deny" INPUT_DENY_ARGS="check advisories" \
  bash "$script_dir/freshness.sh" > /dev/null
cat > "$tmp/expected" <<'EOF'
install cargo-deny@0.21.0 --locked
deny check advisories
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

# A failing check fails the script.
if CARGO_FAIL_ON=audit INPUT_CHECKS="audit" \
    bash "$script_dir/freshness.sh" > /dev/null 2>&1; then
  fail "failing cargo audit accepted"
fi

echo "freshness tests passed"
