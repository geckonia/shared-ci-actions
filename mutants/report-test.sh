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
  if [ -n "${7:-}" ]; then
    printf 'rotation=%s\n' "$7" >>"$tmp/counts/mutants-counts-$1.txt"
  fi
  if [ -n "${8:-}" ]; then
    printf 'window=%s\n' "$8" >>"$tmp/counts/mutants-counts-$1.txt"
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
grep_q 'gh issue edit 7 --repo owner/repo' "$tmp/gh.log"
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
grep_q 'gh issue edit 7 --repo owner/repo' "$tmp/gh.log"
grep_q 'gh issue close 7 --repo owner/repo --reason completed' "$tmp/gh.log"
grep_q '<!-- mutants-unresolved: none -->' "$tmp/gh.log"
grep_absent 'Slice rotation' "$tmp/gh.log"
grep_absent 'gh issue create' "$tmp/gh.log"
grep_absent 'gh issue close 8' "$tmp/gh.log"

# The rotation line names the window the counts cover, in
# failing and clean bodies alike. A failing virtual shard
# opens the issue unresolved; the clean shards of its window
# do not join it.
reset_case; counts 0 3 1 0 2 survivors 41 0,1/3
counts 1 2 0 0 1 caught 41 0,1/3
EXPECTED=2; expect_rc 1
grep_q '- Slice rotation: 41 (virtual shards 0,1 of 3; counts cover this window of the scope)' "$tmp/gh.log"
grep_q '- Unresolved: 0/3' "$tmp/gh.log"
grep_q '<!-- mutants-unresolved: 0/3; clean: 1/3 -->' "$tmp/gh.log"
# A clean window that does not retest the unresolved shard
# comments and stays open, legacy body without a marker
# included: the survivor may sit in the untested window.
reset_case; counts 0 3 0 0 2 caught 42 0/2
RESULT=success; ISSUES_JSON=$open_issue
expect_rc 0
grep_q '- Slice rotation: 42 (virtual shards 0 of 2; counts cover this window of the scope)' "$tmp/gh.log"
grep_q 'Scheduled mutants run window clean, but unresolved shards remain.' "$tmp/gh.log"
grep_q '<!-- mutants-unresolved: unknown; clean: 0/2 -->' "$tmp/gh.log"
grep_q 'gh issue edit 7 --repo owner/repo' "$tmp/gh.log"
grep_absent 'gh issue close' "$tmp/gh.log"
# Shards disagreeing on the rotation, or a malformed value,
# make the counts unavailable. The trailing-star glob bug
# class: 41x is not a number in any numeric field.
reset_case; counts 0 3 0 0 2 caught 41 0,1/3
counts 1 2 0 0 1 caught 42 0,1/3
EXPECTED=2; RESULT=success; expect_rc 1
grep_q 'Counts: unavailable (the shard 1 count file is malformed)' "$tmp/gh.log"
reset_case; counts 0 3 0 0 2 caught 04x 0/2; RESULT=success; expect_rc 1
grep_q 'Counts: unavailable' "$tmp/gh.log"
reset_case; counts 0 3 0 0 2 caught 41x 0/2; RESULT=success; expect_rc 1
grep_q 'Counts: unavailable' "$tmp/gh.log"
grep_absent 'recovered' "$tmp/gh.log"
grep_absent 'gh issue close' "$tmp/gh.log"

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
grep_q 'gh issue edit 7' "$tmp/gh.log"
grep_q 'gh issue edit 9' "$tmp/gh.log"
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
malformed 'caught=41x
missed=0
timeout=0
unviable=2
'
malformed 'caught=3
missed=41x
timeout=0
unviable=2
'
malformed 'caught=3
missed=0
timeout=41x
unviable=2
'
malformed 'caught=3
missed=0
timeout=0
unviable=41x
'
malformed 'caught=3
missed=0
timeout=0
unviable=2
rotation=41
window=0/1
'
malformed 'caught=3
missed=0
timeout=0
unviable=2
rotation=41
window=2/2
'
malformed 'caught=3
missed=0
timeout=0
unviable=2
rotation=41
window=01/2
'
malformed 'caught=3
missed=0
timeout=0
unviable=2
rotation=41
window=0/02
'
malformed 'caught=3
missed=0
timeout=0
unviable=2
rotation=41
window=0,1/3
'
malformed 'caught=3
missed=0
timeout=0
unviable=2
rotation=41
window=0
'
malformed 'caught=3
missed=0
timeout=0
unviable=2
rotation=
window=0/2
'
malformed 'caught=3
missed=0
timeout=0
unviable=2
rotation=41
window=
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
bad_input 'EXPECTED=41x'
bad_input 'EXPECTED=08'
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
grep_q 'gh issue edit 7' "$tmp/gh.log"
grep_absent 'gh issue close' "$tmp/gh.log"
# A body-edit failure writes no comment and closes nothing:
# the marker state never lands stale behind a comment.
reset_case; counts 0 3 1 0 2; ISSUES_JSON=$open_issue
FAIL_MATCH='issue edit'
expect_rc 1
grep_absent 'gh issue comment' "$tmp/gh.log"
grep_absent 'gh issue close' "$tmp/gh.log"


# Unresolved virtual shards: the issue body marker is the
# state. A clean window closes the issue only when it retests
# every unresolved shard; otherwise it comments and stays
# open. Whole-scope and unknown entries clear only on a
# whole-scope clean run.
issue_with() {
  printf '[{"number":7,"title":"mutants: scheduled run failing","body":"<!-- mutants-unresolved: %s -->"}]' "$1"
}
# Clean window B does not close a survivor in window A.
reset_case; counts 0 3 0 0 2 caught 42 2,0/3
counts 1 2 0 0 1 caught 42 2,0/3
EXPECTED=2; RESULT=success; ISSUES_JSON=$(issue_with '1/3')
expect_rc 0
grep_q 'window clean, but unresolved shards remain' "$tmp/gh.log"
grep_q '<!-- mutants-unresolved: 1/3; clean: 0/3,2/3 -->' "$tmp/gh.log"
grep_absent 'gh issue close' "$tmp/gh.log"
# The window that retests the unresolved shard clean closes.
reset_case; counts 0 3 0 0 2 caught 43 1,2/3
counts 1 2 0 0 1 caught 43 1,2/3
EXPECTED=2; RESULT=success; ISSUES_JSON=$(issue_with '1/3')
expect_rc 0
grep_q 'Scheduled mutants run recovered.' "$tmp/gh.log"
grep_q '<!-- mutants-unresolved: none -->' "$tmp/gh.log"
grep_q 'gh issue close 7' "$tmp/gh.log"
# Partial overlap clears only the retested subset.
reset_case; counts 0 3 0 0 2 caught 43 1,2/3
counts 1 2 0 0 1 caught 43 1,2/3
EXPECTED=2; RESULT=success; ISSUES_JSON=$(issue_with '0/3,1/3')
expect_rc 0
grep_q '<!-- mutants-unresolved: 0/3; clean: 1/3,2/3 -->' "$tmp/gh.log"
grep_absent 'gh issue close' "$tmp/gh.log"
# A failing window adds its failing shard and clears a clean
# shard it retested.
reset_case; counts 0 3 1 0 2 survivors 44 0,1/3
counts 1 2 0 0 1 caught 44 0,1/3
EXPECTED=2; ISSUES_JSON=$(issue_with '1/3')
expect_rc 1
grep_q '<!-- mutants-unresolved: 0/3; clean: 1/3 -->' "$tmp/gh.log"
grep_absent 'gh issue close' "$tmp/gh.log"
# A whole-scope clean run clears virtual, whole and unknown.
reset_case; counts 0 3 0 0 2 caught
RESULT=success; ISSUES_JSON=$(issue_with '1/3,whole,unknown')
expect_rc 0
grep_q '<!-- mutants-unresolved: none -->' "$tmp/gh.log"
grep_q 'gh issue close 7' "$tmp/gh.log"
# A failing whole-scope run adds whole beside virtual entries.
reset_case; counts 0 3 1 0 2 survivors
ISSUES_JSON=$(issue_with '1/3')
expect_rc 1
grep_q '<!-- mutants-unresolved: 1/3,whole -->' "$tmp/gh.log"
# A clean window clears neither whole nor unknown.
for token in whole unknown; do
  reset_case; counts 0 3 0 0 2 caught 42 0/2
  RESULT=success; ISSUES_JSON=$(issue_with "$token")
  expect_rc 0
  grep_q "<!-- mutants-unresolved: $token; clean: 0/2 -->" "$tmp/gh.log"
  grep_absent 'gh issue close' "$tmp/gh.log"
done
# Malformed counts add unknown beside known entries.
reset_case; RESULT=success; ISSUES_JSON=$(issue_with '1/3')
expect_rc 1
grep_q '<!-- mutants-unresolved: 1/3,unknown -->' "$tmp/gh.log"
# A malformed marker, and a marker that is not a body line of
# its own, count as unknown.
reset_case; counts 0 3 0 0 2 caught 42 0/2
RESULT=success; ISSUES_JSON=$(issue_with 'bogus')
expect_rc 0
grep_q '<!-- mutants-unresolved: unknown; clean: 0/2 -->' "$tmp/gh.log"
grep_absent 'gh issue close' "$tmp/gh.log"
reset_case; counts 0 3 0 0 2 caught 42 0/2
RESULT=success
ISSUES_JSON='[{"number":7,"title":"mutants: scheduled run failing","body":"quoted <!-- mutants-unresolved: none -->"}]'
expect_rc 0
grep_q '<!-- mutants-unresolved: unknown; clean: 0/2 -->' "$tmp/gh.log"
grep_absent 'gh issue close' "$tmp/gh.log"
# A failed job with clean window counts leaves the whole
# window unresolved; clean counts with no result on a failed
# job prove nothing for that shard either.
reset_case; counts 0 3 0 0 2 caught 41 0,1/3
counts 1 2 0 0 1 caught 41 0,1/3
EXPECTED=2; expect_rc 1
grep_q '<!-- mutants-unresolved: 0/3,1/3 -->' "$tmp/gh.log"
reset_case; counts 0 3 0 0 2 '' 41 0,1/3
counts 1 2 0 0 1 caught 41 0,1/3
EXPECTED=2; ISSUES_JSON=$(issue_with '1/3')
expect_rc 1
grep_q '<!-- mutants-unresolved: 0/3; clean: 1/3 -->' "$tmp/gh.log"
# All shards supply the rotation/window pair or all omit it,
# in either file order; one line without the other is the
# same disagreement. Counts are unavailable, never recovery.
disagree() {
  grep_q 'Counts: unavailable (shard count files disagree on the slice window)' "$tmp/gh.log"
  grep_q '<!-- mutants-unresolved: unknown -->' "$tmp/gh.log"
  grep_absent 'gh issue close' "$tmp/gh.log"
}
reset_case; counts 0 3 0 0 2 caught 41 0,1/3
counts 1 2 0 0 1 caught
EXPECTED=2; RESULT=success; expect_rc 1; disagree
reset_case; counts 0 3 0 0 2 caught
counts 1 2 0 0 1 caught 41 0,1/3
EXPECTED=2; RESULT=success; expect_rc 1; disagree
reset_case; counts 0 3 0 0 2 caught 41
counts 1 2 0 0 1 caught 41
EXPECTED=2; RESULT=success; expect_rc 1; disagree
reset_case; counts 0 3 0 0 2 caught '' 0,1/3
counts 1 2 0 0 1 caught '' 0,1/3
EXPECTED=2; RESULT=success; expect_rc 1; disagree
reset_case; counts 0 3 0 0 2 caught 41 0,1/3
counts 1 2 0 0 1 caught 41 1,0/3
EXPECTED=2; RESULT=success; expect_rc 1
grep_q 'Counts: unavailable' "$tmp/gh.log"
grep_absent 'gh issue close' "$tmp/gh.log"
# Duplicate tracking issues union their markers and both
# carry the updated state.
reset_case; counts 0 3 0 0 2 caught 42 2,0/3
counts 1 2 0 0 1 caught 42 2,0/3
EXPECTED=2; RESULT=success
ISSUES_JSON='[{"number":9,"title":"mutants: scheduled run failing","body":"<!-- mutants-unresolved: 1/3 -->"},{"number":7,"title":"mutants: scheduled run failing","body":"<!-- mutants-unresolved: 0/3 -->"}]'
expect_rc 0
grep_q '<!-- mutants-unresolved: 1/3; clean: 0/3,2/3 -->' "$tmp/gh.log"
grep_q 'gh issue edit 7' "$tmp/gh.log"
grep_q 'gh issue edit 9' "$tmp/gh.log"
grep_q 'gh issue comment 7' "$tmp/gh.log"
grep_q 'gh issue comment 9' "$tmp/gh.log"
grep_absent 'gh issue close' "$tmp/gh.log"


# Clean coverage: passing virtual shards accumulate beside
# the unresolved set, and a full tile of one slicing clears
# whole, unknown and older-slicing entries a scope change
# stranded. Partial coverage round-trips in the marker.
reset_case; counts 0 3 0 0 2 caught 42 1,2/4
counts 1 2 0 0 1 caught 42 1,2/4
EXPECTED=2; RESULT=success; ISSUES_JSON=$(issue_with '0/3')
expect_rc 0
grep_q '- Clean coverage: 1/4, 2/4' "$tmp/gh.log"
grep_q '<!-- mutants-unresolved: 0/3; clean: 1/4,2/4 -->' "$tmp/gh.log"
grep_absent 'gh issue close' "$tmp/gh.log"
# The tile completes: the stranded older-slicing entry clears.
reset_case; counts 0 3 0 0 2 caught 43 3,0/4
counts 1 2 0 0 1 caught 43 3,0/4
EXPECTED=2; RESULT=success
ISSUES_JSON=$(issue_with '0/3; clean: 1/4,2/4')
expect_rc 0
grep_q 'Scheduled mutants run recovered.' "$tmp/gh.log"
grep_q '<!-- mutants-unresolved: none -->' "$tmp/gh.log"
grep_q 'gh issue close 7' "$tmp/gh.log"
# A full tile clears whole and unknown too.
for token in whole unknown; do
  reset_case; counts 0 3 0 0 2 caught 42 1/2
  RESULT=success; ISSUES_JSON=$(issue_with "$token; clean: 0/2")
  expect_rc 0
  grep_q '<!-- mutants-unresolved: none -->' "$tmp/gh.log"
  grep_q 'gh issue close 7' "$tmp/gh.log"
done
# Coverage from another slicing is pruned, not tiled.
reset_case; counts 0 3 0 0 2 caught 42 1,2/4
counts 1 2 0 0 1 caught 42 1,2/4
EXPECTED=2; RESULT=success
ISSUES_JSON=$(issue_with '0/3; clean: 1/3')
expect_rc 0
grep_q '<!-- mutants-unresolved: 0/3; clean: 1/4,2/4 -->' "$tmp/gh.log"
grep_absent 'gh issue close' "$tmp/gh.log"
# A failing shard leaves the coverage it was part of.
reset_case; counts 0 3 1 0 2 survivors 44 0,1/3
counts 1 2 0 0 1 caught 44 0,1/3
EXPECTED=2; ISSUES_JSON=$(issue_with '2/3; clean: 0/3,1/3')
expect_rc 1
grep_q '<!-- mutants-unresolved: 0/3,2/3; clean: 1/3 -->' "$tmp/gh.log"
# Malformed counts reset the coverage: the survivor may sit
# in a shard covered before the unidentifiable run.
reset_case; RESULT=success
ISSUES_JSON=$(issue_with '0/3; clean: 1/4,2/4')
expect_rc 1
grep_q '<!-- mutants-unresolved: 0/3,unknown -->' "$tmp/gh.log"
grep_absent 'clean:' "$tmp/gh.log"
# A malformed clean part counts as unknown, never coverage.
reset_case; counts 0 3 0 0 2 caught 42 0/2
RESULT=success; ISSUES_JSON=$(issue_with '1/3; clean: bogus')
expect_rc 0
grep_q '<!-- mutants-unresolved: unknown; clean: 0/2 -->' "$tmp/gh.log"
grep_absent 'gh issue close' "$tmp/gh.log"


# Duplicate coverage intersects: a stale duplicate body left
# by a partial edit failure cannot resurrect coverage a
# malformed-counts run reset, so the tile does not close.
reset_case; counts 0 3 0 0 2 caught 42 1/2
RESULT=success
ISSUES_JSON='[{"number":7,"title":"mutants: scheduled run failing","body":"<!-- mutants-unresolved: unknown -->"},{"number":9,"title":"mutants: scheduled run failing","body":"<!-- mutants-unresolved: unknown; clean: 0/2 -->"}]'
expect_rc 0
grep_q '<!-- mutants-unresolved: unknown; clean: 1/2 -->' "$tmp/gh.log"
grep_absent 'gh issue close' "$tmp/gh.log"
# Every duplicate body edits before any comment lands.
reset_case; counts 0 3 1 0 2 survivors
ISSUES_JSON='[{"number":7,"title":"mutants: scheduled run failing","body":"<!-- mutants-unresolved: whole -->"},{"number":9,"title":"mutants: scheduled run failing","body":"<!-- mutants-unresolved: whole -->"}]'
FAIL_MATCH='issue comment'
expect_rc 1
grep_q 'gh issue edit 7' "$tmp/gh.log"
grep_q 'gh issue edit 9' "$tmp/gh.log"
grep_absent 'gh issue close' "$tmp/gh.log"
# Ambiguous markers are malformed: two marker lines, or a
# repeated clean segment, count as unknown with no coverage
# from the body.
reset_case; counts 0 3 0 0 2 caught 42 1/2
RESULT=success
ISSUES_JSON='[{"number":7,"title":"mutants: scheduled run failing","body":"<!-- mutants-unresolved: unknown; clean: 0/2 -->\n<!-- mutants-unresolved: none -->"}]'
expect_rc 0
grep_q '<!-- mutants-unresolved: unknown; clean: 1/2 -->' "$tmp/gh.log"
grep_absent 'gh issue close' "$tmp/gh.log"
reset_case; counts 0 3 0 0 2 caught 42 1/2
RESULT=success; ISSUES_JSON=$(issue_with 'unknown; clean: bogus; clean: 0/2')
expect_rc 0
grep_q '<!-- mutants-unresolved: unknown; clean: 1/2 -->' "$tmp/gh.log"
grep_absent 'gh issue close' "$tmp/gh.log"

echo "mutants report tests passed"
