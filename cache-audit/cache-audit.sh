#!/usr/bin/env bash
# List the repository cache pool through gh and report it.
# The report is read-only; cache-prune owns deletion.
set -euo pipefail

fail() { echo "::error::$*" >&2; exit 2; }

repo=${REPOSITORY_INPUT:-${GITHUB_REPOSITORY:-}}
[ -n "$repo" ] || fail "repository is empty"
if ! [[ "$repo" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*/[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] \
  || [[ "$repo" == *".."* ]]; then
  fail "repository is not owner/name: $repo"
fi
[ -n "${GH_TOKEN:-}" ] || fail "token is empty"
limit=${LIMIT:-1000}
[[ "$limit" =~ ^[1-9][0-9]*$ ]] \
  || fail "limit '$limit' is not a positive integer"
budget_gb=${BUDGET_GB:-10}
if ! [[ "$budget_gb" =~ ^[0-9]+(\.[0-9]+)?$ ]] \
  || [[ "$budget_gb" =~ ^0+(\.0+)?$ ]]; then
  fail "budget-gb '$budget_gb' is not a positive number"
fi
stale_days=${STALE_DAYS:-7}
[[ "$stale_days" =~ ^[0-9]+$ ]] \
  || fail "stale-days '$stale_days' is not a non-negative integer"
fail_over_budget=${FAIL_OVER_BUDGET:-false}
case "$fail_over_budget" in
  true|false) ;;
  *) fail "fail-over-budget '$fail_over_budget' is not true or false" ;;
esac

here=$(cd "$(dirname "$0")" && pwd)
gh cache list --repo "$repo" --limit "$limit" \
  --json id,key,ref,sizeInBytes,createdAt,lastAccessedAt |
  REPOSITORY="$repo" LIMIT="$limit" BUDGET_GB="$budget_gb" \
    STALE_DAYS="$stale_days" FAIL_OVER_BUDGET="$fail_over_budget" \
    python3 "$here/cache-audit.py"
