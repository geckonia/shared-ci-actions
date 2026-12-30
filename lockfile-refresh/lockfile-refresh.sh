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
[ ! -L Cargo.lock ] || fail "Cargo.lock is a symlink; refusing to refresh through the link"
[ -f Cargo.lock ] || fail "no Cargo.lock in the working directory"
prefix=$(git rev-parse --show-prefix)
repo_root=$(git rev-parse --show-toplevel)
lock_path="${prefix}Cargo.lock"
toml_lock="$script_dir/../freshness/toml-lock.py"
[ -f "$toml_lock" ] || fail "toml-lock.py is missing beside lockfile-refresh: $toml_lock"
# toml-lock.py parses TOML with the standard-library tomllib,
# so the interpreter must be Python 3.11 or newer.
python_bin=""
for candidate in python3 python; do
  if "$candidate" -c 'import sys; sys.exit(sys.version_info < (3, 11))' >/dev/null 2>&1; then
    python_bin=$candidate
    break
  fi
done
[ -n "$python_bin" ] || fail "lockfile-refresh needs Python 3.11 or newer as python3 or python on PATH"
# Physical path: toml-lock.py refuses symlinked path
# components, and a logical temporary path can carry one.
guard_tmp=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$guard_tmp"' EXIT

is_manifest_path() {
  case "$1" in
    "${prefix}Cargo.toml"|"${prefix}"*/Cargo.toml) return 0 ;;
    *) return 1 ;;
  esac
}

# A changed manifest is automation output only when it is the
# exact own-crate alignment of its previous content against
# the lockfile; any other edit is a maintainer or cargo side
# effect and refuses.
alignment_only() { # label old-manifest new-manifest lockfile
  GH_TOKEN='' REFRESH_TOKEN='' "$python_bin" "$toml_lock" alignment \
    "$2" "$3" "$4" "$1"
}

reuse_refuse() {
  fail "branch $branch carries changes besides Cargo.lock and Cargo.toml own-crate alignment; refusing to reuse it (delete $branch to re-create it)"
}

export GH_TOKEN="$token"
gh auth setup-git --hostname github.com >/dev/null
git config user.name "github-actions[bot]"
git config user.email "github-actions[bot]@users.noreply.github.com"

# Reuse the automation-owned branch when it exists: its diff
# against the merge base must be a modified root Cargo.lock
# and own-crate alignment in modified Cargo.toml files only.
# Anything else is a maintainer commit and refuses before the
# branch is checked out or reset. Reset to the live base so
# the refresh always computes from the current lockfile.
reused=""
rc=0
git ls-remote --exit-code origin "refs/heads/$branch" >/dev/null 2>&1 || rc=$?
case "$rc" in
  0)
    echo "branch $branch already exists; reusing it"
    reused=1
    git fetch -q origin "+refs/heads/$branch:refs/remotes/origin/$branch" \
      "+refs/heads/$base:refs/remotes/origin/$base"
    merge_base=$(git merge-base "origin/$base" "origin/$branch") \
      || fail "branch $branch shares no history with $base; refusing to reuse it (delete $branch to re-create it)"
    git diff --raw -z --no-renames "$merge_base" "origin/$branch" \
      >"$guard_tmp/reuse.raw"
    : >"$guard_tmp/reuse-tomls.z"
    reuse_bad=""
    while IFS= read -r -d '' meta; do
      if ! IFS= read -r -d '' path; then reuse_bad=1; break; fi
      # shellcheck disable=SC2086
      set -- $meta
      old_mode=${1#:}
      new_mode=$2
      status=$5
      if [ "$status" != M ] || [ "$old_mode" != "$new_mode" ]; then
        reuse_bad=1
      fi
      case "$old_mode" in
        100644|100755) ;;
        *) reuse_bad=1 ;;
      esac
      if [ "$path" = "$lock_path" ]; then
        :
      elif is_manifest_path "$path"; then
        printf '%s\0' "$path" >>"$guard_tmp/reuse-tomls.z"
      else
        reuse_bad=1
      fi
    done <"$guard_tmp/reuse.raw"
    [ -z "$reuse_bad" ] || reuse_refuse
    if [ -s "$guard_tmp/reuse-tomls.z" ]; then
      git show "origin/$branch:$lock_path" >"$guard_tmp/reuse.lock" \
        2>/dev/null \
        || reuse_refuse
      while IFS= read -r -d '' path; do
        git show "$merge_base:$path" >"$guard_tmp/reuse-old.toml" \
          || reuse_refuse
        git show "origin/$branch:$path" >"$guard_tmp/reuse-new.toml" \
          || reuse_refuse
        if ! alignment_only "$path" "$guard_tmp/reuse-old.toml" \
            "$guard_tmp/reuse-new.toml" "$guard_tmp/reuse.lock" \
            >"$guard_tmp/alignment.log" 2>&1; then
          cat "$guard_tmp/alignment.log" >&2
          reuse_refuse
        fi
      done <"$guard_tmp/reuse-tomls.z"
    fi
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
"$python_bin" "$toml_lock" rewrite .
export GH_TOKEN="$token"

# The refresh may modify the root Cargo.lock and align
# existing Cargo.toml files, and nothing else: an added,
# deleted, typechanged, mode-changed, or nested-lockfile path,
# or a manifest edit beyond the alignment, refuses instead of
# entering the refresh PR.
git status --porcelain=v1 -z --no-renames >"$guard_tmp/status.z"
: >"$guard_tmp/changed.z"
: >"$guard_tmp/changed-tomls.z"
changed_count=0
changed_bad=""
while IFS= read -r -d '' record; do
  xy=${record:0:2}
  path=${record:3}
  changed_count=$((changed_count + 1))
  printf '%s\0' "$path" >>"$guard_tmp/changed.z"
  if [ "$xy" != " M" ]; then changed_bad=1; fi
  if [ "$path" = "$lock_path" ]; then
    :
  elif is_manifest_path "$path"; then
    printf '%s\0' "$path" >>"$guard_tmp/changed-tomls.z"
  else
    changed_bad=1
  fi
  if [ -L "$repo_root/$path" ]; then changed_bad=1; fi
  head_mode=$(git ls-tree HEAD -- ":(top,literal)$path" | cut -d' ' -f1)
  case "$head_mode" in
    100644)
      if [ -x "$repo_root/$path" ]; then changed_bad=1; fi
      ;;
    100755)
      if [ ! -x "$repo_root/$path" ]; then changed_bad=1; fi
      ;;
    *) changed_bad=1 ;;
  esac
done <"$guard_tmp/status.z"
if [ -n "$changed_bad" ]; then
  echo "::error::unexpected changed files after cargo update:" >&2
  tr '\0' '\n' <"$guard_tmp/changed.z" >&2
  exit 1
fi
while IFS= read -r -d '' path; do
  git show "HEAD:$path" >"$guard_tmp/changed-old.toml"
  if ! alignment_only "$path" "$guard_tmp/changed-old.toml" \
      "$repo_root/$path" Cargo.lock \
      >"$guard_tmp/alignment.log" 2>&1; then
    cat "$guard_tmp/alignment.log" >&2
    echo "::error::unexpected changed files after cargo update:" >&2
    tr '\0' '\n' <"$guard_tmp/changed.z" >&2
    exit 1
  fi
done <"$guard_tmp/changed-tomls.z"
if [ "$changed_count" -eq 0 ]; then
  echo "Cargo.lock already fresh and own-crate requirements aligned; no PR."
  if [ -n "$reused" ]; then
    # Deleting the branch auto-closes the PR it carried.
    git push -q --force-with-lease="refs/heads/$branch:$(git rev-parse "origin/$branch")" \
      origin ":refs/heads/$branch"
  fi
  out changed false; out pr ""
  exit 0
fi
while IFS= read -r -d '' changed_path; do
  git add -- ":(top,literal)$changed_path"
done <"$guard_tmp/changed.z"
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
