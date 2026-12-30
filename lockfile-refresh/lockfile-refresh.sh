#!/usr/bin/env bash
# Refresh Cargo.lock, align own-crate Cargo.toml requirements to
# it through the sibling freshness toml-lock.py, and open or
# update the refresh PR with a PAT: events a PAT creates trigger
# workflows, events the workflow GITHUB_TOKEN creates do not, so
# a GITHUB_TOKEN PR would never run CI.
set -euo pipefail

fail() { echo "::error::$*" >&2; exit 1; }
out() { if [ -n "${GITHUB_OUTPUT:-}" ]; then printf '%s=%s\n' "$1" "$2" >>"$GITHUB_OUTPUT"; fi; }
script_dir=$(cd "$(dirname "$0")" && pwd)
retry_sleep=${LOCKFILE_REFRESH_RETRY_SLEEP:-10}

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
valid_ref() { # name value
  case "$2" in
    ""|@|HEAD|-*|*..*|*~*|*^*|*:*|*\?*|*\**|*\[*|*\\*|*" "*|*/|/*|*.|*.lock|*//*)
      fail "$1 '$2' is not a valid branch name" ;;
  esac
  git check-ref-format "refs/heads/$2" 2>/dev/null \
    || fail "$1 '$2' is not a valid branch name"
}
valid_ref branch "$branch"
valid_ref base "$base"
[ "$branch" != "$base" ] || fail "branch and base are both '$branch'; the refresh would push straight to the base"
if [ -n "${DEFAULT_BRANCH:-}" ]; then
  [ "$branch" != "$DEFAULT_BRANCH" ] || fail "branch '$branch' is the default branch; refusing to push the refresh to it"
fi

PAT_TOKEN="$token" TOKEN_NAME="$token_name" BASE_INPUT="$base" \
  PAT_CHECK_RETRY_SLEEP="$retry_sleep" REPOSITORY_INPUT="" \
  bash "$script_dir/../pat-check/pat-check.sh"

cd "${WORKING_DIRECTORY:-.}"
git rev-parse --git-dir >/dev/null 2>&1 || fail "working-directory is not a git checkout"
[ -z "$(git status --porcelain=v1 --no-renames)" ] || fail "checkout is dirty before the refresh"
[ -f Cargo.lock ] || fail "no Cargo.lock in the working directory"
prefix=$(git rev-parse --show-prefix)
toml_lock="$script_dir/../freshness/toml-lock.py"
[ -f "$toml_lock" ] || fail "toml-lock.py is missing beside lockfile-refresh: $toml_lock"

# The refresh output bound: a modified root Cargo.lock and
# modified Cargo.toml files outside target and .git, with each
# Cargo.toml change exactly the own-crate alignment rewrite
# output for the new lockfile. Added, deleted, typechanged, or
# renamed paths, a nested Cargo.lock, a mode change, and any
# other Cargo.toml content refuse.
guard_path_allowed() {
  case "$1" in
    Cargo.lock) return 0 ;;
    Cargo.toml|*/Cargo.toml)
      case "/$1/" in */target/*|*/.git/*) return 1 ;; esac
      return 0 ;;
    *) return 1 ;;
  esac
}
verify_toml_alignment() {
  # $1 old ref, $2 new ref or empty for the working tree, then
  # the changed Cargo.toml paths relative to the working
  # directory.
  local old_ref=$1 new_ref=$2 align_tmp old_dir new_dir path rc
  shift 2
  [ "$#" -gt 0 ] || return 0
  align_tmp=$(mktemp -d) || return 1
  old_dir="$align_tmp/old"
  new_dir="$align_tmp/new"
  mkdir -p "$old_dir" "$new_dir" || { rm -rf "$align_tmp"; return 1; }
  if [ -n "$new_ref" ]; then
    git show "$new_ref:./Cargo.lock" >"$new_dir/Cargo.lock" 2>/dev/null \
      || { rm -rf "$align_tmp"; return 1; }
  else
    cp Cargo.lock "$new_dir/Cargo.lock" \
      || { rm -rf "$align_tmp"; return 1; }
  fi
  for path in "$@"; do
    mkdir -p "$old_dir/$(dirname "$path")" "$new_dir/$(dirname "$path")" \
      || { rm -rf "$align_tmp"; return 1; }
    git show "$old_ref:./$path" >"$old_dir/$path" 2>/dev/null \
      || { rm -rf "$align_tmp"; return 1; }
    if [ -n "$new_ref" ]; then
      git show "$new_ref:./$path" >"$new_dir/$path" 2>/dev/null \
        || { rm -rf "$align_tmp"; return 1; }
    else
      cp -- "$path" "$new_dir/$path" \
        || { rm -rf "$align_tmp"; return 1; }
    fi
  done
  rc=0
  python3 "$toml_lock" alignment-diff "$old_dir" "$new_dir" "$@" || rc=$?
  rm -rf "$align_tmp"
  return "$rc"
}

export GH_TOKEN="$token"
gh auth setup-git --hostname github.com >/dev/null
git config user.name "github-actions[bot]"
git config user.email "github-actions[bot]@users.noreply.github.com"

# Reuse the automation-owned branch when it exists: its diff
# against the merge base must hold to the refresh output bound,
# anything else is a maintainer commit and refuses. Reset to
# the live base so the refresh always computes from the current
# lockfile.
reused=""
rc=0
git ls-remote --exit-code origin "refs/heads/$branch" >/dev/null 2>&1 || rc=$?
case "$rc" in
  0)
    echo "branch $branch already exists; reusing it"
    reused=1
    git fetch -q origin "+refs/heads/$branch:refs/remotes/origin/$branch" \
      "+refs/heads/$base:refs/remotes/origin/$base"
    merge_base=$(git merge-base "origin/$base" "origin/$branch")
    diff_file=$(mktemp)
    git diff --raw -z --no-renames \
      "$merge_base" "origin/$branch" >"$diff_file" \
      || { rm -f "$diff_file"; fail "git diff of branch $branch failed"; }
    toml_paths=()
    guard_bad=""
    while IFS= read -r -d '' meta; do
      IFS= read -r -d '' path || { guard_bad=1; break; }
      # Raw meta: :old-mode new-mode old-sha new-sha status
      meta=${meta#:}
      old_mode=${meta%% *}
      meta=${meta#* }
      new_mode=${meta%% *}
      status=${meta##* }
      case "$path" in
        "$prefix"*) path=${path#"$prefix"} ;;
        *) guard_bad=1 ;;
      esac
      if [ "$status" != M ] || [ "$old_mode" != "$new_mode" ] \
          || ! guard_path_allowed "$path"; then
        guard_bad=1
      fi
      case "$path" in
        Cargo.toml|*/Cargo.toml) toml_paths+=("$path") ;;
      esac
      case "$old_mode" in 100644|100755) ;; *) guard_bad=1 ;; esac
    done <"$diff_file"
    rm -f "$diff_file"
    [ -z "$guard_bad" ] \
      || fail "branch $branch carries changes besides a modified root Cargo.lock and own-crate Cargo.toml alignment; refusing to reuse it (delete $branch to re-create it)"
    verify_toml_alignment "$merge_base" "origin/$branch" \
      ${toml_paths[@]+"${toml_paths[@]}"} \
      || fail "branch $branch carries changes besides a modified root Cargo.lock and own-crate Cargo.toml alignment; refusing to reuse it (delete $branch to re-create it)"
    git checkout -qB "$branch" "origin/$branch"
    git reset -q --hard "origin/$base"
    ;;
  2)
    git fetch -q origin "+refs/heads/$base:refs/remotes/origin/$base"
    git checkout -qB "$branch" "origin/$base"
    ;;
  *) fail "git ls-remote failed ($rc)" ;;
esac

# The PAT leaves the environment while cargo runs repository
# configuration; it returns for the push and PR steps. The
# own-crate alignment runs in the same window: cargo update
# moves Cargo.lock alone, so each own-crate requirement floor
# is rewritten to the locked version before the change guard.
unset GH_TOKEN REFRESH_TOKEN
cargo update
python3 "$toml_lock" rewrite .
export GH_TOKEN="$token"
# Porcelain paths are relative to the checkout root; strip the
# working-directory prefix so the guard and staging judge paths
# relative to the working directory, and a change outside it
# refuses.
status_file=$(mktemp)
git status --porcelain=v1 -z --no-renames >"$status_file" \
  || { rm -f "$status_file"; fail "git status after cargo update failed"; }
changed_paths=()
toml_paths=()
guard_bad=""
while IFS= read -r -d '' record; do
  status=${record:0:2}
  path=${record:3}
  case "$path" in
    "$prefix"*) path=${path#"$prefix"} ;;
    *) guard_bad=1 ;;
  esac
  changed_paths+=("$path")
  if [ "$status" != " M" ] || ! guard_path_allowed "$path"; then
    guard_bad=1
  fi
  case "$path" in
    Cargo.toml|*/Cargo.toml) toml_paths+=("$path") ;;
  esac
  index_mode=$(git ls-files -s -- "$path" | cut -d' ' -f1)
  case "$index_mode" in
    100644) [ -x "$path" ] && guard_bad=1 ;;
    100755) [ -x "$path" ] || guard_bad=1 ;;
    *) guard_bad=1 ;;
  esac
done <"$status_file"
rm -f "$status_file"
if [ -n "$guard_bad" ] \
    || ! verify_toml_alignment HEAD "" \
      ${toml_paths[@]+"${toml_paths[@]}"}; then
  echo "::error::unexpected changed files after cargo update:" >&2
  printf '%s\n' ${changed_paths[@]+"${changed_paths[@]}"} >&2
  exit 1
fi
if [ "${#changed_paths[@]}" -eq 0 ]; then
  echo "Cargo.lock already fresh and own-crate requirements aligned; no PR."
  if [ -n "$reused" ]; then
    # Deleting the branch auto-closes the PR it carried.
    git push -q --force-with-lease="refs/heads/$branch:$(git rev-parse "origin/$branch")" \
      origin ":refs/heads/$branch"
  fi
  out changed false; out pr ""
  exit 0
fi
git add -- "${changed_paths[@]}"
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
  echo "Own-crate Cargo.toml requirements are aligned to the Cargo.lock versions."
  echo ""
  echo "Updated crates:"
  if [ -s "$updated" ]; then
    cat "$updated"
  elif git diff --quiet "origin/$base" HEAD -- Cargo.lock; then
    echo "- (no Cargo.lock entries changed; own-crate requirements aligned)"
  else
    echo "- (lockfile entries changed; see the diff)"
  fi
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
    if pr_url=$(gh pr create --base "$base" --head "$branch" --title "$title" --body-file "$body_file"); then
      pr=${pr_url##*/}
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
