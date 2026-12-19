#!/usr/bin/env bash
# Refresh Cargo.lock and open or update the refresh PR with a PAT:
# events a PAT creates trigger workflows, events the workflow
# GITHUB_TOKEN creates do not, so a GITHUB_TOKEN PR would never
# run CI.
set -euo pipefail

fail() { echo "::error::$*" >&2; exit 1; }
out() { if [ -n "${GITHUB_OUTPUT:-}" ]; then printf '%s=%s\n' "$1" "$2" >>"$GITHUB_OUTPUT"; fi; }
script_dir=$(cd "$(dirname "$0")" && pwd)
retry_sleep=${LOCKFILE_REFRESH_RETRY_SLEEP:-10}
api=${LOCKFILE_REFRESH_API:-https://api.github.com}

token=${REFRESH_TOKEN:-}
token_name=${TOKEN_NAME:-LOCKFILE_REFRESH_PAT}
case "$token" in
  github_pat_*) ;;
  "") fail "secrets.$token_name is not set. Create a fine-grained PAT with contents:write and pull-requests:write on ${GITHUB_REPOSITORY:-this repository} and store it as $token_name." ;;
  *) fail "secrets.$token_name is not a fine-grained PAT (github_pat_): pass one so the refresh PR triggers CI" ;;
esac
case ${AUTO_MERGE:-false} in true|false) ;; *) fail "auto-merge must be true or false" ;; esac
branch=${BRANCH:-lockfile-refresh}
title=${TITLE:-chore(deps): refresh Cargo.lock}
base=${BASE_INPUT:-${DEFAULT_BRANCH:-}}
[ -n "$base" ] || fail "base is empty; refusing to guess the default branch"
[ -n "${GITHUB_REPOSITORY:-}" ] || fail "GITHUB_REPOSITORY is empty; cannot verify the refresh token"
case "$branch" in -*|*..*|*~*|*^*|*:*|*\?*|*\**|*\[*|*\\*|*" "*|*/|/*) fail "branch '$branch' is not a valid branch name" ;; esac

# Token liveness, without printing anything secret: push permission
# from the repos API, pull-requests:write probed with a head that
# cannot be a branch (`~` is invalid in a ref name, so validation
# can never pass and the probe can never create a PR). Authorized
# answers 422/404; refused answers 403. Transient failures retry.
probe() { # url [data] -> sets code, body in $resp_file
  local url=$1 data=${2:-}
  if [ -n "$data" ]; then
    code=$(curl -s --connect-timeout 10 --max-time 30 -o "$resp_file" -w '%{http_code}' -X POST "$url" \
      -H "Authorization: Bearer $token" -H "Accept: application/vnd.github+json" \
      -d "$data" 2>/dev/null) || code=000
  else
    code=$(curl -s --connect-timeout 10 --max-time 30 -o "$resp_file" -w '%{http_code}' "$url" \
      -H "Authorization: Bearer $token" -H "Accept: application/vnd.github+json" 2>/dev/null) || code=000
  fi
}
resp_file=$(mktemp)
trap 'rm -f "$resp_file"' EXIT
push_ok=""
for attempt in 1 2 3; do
  probe "$api/repos/$GITHUB_REPOSITORY"
  case "$code" in
    200)
      if [ "$(jq -r '.permissions.push' "$resp_file" 2>/dev/null)" = "true" ]; then push_ok=1; break; fi
      fail "secrets.$token_name does not authenticate with push permission on $GITHUB_REPOSITORY. Check the PAT is alive, scoped to this repo, and carries contents:write." ;;
    401) fail "secrets.$token_name does not authenticate on $GITHUB_REPOSITORY. Check the PAT is alive." ;;
    403) fail "secrets.$token_name is refused on $GITHUB_REPOSITORY (403). Check the PAT is alive and scoped to this repo." ;;
    000|429|500|502|503|504)
      if [ "$attempt" -lt 3 ]; then echo "token liveness attempt $attempt got HTTP $code; retrying..." >&2; sleep "$retry_sleep"; fi ;;
    *) fail "token liveness probe got unexpected HTTP $code from the API." ;;
  esac
done
[ -n "$push_ok" ] || fail "could not verify secrets.$token_name after 3 attempts; the API may be unreachable."
pr_write_ok=""
for attempt in 1 2 3; do
  probe "$api/repos/$GITHUB_REPOSITORY/pulls" \
    "{\"head\":\"__lockfile-refresh-scope-probe~__\",\"base\":\"$base\",\"title\":\"scope probe\"}"
  case "$code" in
    422|404) pr_write_ok=1; break ;;
    403) fail "secrets.$token_name lacks pull-requests:write on $GITHUB_REPOSITORY. PR creation was refused (403). Add pull-requests:write to the PAT." ;;
    401) fail "secrets.$token_name does not authenticate on $GITHUB_REPOSITORY. Check the PAT is alive." ;;
    000|429|500|502|503|504)
      if [ "$attempt" -lt 3 ]; then echo "PR-scope probe attempt $attempt got HTTP $code; retrying..." >&2; sleep "$retry_sleep"; fi ;;
    *) fail "PR-scope probe got unexpected HTTP $code from the API." ;;
  esac
done
[ -n "$pr_write_ok" ] || fail "could not verify pull-requests:write for secrets.$token_name after 3 attempts; the API may be unreachable."
rm -f "$resp_file"; trap - EXIT

cd "${WORKING_DIRECTORY:-.}"
git rev-parse --git-dir >/dev/null 2>&1 || fail "working-directory is not a git checkout"
[ -z "$(git status --porcelain=v1 --no-renames)" ] || fail "checkout is dirty before the refresh"
[ -f Cargo.lock ] || fail "no Cargo.lock in the working directory"

export GH_TOKEN="$token"
unset REFRESH_TOKEN
gh auth setup-git --hostname github.com >/dev/null
git config user.name "github-actions[bot]"
git config user.email "github-actions[bot]@users.noreply.github.com"

# Reuse the automation-owned branch when it exists: its diff against
# the base must be Cargo.lock only, anything else is a maintainer
# commit and refuses. Reset to the live base so the refresh always
# computes from the current lockfile.
reused=""
rc=0
git ls-remote --exit-code --heads origin "$branch" >/dev/null 2>&1 || rc=$?
case "$rc" in
  0)
    echo "branch $branch already exists; reusing it"
    reused=1
    git fetch -q origin "+refs/heads/$branch:refs/remotes/origin/$branch" \
      "+refs/heads/$base:refs/remotes/origin/$base"
    git checkout -q "$branch"
    diff_out=$(git diff --name-only "origin/$base...HEAD" -- .)
    if [ -n "$diff_out" ]; then
      others=$(printf '%s\n' "$diff_out" | grep -v '^Cargo.lock$' || true)
    else
      others=""
    fi
    [ -z "$others" ] || fail "branch $branch carries non-lockfile changes; refusing to reuse it (delete $branch to re-create it)"
    git reset -q --hard "origin/$base"
    ;;
  2)
    git fetch -q origin "+refs/heads/$base:refs/remotes/origin/$base"
    git checkout -qb "$branch" "origin/$base"
    ;;
  *) fail "git ls-remote failed ($rc)" ;;
esac

cargo update
changed=$(git status --porcelain=v1 --no-renames | awk '{print $2}' | sort)
if [ -n "$changed" ] && [ "$changed" != "Cargo.lock" ]; then
  echo "::error::unexpected changed files after cargo update:" >&2
  printf '%s\n' "$changed" >&2
  exit 1
fi
if git diff --quiet -- Cargo.lock; then
  echo "Cargo.lock already fresh; no PR."
  if [ -n "$reused" ]; then
    # Deleting the branch auto-closes the PR it carried.
    git push -q origin --delete "$branch"
  fi
  out changed false; out pr ""
  exit 0
fi
git add Cargo.lock
git commit -qm "$title"
if [ -n "$reused" ]; then
  git push -q --force-with-lease origin "$branch"
else
  git push -q origin "$branch"
fi

# Updated crates for the PR body, parsed from the lockfile diff by
# the sibling lockfile-crates script, not cargo update output.
updated=$(mktemp)
INPUT_BASE="origin/$base" INPUT_OUTPUT="$updated" \
  bash "$script_dir/../lockfile-crates/lockfile-crates.sh"
body_file=$(mktemp)
{
  echo "Refresh Cargo.lock to the latest compatible versions, including transitive-only updates Dependabot never proposes (it only bumps direct Cargo.toml dependencies)."
  echo ""
  echo "Updated crates:"
  if [ -s "$updated" ]; then cat "$updated"; else echo "- (lockfile entries changed; see the diff)"; fi
  echo ""
  echo "If a Dependabot PR covers the same entries, close whichever goes stale first."
} >"$body_file"
rm -f "$updated"

list_pr() {
  gh pr list --head "$branch" --base "$base" --json number,isCrossRepository \
    --jq 'map(select(.isCrossRepository | not)) | .[0].number // empty'
}
pr=""
pr_list_ok=""
for attempt in 1 2 3; do
  if pr=$(list_pr); then pr_list_ok=1; break; fi
  if [ "$attempt" -lt 3 ]; then echo "pr-list attempt $attempt failed; retrying..." >&2; sleep "$retry_sleep"; fi
done
[ -n "$pr_list_ok" ] || fail "failed to list PRs for $branch after 3 attempts"
if [ -z "$pr" ]; then
  pr_create_ok=""
  for attempt in 1 2 3; do
    if pr=$(gh pr create --base "$base" --head "$branch" --title "$title" --body-file "$body_file"); then
      pr_create_ok=1; break
    fi
    # The create may have landed and then timed out; re-list
    # before retrying so an existing PR is reused, not duplicated.
    if pr=$(list_pr 2>/dev/null) && [ -n "$pr" ]; then
      echo "pr-create attempt $attempt failed but the PR exists; reusing PR #$pr" >&2
      break
    fi
    if [ "$attempt" -lt 3 ]; then echo "pr-create attempt $attempt failed; retrying..." >&2; sleep "$retry_sleep"; fi
  done
  [ -n "$pr_create_ok" ] || [ -n "$pr" ] || fail "failed to create PR for $branch after 3 attempts"
else
  echo "reusing PR #$pr"
  pr_edit_ok=""
  for attempt in 1 2 3; do
    if gh pr edit "$pr" --body-file "$body_file" >/dev/null; then pr_edit_ok=1; break; fi
    if [ "$attempt" -lt 3 ]; then echo "pr-edit attempt $attempt failed; retrying..." >&2; sleep "$retry_sleep"; fi
  done
  [ -n "$pr_edit_ok" ] || fail "failed to update PR #$pr body after 3 attempts"
fi
rm -f "$body_file"
if [ "${AUTO_MERGE:-false}" = true ]; then
  gh pr merge "$pr" --auto --rebase
fi
out changed true; out pr "$pr"
echo "refresh PR: $pr"
