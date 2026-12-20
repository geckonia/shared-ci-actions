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
  "cache list"*) cat "$GH_FIXTURE" ;;
  "cache delete"*) ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$tmp/bin/gh"
run() {
  PATH="$tmp/bin:$PATH" GH_LOG="$tmp/gh.log" GH_FIXTURE="$tmp/fixture.json" \
    REPOSITORY_INPUT=owner/repo LIMIT="${LIMIT:-100}" \
    bash "$here/cache-prune.sh"
}
# Generations group by ref and cache version as well as key
# prefix: the newest per group stays, other refs and versions
# keep their own newest.
cat >"$tmp/fixture.json" <<'EOF'
[{"id":1,"key":"rust-aaaaaa","ref":"refs/heads/main","version":"v1","createdAt":"2026-01-01T00:00:00Z"},
 {"id":2,"key":"rust-bbbbbb","ref":"refs/heads/main","version":"v1","createdAt":"2026-01-02T00:00:00Z"},
 {"id":3,"key":"rust-cccccc","ref":"refs/pull/7/merge","version":"v1","createdAt":"2026-01-01T00:00:00Z"},
 {"id":4,"key":"rust-dddddd","ref":"refs/heads/main","version":"v2","createdAt":"2026-01-01T00:00:00Z"},
 {"id":5,"key":"other-eeeeee","ref":"refs/heads/main","version":"v1","createdAt":"2026-01-01T00:00:00Z"}]
EOF
: >"$tmp/gh.log"; run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "happy"; }
grep -qx 'cache list --repo owner/repo --limit 100 --json id,key,ref,version,createdAt' \
  "$tmp/gh.log" || fail "gh cache list call"
grep -qx 'cache delete 1 --repo owner/repo' "$tmp/gh.log" \
  || fail "oldest generation not deleted"
for id in 2 3 4 5; do
  grep -q "cache delete $id" "$tmp/gh.log" \
    && fail "newest of its ref/version group deleted: $id" || true
done
# A list that stops at the limit warns: grouping saw only part
# of the pool.
: >"$tmp/gh.log"; LIMIT=5 run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "limit run"; }
grep -q '::warning::.*limit' "$tmp/log" || fail "limit truncation not warned"
# A malformed list fails instead of deleting on partial fields.
printf '%s' '[{"id":1,"key":"rust-aaaaaa","createdAt":"2026-01-01T00:00:00Z"}]' \
  >"$tmp/fixture.json"
: >"$tmp/gh.log"
run >"$tmp/log" 2>&1 && fail "malformed cache list accepted"
grep -q 'cache delete' "$tmp/gh.log" && fail "malformed list deleted" || true
echo "cache-prune tests passed"
