#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$tmp/bin" "$tmp/src"; echo 'fn main() {}' >"$tmp/src/lib.rs"
cat >"$tmp/bin/cargo" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CARGO_LOG"
EOF
chmod +x "$tmp/bin/cargo"
run() {
  (cd "$tmp" && PATH="$tmp/bin:$PATH" CARGO_LOG="$tmp/cargo.log" \
    MUTANTS_VERSION=25.3.1 MUTANTS_SHARD="${SHARD-1}" MUTANTS_SHARDS=16 \
    MUTANTS_FILES=src/lib.rs MUTANTS_ARGS=--no-shuffle WORKING_DIRECTORY=. \
    bash "$here/mutants.sh")
}
: >"$tmp/cargo.log"; run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "happy"; }
grep -qx 'install cargo-mutants --locked --version 25.3.1' "$tmp/cargo.log" || fail "pinned install"
grep -qx 'mutants --no-shuffle --shard 1/16 --file src/lib.rs' "$tmp/cargo.log" || fail "shard run"
SHARD=16 run >"$tmp/log" 2>&1 && fail "out-of-range shard accepted"
echo "mutants tests passed"
