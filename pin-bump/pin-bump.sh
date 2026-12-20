#!/usr/bin/env bash
# Bump a pinned upstream tag: when the upstream repository has a
# newer matching tag, run the consuming repository update
# command and open or update the bump PR with a PAT, so CI runs
# on it.
set -euo pipefail
fail() { echo "::error::$*" >&2; exit 1; }
out() { if [ -n "${GITHUB_OUTPUT:-}" ]; then printf '%s=%s\n' "$1" "$2" >>"$GITHUB_OUTPUT"; fi; }
script_dir=$(cd "$(dirname "$0")" && pwd)
retry_sleep=${PIN_BUMP_RETRY_SLEEP:-10}

token=${PIN_TOKEN:-}
token_name=${TOKEN_NAME:-PIN_BUMP_PAT}
[ -n "${UPSTREAM:-}" ] || fail "upstream is empty"
[[ $UPSTREAM =~ ^[A-Za-z0-9_-][A-Za-z0-9_.-]*/\.?[A-Za-z0-9_-][A-Za-z0-9_.-]*$ ]] || fail "upstream '$UPSTREAM' is not owner/name"
[ -n "${CURRENT_COMMAND:-}" ] || fail "current-command is empty"
[ -n "${UPDATE_COMMAND:-}" ] || fail "update-command is empty"
branch=${BRANCH:-pin-bump}
base=${BASE_INPUT:-${DEFAULT_BRANCH:-}}
[ -n "$base" ] || fail "base is empty; refusing to guess the default branch"
for pair in "branch $branch" "base $base"; do
  # shellcheck disable=SC2086
  set -- $pair
  case "$2" in @|HEAD|-*|*..*|*~*|*^*|*:*|*\?*|*\**|*\[*|*\\*|*" "*|*/|/*|*.|*.lock|*//*)
    fail "$1 '$2' is not a valid branch name" ;;
  esac
  git check-ref-format "refs/heads/$2" 2>/dev/null || fail "$1 '$2' is not a valid branch name"
done
[ "$branch" != "$base" ] || fail "branch and base are both '$branch'; the bump would push straight to the base"
if [ -n "${DEFAULT_BRANCH:-}" ]; then
  [ "$branch" != "$DEFAULT_BRANCH" ] || fail "branch '$branch' is the default branch; refusing to push the bump to it"
fi
case ${AUTO_MERGE:-false} in true|false) ;; *) fail "auto-merge must be true or false" ;; esac

PAT_TOKEN="$token" TOKEN_NAME="$token_name" BASE_INPUT="$base" \
  PAT_CHECK_RETRY_SLEEP="$retry_sleep" REPOSITORY_INPUT="" \
  bash "$script_dir/../pat-check/pat-check.sh"

cd "${WORKING_DIRECTORY:-.}"
git rev-parse --git-dir >/dev/null 2>&1 || fail "working-directory is not a git checkout"
[ -z "$(git status --porcelain=v1 --no-renames)" ] || fail "checkout is dirty before the bump"

export GH_TOKEN="$token"
unset PIN_TOKEN
tags=$(gh api "repos/$UPSTREAM/tags" --paginate --jq '.[].name') \
  || fail "cannot list tags of $UPSTREAM"
latest=$(printf '%s\n' "$tags" \
  | grep -E "${TAG_PATTERN:-^v[0-9]+\\.[0-9]+\\.[0-9]+$}" | sort -V | tail -1) || true
[ -n "$latest" ] || fail "could not determine latest tag of $UPSTREAM"
current=$(env -u GH_TOKEN bash -c "$CURRENT_COMMAND") || fail "current-command failed"
current=$(printf '%s' "$current" | tr -d '[:space:]')
[ -n "$current" ] || fail "could not determine current pin"
ref_json=$(gh api "repos/$UPSTREAM/git/refs/tags/$latest") || fail "cannot resolve tag $latest"
tag_sha=$(printf '%s' "$ref_json" | jq -r '.object.sha')
tag_type=$(printf '%s' "$ref_json" | jq -r '.object.type')
[[ $tag_sha =~ ^[0-9a-f]{40}$ ]] || fail "could not determine tag object for $latest"
if [ "$tag_type" = tag ]; then
  sha=$(gh api "repos/$UPSTREAM/git/tags/$tag_sha" --jq '.object.sha')
else
  sha=$tag_sha
fi
[[ $sha =~ ^[0-9a-f]{40}$ ]] || fail "could not determine commit for tag $latest"
echo "latest tag: $latest ($sha), current pin: $current"
out latest "$latest"; out current "$current"; out sha "$sha"
if [ "${latest#v}" = "${current#v}" ]; then
  echo "pin already current; no PR."
  out changed false; out pr ""
  exit 0
fi
# Compare bare versions: a v-prefix difference or a prerelease
# pin still bumps to the release.
current_bare=${current#v}; latest_bare=${latest#v}
case "$latest_bare" in
  *-*)
    # A prerelease latest never replaces a release pin of the
    # same or newer version.
    newest=$(printf '%s\n%s\n' "${current_bare%%-*}" "${latest_bare%%-*}" | sort -V | tail -1)
    # SemVer prerelease ordering: numeric identifiers compare
    # numerically and sort before alphanumeric ones.
    suffix_newest=$(python3 - "${current_bare#*-}" "${latest_bare#*-}" <<'PYEOF'
import sys
import re
def natural(p):
    return [(0, int(x), "") if x.isascii() and x.isdigit() else (1, 0, x)
            for x in re.split(r"(\d+)", p) if x]
def key(s):
    return [(0, int(p), []) if p.isascii() and p.isdigit()
            else (1, 0, natural(p)) for p in s.split(".")]
a, b = sys.argv[1], sys.argv[2]
print(a if key(a) >= key(b) else b)
PYEOF
)
    if [ "$newest" != "${latest_bare%%-*}" ] \
        || { [ "${current_bare%%-*}" = "${latest_bare%%-*}" ] \
             && { [ "$current_bare" = "${current_bare%%-*}" ] \
                  || [ "$suffix_newest" != "${latest_bare#*-}" ]; }; }; then
      echo "current pin $current is ahead of latest tag $latest; no downgrade."
      out changed false; out pr ""
      exit 0
    fi ;;
esac
newest=$(printf '%s\n%s\n' "${current_bare%%-*}" "${latest_bare%%-*}" | sort -V | tail -1)
if [ "$newest" != "${latest_bare%%-*}" ]; then
  echo "current pin $current is ahead of latest tag $latest; no downgrade."
  out changed false; out pr ""
  exit 0
fi

gh auth setup-git --hostname github.com >/dev/null
git config user.name "github-actions[bot]"
git config user.email "github-actions[bot]@users.noreply.github.com"
reused=""
rc=0
git ls-remote --exit-code origin "refs/heads/$branch" >/dev/null 2>&1 || rc=$?
case "$rc" in
  0)
    reused=1
    git fetch -q origin "+refs/heads/$branch:refs/remotes/origin/$branch" \
      "+refs/heads/$base:refs/remotes/origin/$base"
    git checkout -qB "$branch" "origin/$base" ;;
  2)
    git fetch -q origin "+refs/heads/$base:refs/remotes/origin/$base"
    git checkout -qB "$branch" "origin/$base" ;;
  *) fail "git ls-remote failed ($rc)" ;;
esac

export LATEST="$latest" CURRENT="$current" SHA="$sha" UPSTREAM
unset GH_TOKEN
bash -c "$UPDATE_COMMAND"
export GH_TOKEN="$token"

paths=()
while IFS= read -r line; do
  line=${line#"${line%%[![:space:]]*}"}; line=${line%"${line##*[![:space:]]}"}
  line=${line%/}
  [ -n "$line" ] && paths+=("$line")
done <<<"${PIN_PATHS:-}"
[ "${#paths[@]}" -gt 0 ] || fail "paths is empty"
git add -- "${paths[@]}"
stray=""
while IFS= read -r -d '' line; do
  [ -n "$line" ] || continue
  path=${line:3}
  ok=0
  for p in "${paths[@]}"; do
    if [ "$path" = "$p" ] || [ "${path#"$p"/}" != "$path" ]; then ok=1; break; fi
  done
  [ "$ok" = 1 ] || stray="$stray$line
"
done < <(git status --porcelain=v1 -z --no-renames)
[ -z "$stray" ] || { printf '::error::the bump changed files outside paths:\n%s' "$stray" >&2; exit 1; }
[ -n "$(git status --porcelain=v1 --no-renames)" ] || fail "update command changed nothing"
title=${TITLE:-chore(deps): bump pin to $latest}
title=${title//\{latest\}/$latest}; title=${title//\{current\}/$current}
git commit -qm "$title"
if [ -n "$reused" ]; then
  git push -q --force-with-lease origin "$branch"
else
  git push -q origin "$branch"
fi
body=${BODY:-Bump the $UPSTREAM pin from $current to $latest ($sha).}
body=${body//\{latest\}/$latest}; body=${body//\{current\}/$current}; body=${body//\{sha\}/$sha}
list_pr() {
  gh pr list --head "$branch" --base "$base" --json number,isCrossRepository \
    --jq 'map(select(.isCrossRepository | not)) | .[0].number // empty'
}
pr=""
for attempt in 1 2 3; do
  if pr=$(list_pr); then break; fi
  [ "$attempt" -lt 3 ] && sleep "$retry_sleep"
done
if [ -z "$pr" ]; then
  pr_url=$(gh pr create --base "$base" --head "$branch" --title "$title" --body "$body") \
    || fail "failed to create PR for $branch"
  pr=${pr_url##*/}
else
  gh pr edit "$pr" --title "$title" --body "$body" >/dev/null
fi
if [ "${AUTO_MERGE:-false}" = true ]; then
  gh pr merge "$pr" --auto --rebase
fi
out changed true; out pr "$pr"
echo "bump PR: $pr"
