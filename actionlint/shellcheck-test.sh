#!/usr/bin/env bash
# Tests for shellcheck.sh with a stub shellcheck recording the
# files it is asked to check.
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/work/scripts" "$tmp/work/.github/workflows"
cat > "$tmp/bin/shellcheck" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$SHELLCHECK_LOG"
STUB
chmod +x "$tmp/bin/shellcheck"
export PATH="$tmp/bin:$PATH"
export SHELLCHECK_LOG="$tmp/shellcheck.log"
printf '#!/bin/sh\n' > "$tmp/work/scripts/a.sh"
printf '#!/bin/sh\n' > "$tmp/work/scripts/with space.sh"
printf '#!/bin/sh\n' > "$tmp/work/.github/workflows/b.sh"
cd "$tmp/work"

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

# Space-separated globs check every match.
: > "$SHELLCHECK_LOG"
INPUT_SHELLCHECK_GLOBS="scripts/a.sh .github/workflows/*.sh" \
  bash "$script_dir/shellcheck.sh" || fail "matching globs rejected"
grep -qx "scripts/a.sh" "$SHELLCHECK_LOG" || fail "a.sh not checked"
grep -qx ".github/workflows/b.sh" "$SHELLCHECK_LOG" || fail "b.sh not checked"

# A glob matching no file is a no-op beside a glob that matches:
# the matched scripts are still checked.
: > "$SHELLCHECK_LOG"
INPUT_SHELLCHECK_GLOBS="scripts/a.sh missing/*.sh" \
  bash "$script_dir/shellcheck.sh" > "$tmp/out" 2>&1 \
  || fail "non-matching glob rejected"
grep -qx "scripts/a.sh" "$SHELLCHECK_LOG" || fail "a.sh not checked beside empty glob"
grep -q "matched no file, skipping: missing" "$tmp/out" || fail "empty glob not logged"

# No glob matching anything is a clean no-op; shellcheck never runs.
: > "$SHELLCHECK_LOG"
INPUT_SHELLCHECK_GLOBS="missing/*.sh also-missing/*.sh" \
  bash "$script_dir/shellcheck.sh" > "$tmp/out" 2>&1 \
  || fail "all-empty globs rejected"
[ ! -s "$SHELLCHECK_LOG" ] || fail "shellcheck ran with no scripts"
grep -q "shellcheck is a no-op" "$tmp/out" || fail "no-op not logged"

# One glob per line names a file with a space in its name.
: > "$SHELLCHECK_LOG"
INPUT_SHELLCHECK_GLOBS="scripts/with space.sh
.github/workflows/b.sh" \
  bash "$script_dir/shellcheck.sh" || fail "line-form globs rejected"
grep -qx "scripts/with space.sh" "$SHELLCHECK_LOG" \
  || fail "space-named file not checked: $(cat "$SHELLCHECK_LOG")"

# A ** that is not a whole path component expands as * under
# every bash and needs no globstar.
: > "$SHELLCHECK_LOG"
INPUT_SHELLCHECK_GLOBS="scripts/**.sh" \
  bash "$script_dir/shellcheck.sh" \
  || fail "non-component ** glob rejected"
grep -qx "scripts/a.sh" "$SHELLCHECK_LOG" \
  || fail "a.sh not checked by **.sh glob"

# An empty input fails.
if INPUT_SHELLCHECK_GLOBS="" bash "$script_dir/shellcheck.sh" \
    > /dev/null 2>&1; then
  fail "empty input accepted"
fi

echo "actionlint shellcheck tests passed"
