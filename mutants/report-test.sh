#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$tmp/bin" "$tmp/counts"
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf 'gh %s\n' "$*" >>"$GH_LOG"
if [ -n "${GH_FAIL_MATCH:-}" ]; then
  case "$*" in
    *"$GH_FAIL_MATCH"*) echo "stub gh failure" >&2; exit 1 ;;
  esac
fi
case "${1:-} ${2:-}" in
  "issue list") printf '%s\n' "${GH_ISSUES_JSON:-[]}" ;;
  "issue create") echo "https://example.invalid/issues/99" ;;
esac
EOF
chmod +x "$tmp/bin/gh"
run() {
  PATH="$tmp/bin:$PATH" GH_LOG="$tmp/gh.log" GH_TOKEN=test-token \
    GH_ISSUES_JSON="${ISSUES_JSON:-[]}" GH_FAIL_MATCH="${FAIL_MATCH:-}" \
    MUTANTS_REPORT_EVENT="${EVENT-schedule}" \
    MUTANTS_REPORT_REPOSITORY="${REPO-owner/repo}" \
    MUTANTS_REPORT_RUN_URL="${RUN_URL-https://example.invalid/actions/runs/42}" \
    MUTANTS_REPORT_RUN_ATTEMPT="${ATTEMPT-1}" \
    MUTANTS_REPORT_NEEDS_RESULT="${RESULT-failure}" \
    MUTANTS_REPORT_COUNTS_DIR="${COUNTS_DIR-$tmp/counts}" \
    MUTANTS_REPORT_EXPECTED_SHARDS="${EXPECTED-}" \
    bash "$here/report.sh"
}
reset_case() {
  : >"$tmp/gh.log"
  rm -rf "$tmp/counts"; mkdir -p "$tmp/counts"
  unset EVENT REPO RUN_URL ATTEMPT RESULT COUNTS_DIR EXPECTED \
    ISSUES_JSON FAIL_MATCH
}
counts() {
  printf 'caught=%s\nmissed=%s\ntimeout=%s\nunviable=%s\n' \
    "$2" "$3" "$4" "$5" >"$tmp/counts/mutants-counts-$1.txt"
  if [ -n "${6:-}" ]; then
    printf 'result=%s\n' "$6" >>"$tmp/counts/mutants-counts-$1.txt"
  fi
}
expect_rc() {
  local want=$1 rc
  set +e; run >"$tmp/log" 2>&1; rc=$?; set -e
  [ "$rc" -eq "$want" ] || { cat "$tmp/log" "$tmp/gh.log"; fail "exit $rc, want $want"; }
}
grep_q() { grep -qF -- "$1" "$2" || { cat "$2"; fail "missing '$1' in $2"; }; }
grep_absent() {
  if grep -qF -- "$1" "$2"; then cat "$2"; fail "unexpected '$1' in $2"; fi
}
open_issue='[{"number":8,"title":"other work"},{"number":7,"title":"mutants: scheduled run failing"}]'

# Failing run, no tracking issue: label ensured, issue opened
# with the summed counts, report exits non-zero.
reset_case; counts 0 3 1 0 2; counts 1 2 0 1 1; EXPECTED=2
expect_rc 1
grep_q 'gh label create mutants --repo owner/repo --force' "$tmp/gh.log"
grep_q 'gh issue list --repo owner/repo --state open --label mutants' "$tmp/gh.log"
grep_q 'gh issue create --repo owner/repo --title mutants: scheduled run failing --label mutants' "$tmp/gh.log"
grep_q 'Scheduled mutants run failed.' "$tmp/gh.log"
grep_q '- Run: https://example.invalid/actions/runs/42 (attempt 1)' "$tmp/gh.log"
grep_q '- Job result: failure' "$tmp/gh.log"
grep_q '- Counts: caught 5, missed 1, timeout 1, unviable 3' "$tmp/gh.log"
grep_absent 'gh issue comment' "$tmp/gh.log"
grep_absent 'gh issue close' "$tmp/gh.log"

# Failing run with the tracking issue open: comment on the
# exact-title issue only, no second issue.
reset_case; counts 0 3 1 0 2; ISSUES_JSON=$open_issue; ATTEMPT=2
expect_rc 1
grep_q 'gh issue comment 7 --repo owner/repo' "$tmp/gh.log"
grep_q '(attempt 2)' "$tmp/gh.log"
grep_absent 'gh issue create' "$tmp/gh.log"
grep_absent 'gh issue comment 8' "$tmp/gh.log"
grep_absent 'gh issue close' "$tmp/gh.log"

# A failed job with clean counts still reports as failing.
reset_case; counts 0 3 0 0 2
expect_rc 1
grep_q 'gh issue create' "$tmp/gh.log"
grep_q '- Counts: caught 3, missed 0, timeout 0, unviable 2' "$tmp/gh.log"

# Cancelled and skipped jobs report as failing.
for result in cancelled skipped; do
  reset_case; counts 0 3 0 0 2; RESULT=$result
  expect_rc 1
  grep_q "- Job result: $result" "$tmp/gh.log"
  grep_q 'gh issue create' "$tmp/gh.log"
done

# A successful job with survivors or timeouts reports as
# failing: the counts outrank the job result.
reset_case; counts 0 3 1 0 2; RESULT=success
expect_rc 1
grep_q 'gh issue create' "$tmp/gh.log"
reset_case; counts 0 3 0 1 2; RESULT=success
expect_rc 1
grep_q 'gh issue create' "$tmp/gh.log"

# Recovered run: recovery comment, then close, exit zero.
reset_case; counts 0 3 0 0 2; RESULT=success; ISSUES_JSON=$open_issue
expect_rc 0
grep_q 'gh issue comment 7 --repo owner/repo' "$tmp/gh.log"
grep_q 'Scheduled mutants run recovered.' "$tmp/gh.log"
grep_q '- Counts: caught 3, missed 0, timeout 0, unviable 2' "$tmp/gh.log"
grep_q 'gh issue close 7 --repo owner/repo --reason completed' "$tmp/gh.log"
grep_absent 'gh issue create' "$tmp/gh.log"
grep_absent 'gh issue close 8' "$tmp/gh.log"

# Recovered run with no tracking issue: no write beyond the
# label ensure and the lookup.
reset_case; counts 0 3 0 0 2; RESULT=success
expect_rc 0
grep_absent 'gh issue create' "$tmp/gh.log"
grep_absent 'gh issue comment' "$tmp/gh.log"
grep_absent 'gh issue close' "$tmp/gh.log"

# Duplicate tracking issues all close on recovery.
reset_case; counts 0 3 0 0 2; RESULT=success
ISSUES_JSON='[{"number":9,"title":"mutants: scheduled run failing"},{"number":7,"title":"mutants: scheduled run failing"}]'
expect_rc 0
grep_q 'gh issue close 7' "$tmp/gh.log"
grep_q 'gh issue close 9' "$tmp/gh.log"

# A cap-refused shard names budget-exceeded in the issue
# beside its zero counts, and a failing shard result outranks
# a successful job result.
reset_case; counts 0 0 0 0 0 budget-exceeded
counts 1 3 0 0 1 caught; EXPECTED=2
expect_rc 1
grep_q '- Counts: caught 3, missed 0, timeout 0, unviable 1' "$tmp/gh.log"
grep_q '- Shard results: caught x1, budget-exceeded x1' "$tmp/gh.log"
grep -q '^- Shard results: caught x1, budget-exceeded x1$' "$tmp/gh.log" \
  || fail "shard results not on its own body line"
reset_case; counts 0 0 0 0 0 budget-exceeded; RESULT=success
expect_rc 1
grep_q 'gh issue create' "$tmp/gh.log"
grep_q '- Shard results: budget-exceeded x1' "$tmp/gh.log"
grep_absent 'recovered' "$tmp/gh.log"

# Manual and pull request runs update no issue and call no gh.
for event in workflow_dispatch pull_request push; do
  reset_case; counts 0 3 1 0 2; EVENT=$event
  expect_rc 0
  [ ! -s "$tmp/gh.log" ] || { cat "$tmp/gh.log"; fail "gh called for $event"; }
done

# Missing counts report as failing with counts unavailable,
# even when the job succeeded.
reset_case; RESULT=success
expect_rc 1
grep_q 'gh issue create' "$tmp/gh.log"
grep_q '- Counts: unavailable (no shard count files were downloaded)' "$tmp/gh.log"
reset_case; RESULT=success; COUNTS_DIR="$tmp/missing"
expect_rc 1
grep_q '- Counts: unavailable (the count directory is missing)' "$tmp/gh.log"

# A shard count short of, or outside, the expected set is
# unavailable counts, never a partial sum.
reset_case; counts 0 3 0 0 2; RESULT=success; EXPECTED=2
expect_rc 1
grep_q '- Counts: unavailable (expected 2 shard count files, found 1)' "$tmp/gh.log"
reset_case; counts 0 3 0 0 2; counts 5 3 0 0 2; RESULT=success; EXPECTED=2
expect_rc 1
grep_q 'outside the expected shard range' "$tmp/gh.log"

# Malformed count files report as failing, never as recovery.
malformed() {
  reset_case; RESULT=success
  printf '%s' "$1" >"$tmp/counts/mutants-counts-0.txt"
  expect_rc 1
  grep_q 'gh issue create' "$tmp/gh.log"
  grep_q '- Counts: unavailable (the shard 0 count file is malformed)' "$tmp/gh.log"
  grep_absent 'recovered' "$tmp/gh.log"
}
malformed 'caught=3
missed=0
timeout=0
'
malformed 'caught=3
caught=4
missed=0
timeout=0
unviable=2
'
malformed 'caught=3
missed=-1
timeout=0
unviable=2
'
malformed 'caught=3
missed=
timeout=0
unviable=2
'
malformed 'caught=03
missed=0
timeout=0
unviable=2
'
malformed 'caught=3
missed=0
timeout=0
unviable=2
extra=1
'
malformed 'caught=3
missed=0
timeout=0
unviable=1234567890
'
malformed 'not counts
'
malformed 'caught=3
missed=0
timeout=0
unviable=2
result=bogus
'
malformed 'caught=3
missed=0
timeout=0
unviable=2
result=
'
malformed 'caught=3
missed=0
timeout=0
unviable=2
result=caught
result=caught
'

# A symlinked or misnamed count file is unavailable counts.
reset_case; RESULT=success; counts 1 3 0 0 2
ln -s mutants-counts-1.txt "$tmp/counts/mutants-counts-0.txt"
expect_rc 1
grep_q 'not a regular file' "$tmp/gh.log"
reset_case; RESULT=success
printf 'caught=3\nmissed=0\ntimeout=0\nunviable=2\n' \
  >"$tmp/counts/mutants-counts-01.txt"
expect_rc 1
grep_q 'a shard count file name is malformed' "$tmp/gh.log"

# Malformed report inputs fail before any gh call.
bad_input() {
  reset_case; counts 0 3 0 0 2
  eval "$1"
  expect_rc 1
  [ ! -s "$tmp/gh.log" ] || { cat "$tmp/gh.log"; fail "gh called for $1"; }
}
bad_input 'EVENT='
bad_input 'REPO=owner'
bad_input 'REPO=owner/repo/extra'
bad_input 'REPO=../repo'
bad_input 'RUN_URL=http://example.invalid/runs/42'
bad_input 'RUN_URL="https://example.invalid/runs/42) [x](y"'
bad_input 'ATTEMPT=0'
bad_input 'ATTEMPT=first'
bad_input 'RESULT=green'
bad_input 'RESULT='
bad_input 'EXPECTED=0'
bad_input 'EXPECTED=many'
bad_input 'COUNTS_DIR='

# A gh failure exits non-zero and writes nothing further.
reset_case; counts 0 3 1 0 2; FAIL_MATCH='issue list'
expect_rc 1
grep_absent 'gh issue create' "$tmp/gh.log"
reset_case; counts 0 3 1 0 2; FAIL_MATCH='label create'
expect_rc 1
grep_absent 'gh issue list' "$tmp/gh.log"
reset_case; counts 0 3 0 0 2; RESULT=success; ISSUES_JSON=$open_issue
FAIL_MATCH='issue comment'
expect_rc 1
grep_absent 'gh issue close' "$tmp/gh.log"

echo "mutants report tests passed"
