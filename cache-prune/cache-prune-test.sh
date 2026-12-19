#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$tmp/bin"
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
case "$*" in
  "cache list"*) printf '%s' '[{"id":1,"key":"rust-aaaaaa","createdAt":"2026-01-01T00:00:00Z"},{"id":2,"key":"rust-bbbbbb","createdAt":"2026-01-02T00:00:00Z"},{"id":3,"key":"other-cccccc","createdAt":"2026-01-01T00:00:00Z"}]' ;;
  "cache delete"*) ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$tmp/bin/gh"
PATH="$tmp/bin:$PATH" GH_LOG="$tmp/gh.log" REPOSITORY_INPUT=owner/repo LIMIT=100 \
  bash "$here/cache-prune.sh" >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "happy"; }
grep -qx 'cache delete 1 --repo owner/repo' "$tmp/gh.log" || fail "oldest generation not deleted"
grep -q 'cache delete 2' "$tmp/gh.log" && fail "newest deleted" || true
echo "cache-prune tests passed"
