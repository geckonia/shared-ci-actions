#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
# Simulated audits never append to the runner summary or
# step output this suite runs under: clear both for the
# whole suite (run_audit sets its own files) and pin the
# ambient sizes across the invocations below.
ambient_summary=${GITHUB_STEP_SUMMARY:-}
ambient_output=${GITHUB_OUTPUT:-}
ambient_summary_size=0
ambient_output_size=0
if [ -n "$ambient_summary" ] && [ -f "$ambient_summary" ]; then
  ambient_summary_size=$(wc -c < "$ambient_summary")
fi
if [ -n "$ambient_output" ] && [ -f "$ambient_output" ]; then
  ambient_output_size=$(wc -c < "$ambient_output")
fi
unset GITHUB_STEP_SUMMARY GITHUB_OUTPUT
mkdir -p "$tmp/bin"
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
case "$*" in
  "cache list"*) cat "$GH_FIXTURE" ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$tmp/bin/gh"

# One entry per class and ref class, one stale entry, and a
# pool over a 1 GB budget: rust on main, docker and apt-dod
# on a pull ref, sccache and other on main.
cat >"$tmp/fixture.json" <<'EOF'
[
 {"id":1,"key":"v0-rust-rust-Linux-x64-0c0b627b-308055f8","ref":"refs/heads/main","sizeInBytes":600000000,"createdAt":"2026-12-18T00:00:00Z","lastAccessedAt":"2026-12-19T00:00:00Z"},
 {"id":2,"key":"v0-rust-rust-Linux-x64-0c0b627b-11111111","ref":"refs/heads/main","sizeInBytes":100000000,"createdAt":"2026-12-01T00:00:00Z","lastAccessedAt":"2026-12-02T00:00:00Z"},
 {"id":3,"key":"buildkit-blob-1-sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","ref":"refs/pull/7/merge","sizeInBytes":300000000,"createdAt":"2026-12-19T00:00:00Z","lastAccessedAt":"2026-12-19T00:00:00Z"},
 {"id":4,"key":"index-tool-1-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb#2","ref":"refs/pull/7/merge","sizeInBytes":7006,"createdAt":"2026-12-19T00:00:00Z","lastAccessedAt":"2026-12-19T00:00:00Z"},
 {"id":5,"key":"dod-full-x86_64-cccccccccccccccccccccccccccccccccccccccc","ref":"refs/pull/7/merge","sizeInBytes":200000000,"createdAt":"2026-12-19T00:00:00Z","lastAccessedAt":"2026-12-19T00:00:00Z"},
 {"id":6,"key":"sccache-Linux-x64-dddddddd","ref":"refs/heads/main","sizeInBytes":50000000,"createdAt":"2026-12-19T00:00:00Z","lastAccessedAt":"2026-12-19T00:00:00Z"},
 {"id":7,"key":"setup-uv-2-x86_64","ref":"refs/heads/main","sizeInBytes":10000000,"createdAt":"2026-12-19T00:00:00Z","lastAccessedAt":"2026-12-19T00:00:00Z"}
]
EOF

run_audit() {
  PATH="$tmp/bin:$PATH" GH_LOG="$tmp/gh.log" GH_FIXTURE="$tmp/fixture.json" \
    GH_TOKEN=test-token REPOSITORY_INPUT=owner/repo \
    CACHE_AUDIT_NOW=2026-12-20T00:00:00Z \
    GITHUB_STEP_SUMMARY="$tmp/summary.md" GITHUB_OUTPUT="$tmp/out" \
    bash "$here/cache-audit.sh"
}

: >"$tmp/gh.log"; : >"$tmp/summary.md"; : >"$tmp/out"
BUDGET_GB=1 run_audit >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "audit run"; }
grep -qx 'cache list --repo owner/repo --limit 1000 --json id,key,ref,sizeInBytes,createdAt,lastAccessedAt' \
  "$tmp/gh.log" || fail "gh cache list call"
grep -q 'pool: 1.26 GB of 1 GB budget (126%), 7 entries' "$tmp/log" \
  || fail "pool line"
grep -q 'stale (not accessed in over 7 d): 1 entries, 0.10 GB' "$tmp/log" \
  || fail "stale line"
grep -q '| rust | 2 | 0.70 | 56% |' "$tmp/log" || fail "rust class row"
grep -q '| docker | 2 | 0.30 | 24% |' "$tmp/log" || fail "docker class row"
grep -q '| apt-dod | 1 | 0.20 | 16% |' "$tmp/log" || fail "apt-dod class row"
grep -q '| sccache | 1 | 0.05 | 4% |' "$tmp/log" || fail "sccache class row"
grep -q '| main | 4 | 0.76 | 60% |' "$tmp/log" || fail "main ref row"
grep -q '| pull | 3 | 0.50 | 40% |' "$tmp/log" || fail "pull ref row"
# shellcheck disable=SC2016
grep -q '| `v0-rust-rust-Linux-x64` | 2 | 0.70 | 2026-12-18 |' "$tmp/log" \
  || fail "rust prefix row"
grep -q '::warning::cache pool 1.26 GB is over the 1 GB budget' "$tmp/log" \
  || fail "over-budget warning"
# The summary carries the same report the log shows.
grep -q '## Cache audit owner/repo' "$tmp/summary.md" || fail "summary title"
grep -q 'pool: 1.26 GB of 1 GB budget (126%), 7 entries' "$tmp/summary.md" \
  || fail "summary pool line"
grep -qx 'pool-bytes=1260007006' "$tmp/out" || fail "pool-bytes output"
grep -qx 'over-budget=true' "$tmp/out" || fail "over-budget output"

# fail-over-budget turns the warning into a step failure; the
# report still lands in the summary first.
: >"$tmp/summary.md"
if BUDGET_GB=1 FAIL_OVER_BUDGET=true run_audit >"$tmp/log" 2>&1; then
  fail "fail-over-budget accepted an over-budget pool"
fi
grep -q '## Cache audit owner/repo' "$tmp/summary.md" \
  || fail "summary missing on over-budget failure"

# A list at the limit is a lower bound, and an empty pool
# reports zero instead of failing.
: >"$tmp/summary.md"; : >"$tmp/out"
LIMIT=7 run_audit >"$tmp/log" 2>&1 || fail "truncated list run"
grep -q 'the list stops at the limit of 7' "$tmp/log" \
  || fail "truncation note"
printf '[]' >"$tmp/empty.json"
PATH="$tmp/bin:$PATH" GH_LOG="$tmp/gh.log" GH_FIXTURE="$tmp/empty.json" \
  GH_TOKEN=test-token REPOSITORY_INPUT=owner/repo \
  CACHE_AUDIT_NOW=2026-12-20T00:00:00Z \
  bash "$here/cache-audit.sh" >"$tmp/log" 2>&1 || fail "empty pool run"
grep -q 'pool: 0.00 GB of 10 GB budget (0%), 0 entries' "$tmp/log" \
  || fail "empty pool line"
if [ -n "$ambient_summary" ] && [ -f "$ambient_summary" ]; then
  test "$(wc -c < "$ambient_summary")" = "$ambient_summary_size" \
    || fail "simulated audit wrote to the ambient summary"
fi
if [ -n "$ambient_output" ] && [ -f "$ambient_output" ]; then
  test "$(wc -c < "$ambient_output")" = "$ambient_output_size" \
    || fail "simulated audit wrote to the ambient step output"
fi

# Invalid inputs and a malformed list fail closed.
for bad in \
  'REPOSITORY_INPUT=owner' \
  'REPOSITORY_INPUT=../..' \
  'REPOSITORY_INPUT=./.' \
  'REPOSITORY_INPUT=-o/-r' \
  'REPOSITORY_INPUT=owner/..' \
  'REPOSITORY_INPUT=.owner/repo' \
  'REPOSITORY_INPUT=owner/repo LIMIT=0' \
  'REPOSITORY_INPUT=owner/repo LIMIT=many' \
  'REPOSITORY_INPUT=owner/repo BUDGET_GB=0' \
  'REPOSITORY_INPUT=owner/repo BUDGET_GB=0.00' \
  'REPOSITORY_INPUT=owner/repo BUDGET_GB=ten' \
  'REPOSITORY_INPUT=owner/repo STALE_DAYS=-1' \
  'REPOSITORY_INPUT=owner/repo FAIL_OVER_BUDGET=yes' \
  'REPOSITORY_INPUT=owner/repo GH_TOKEN='; do
  # shellcheck disable=SC2086
  if env PATH="$tmp/bin:$PATH" GH_LOG="$tmp/gh.log" \
      GH_FIXTURE="$tmp/fixture.json" GH_TOKEN=test-token $bad \
      bash "$here/cache-audit.sh" >/dev/null 2>&1; then
    fail "accepted: $bad"
  fi
done
printf 'not json' >"$tmp/bad.json"
if PATH="$tmp/bin:$PATH" GH_LOG="$tmp/gh.log" GH_FIXTURE="$tmp/bad.json" \
    GH_TOKEN=test-token REPOSITORY_INPUT=owner/repo \
    bash "$here/cache-audit.sh" >/dev/null 2>&1; then
  fail "accepted a malformed cache list"
fi
printf '[{"key":"x","ref":"refs/heads/main","sizeInBytes":-1,"createdAt":"2026-12-19T00:00:00Z","lastAccessedAt":"2026-12-19T00:00:00Z"}]' \
  >"$tmp/bad.json"
if PATH="$tmp/bin:$PATH" GH_LOG="$tmp/gh.log" GH_FIXTURE="$tmp/bad.json" \
    GH_TOKEN=test-token REPOSITORY_INPUT=owner/repo \
    bash "$here/cache-audit.sh" >/dev/null 2>&1; then
  fail "accepted a negative cache size"
fi

# The weekly template keeps the schedule, read-only
# permissions, and one release pin in the consuming
# repository, where GitHub requires the schedule trigger.
template="$here/../templates/cache-audit.yml"
[ -f "$template" ] || fail "cache-audit template missing"
grep -qx '    - cron: "17 4 \* \* 3"' "$template" \
  || fail "template weekly schedule"
grep -qx '  actions: read' "$template" || fail "template permissions"
test "$(grep -cE 'shared-ci-actions/cache-audit@<full-commit-sha> # v3\.0\.0$' \
  "$template")" = "1" || fail "template cache-audit pin"
# The parser count matches the commented-line count, so a
# respelled extra copy without the version comment fails.
test "$(python3 "$here/../yaml-guards/check.py" uses-count \
  "$template" 'geckonia/shared-ci-actions/cache-audit@<full-commit-sha>')" \
  = "1" || fail "template cache-audit pin count"
test "$(python3 "$here/../yaml-guards/check.py" uses-refs \
  geckonia/shared-ci-actions/cache-audit "$template" \
  | wc -l | tr -d ' ')" = "1" \
  || fail "template cache-audit pin occurrences"

# The action pins the test clock hook empty against an inherited
# job environment moving "now".
grep -qF 'CACHE_AUDIT_NOW: ""' "$here/action.yml" \
  || fail "action does not pin the clock hook against inherited job env"

echo "cache-audit tests passed"
