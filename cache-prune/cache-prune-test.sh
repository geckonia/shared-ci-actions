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
# A non-integer id, an id outside the canonical decimal form
# gh emits (1.0 and 1E2 are integral values in a form no cache
# id takes), an id over 15 digits, past the exact integer
# range of a jq number, or a createdAt outside the canonical UTC
# form the lexical sort orders by, is malformed the same way:
# a bogus timestamp sorting as newest would delete the legit
# generation, so the run fails and deletes nothing.
for fixture in \
  '[{"id":1.5,"key":"rust-aaaaaa","ref":"refs/heads/main","version":"v1","createdAt":"2026-01-01T00:00:00Z"},{"id":2,"key":"rust-bbbbbb","ref":"refs/heads/main","version":"v1","createdAt":"2026-01-02T00:00:00Z"}]' \
  '[{"id":0,"key":"rust-aaaaaa","ref":"refs/heads/main","version":"v1","createdAt":"2026-01-01T00:00:00Z"},{"id":2,"key":"rust-bbbbbb","ref":"refs/heads/main","version":"v1","createdAt":"2026-01-02T00:00:00Z"}]' \
  '[{"id":-1,"key":"rust-aaaaaa","ref":"refs/heads/main","version":"v1","createdAt":"2026-01-01T00:00:00Z"},{"id":2,"key":"rust-bbbbbb","ref":"refs/heads/main","version":"v1","createdAt":"2026-01-02T00:00:00Z"}]' \
  '[{"id":"1","key":"rust-aaaaaa","ref":"refs/heads/main","version":"v1","createdAt":"2026-01-01T00:00:00Z"},{"id":2,"key":"rust-bbbbbb","ref":"refs/heads/main","version":"v1","createdAt":"2026-01-02T00:00:00Z"}]' \
  '[{"id":1.0,"key":"rust-aaaaaa","ref":"refs/heads/main","version":"v1","createdAt":"2026-01-01T00:00:00Z"},{"id":2,"key":"rust-bbbbbb","ref":"refs/heads/main","version":"v1","createdAt":"2026-01-02T00:00:00Z"}]' \
  '[{"id":1E2,"key":"rust-aaaaaa","ref":"refs/heads/main","version":"v1","createdAt":"2026-01-01T00:00:00Z"},{"id":2,"key":"rust-bbbbbb","ref":"refs/heads/main","version":"v1","createdAt":"2026-01-02T00:00:00Z"}]' \
  '[{"id":1e2,"key":"rust-aaaaaa","ref":"refs/heads/main","version":"v1","createdAt":"2026-01-01T00:00:00Z"},{"id":2,"key":"rust-bbbbbb","ref":"refs/heads/main","version":"v1","createdAt":"2026-01-02T00:00:00Z"}]' \
  '[{"id":9007199254740993,"key":"rust-aaaaaa","ref":"refs/heads/main","version":"v1","createdAt":"2026-01-01T00:00:00Z"},{"id":2,"key":"rust-bbbbbb","ref":"refs/heads/main","version":"v1","createdAt":"2026-01-02T00:00:00Z"}]' \
  '[{"id":1000000000000000,"key":"rust-aaaaaa","ref":"refs/heads/main","version":"v1","createdAt":"2026-01-01T00:00:00Z"},{"id":2,"key":"rust-bbbbbb","ref":"refs/heads/main","version":"v1","createdAt":"2026-01-02T00:00:00Z"}]'; do
  printf '%s' "$fixture" >"$tmp/fixture.json"
  : >"$tmp/gh.log"
  run >"$tmp/log" 2>&1 && fail "malformed id accepted: $fixture"
  grep -q 'cache delete' "$tmp/gh.log" \
    && fail "malformed id deleted: $fixture" || true
done
for created in 'zzz' '2026-13-01T00:00:00Z' '2026-02-30T00:00:00Z' \
    '2026-01-03T25:00:00Z' '2026-01-01' \
    '2026-01-03T00:00:00+00:00' '2026-01-03T00:00:00.000Z'; do
  printf '[{"id":1,"key":"rust-aaaaaa","ref":"refs/heads/main","version":"v1","createdAt":"2026-01-01T00:00:00Z"},{"id":2,"key":"rust-bbbbbb","ref":"refs/heads/main","version":"v1","createdAt":"%s"}]' \
    "$created" >"$tmp/fixture.json"
  : >"$tmp/gh.log"
  run >"$tmp/log" 2>&1 && fail "malformed createdAt accepted: $created"
  grep -q 'cache delete' "$tmp/gh.log" \
    && fail "malformed createdAt deleted: $created" || true
done
# A 15-digit id is inside the bound and deletes by its exact
# value.
printf '%s' '[{"id":999999999999999,"key":"rust-aaaaaa","ref":"refs/heads/main","version":"v1","createdAt":"2026-01-01T00:00:00Z"},{"id":2,"key":"rust-bbbbbb","ref":"refs/heads/main","version":"v1","createdAt":"2026-01-02T00:00:00Z"}]' \
  >"$tmp/fixture.json"
: >"$tmp/gh.log"; run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "15-digit id"; }
grep -qx 'cache delete 999999999999999 --repo owner/repo' "$tmp/gh.log" \
  || fail "15-digit id not deleted exactly"
echo "cache-prune tests passed"
