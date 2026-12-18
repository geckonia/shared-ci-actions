#!/usr/bin/env bash
# Open the post-release bump PR with a PAT: events a PAT creates
# trigger workflows, events the workflow GITHUB_TOKEN creates do not.
set -euo pipefail

fail() { echo "::error::$*" >&2; exit 1; }
out() { if [ -n "${GITHUB_OUTPUT:-}" ]; then printf '%s=%s\n' "$1" "$2" >>"$GITHUB_OUTPUT"; fi; }
skip() { echo "$1"; out next ""; out bumped false; out pr ""; exit 0; }

released=${RELEASED:-}
semver='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
if [[ $released =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)-[0-9A-Za-z.-]+$ ]]; then
  skip "released $released is a pre-release; no post-release bump"
fi
[[ $released =~ $semver ]] || fail "released version '$released' is not a bare X.Y.Z"
token=${BUMP_TOKEN:-}
case "$token" in
  github_pat_*) ;;
  "") fail "token is empty: pass a fine-grained PAT with contents:write and pull-requests:write, not the workflow GITHUB_TOKEN" ;;
  *) fail "token is not a fine-grained PAT (github_pat_): pass one so the bump PR triggers CI" ;;
esac
next=${NEXT_INPUT:-}
if [ -z "$next" ]; then
  IFS=. read -r major minor patch <<<"$released"
  next="$major.$minor.$((10#$patch + 1))"
fi
[[ $next =~ $semver ]] || fail "next version '$next' is not a bare X.Y.Z"
version_gt() { # a b: true when a > b, both bare X.Y.Z
  local a1 a2 a3 b1 b2 b3
  IFS=. read -r a1 a2 a3 <<<"$1"; IFS=. read -r b1 b2 b3 <<<"$2"
  [ "${#a1}" -le 9 ] && [ "${#a2}" -le 9 ] && [ "${#a3}" -le 9 ] || return 2
  if ((10#$a1 != 10#$b1)); then ((10#$a1 > 10#$b1)); return; fi
  if ((10#$a2 != 10#$b2)); then ((10#$a2 > 10#$b2)); return; fi
  ((10#$a3 > 10#$b3))
}
for v in "$released" "$next"; do
  IFS=. read -r x y z <<<"$v"
  if [ "${#x}" -gt 9 ] || [ "${#y}" -gt 9 ] || [ "${#z}" -gt 9 ]; then fail "version $v component too large"; fi
done
version_gt "$next" "$released" || fail "next version $next is not greater than released $released"
case ${AUTO_MERGE:-true} in true|false) ;; *) fail "auto-merge must be true or false" ;; esac
[ -n "${BUMP_COMMAND:-}" ] || fail "bump-command is empty"
[ -n "${BUMP_BASE:-}" ] || fail "base is empty"
[ -n "${BRANCH_PREFIX:-}" ] || fail "branch-prefix is empty"

cd "${WORKING_DIRECTORY:-.}"
git rev-parse --git-dir >/dev/null 2>&1 || fail "working-directory is not a git checkout"
[ -z "$(git status --porcelain=v1 --no-renames)" ] || fail "checkout is dirty before the bump"

manifest=${MANIFEST:-Cargo.toml}
[ -f "$manifest" ] || fail "manifest $manifest not found"
current=$(python3 - "$manifest" <<'PYEOF'
import sys, tomllib
try:
    with open(sys.argv[1], "rb") as fh:
        data = tomllib.load(fh)
except Exception as exc:
    print(f"cannot parse {sys.argv[1]}: {exc}", file=sys.stderr); raise SystemExit(1)
version = data.get("package", {}).get("version")
if isinstance(version, dict):
    version = data.get("workspace", {}).get("package", {}).get("version")
if not isinstance(version, str) or not version:
    version = data.get("workspace", {}).get("package", {}).get("version")
if not isinstance(version, str) or not version:
    print("no package or workspace.package version found", file=sys.stderr); raise SystemExit(1)
print(version)
PYEOF
) || fail "cannot read current version from $manifest"
if [ "$current" != "$released" ]; then
  if [[ $current =~ $semver ]] && version_gt "$current" "$released"; then
    skip "main already carries $current, past released $released; nothing to bump"
  fi
  fail "manifest version $current is not released $released and is not past it"
fi

export NEXT="$next" RELEASED="$released"
head_before=$(git rev-parse HEAD)
unset BUMP_TOKEN
bash -c "$BUMP_COMMAND"
[ "$(git rev-parse HEAD)" = "$head_before" ] || fail "bump command moved HEAD"
# The bump result must carry the next version.
[ -f "$manifest" ] || fail "manifest $manifest missing after the bump"
after=$(python3 - "$manifest" <<'PYEOF'
import sys, tomllib
try:
    with open(sys.argv[1], "rb") as fh: data = tomllib.load(fh)
except Exception as exc:
    print(f"cannot parse {sys.argv[1]}: {exc}", file=sys.stderr); raise SystemExit(1)
version = data.get("package", {}).get("version")
if isinstance(version, dict) or not isinstance(version, str) or not version:
    version = data.get("workspace", {}).get("package", {}).get("version")
if not isinstance(version, str) or not version:
    print("no version found", file=sys.stderr); raise SystemExit(1)
print(version)
PYEOF
) || fail "cannot read version from $manifest after the bump"
[ "$after" = "$next" ] || fail "manifest version after the bump is $after, not next $next"

# Stage only the named paths; any other change fails the job.
paths=()
while IFS= read -r line; do
  line=${line#"${line%%[![:space:]]*}"}; line=${line%"${line##*[![:space:]]}"}
  line=${line%/}
  [ -n "$line" ] && paths+=("$line")
done <<<"${BUMP_PATHS:-}"
[ "${#paths[@]}" -gt 0 ] || fail "paths is empty"
git add -- "${paths[@]}"

allowed=${BUMP_ALLOWED:-}
stray=""
while IFS= read -r -d '' line; do
  [ -n "$line" ] || continue
  path=${line:3}
  ok=0
  if [ -n "$allowed" ]; then
    while IFS= read -r pattern; do
      [ -n "$pattern" ] || continue
      if [[ $path =~ $pattern ]]; then ok=1; break; fi
    done <<<"$allowed"
  else
    for p in "${paths[@]}"; do
      if [ "$path" = "$p" ] || [ "${path#"$p"/}" != "$path" ]; then ok=1; break; fi
    done
  fi
  [ "$ok" = 1 ] || stray="$stray$line
"
done < <(git status --porcelain=v1 -z --no-renames)
[ -z "$stray" ] || { printf '::error::the bump changed files outside the allowed paths:\n%s' "$stray" >&2; exit 1; }
[ -n "$(git status --porcelain=v1 --no-renames)" ] || fail "bump command changed nothing"

branch="${BRANCH_PREFIX}$next"
title=${BUMP_TITLE:-"chore(release): bump to $next for post-release development"}
body=${BUMP_BODY:-"v$released is out; main moves to $next for post-release development. Opened by the release workflow."}
export GH_TOKEN="$token"
gh auth setup-git --hostname github.com >/dev/null
rc=0
git ls-remote --exit-code --heads origin "$branch" >/dev/null 2>&1 || rc=$?
case "$rc" in
  0)
    git fetch -q origin "$branch" || fail "cannot fetch existing $branch"
    remote_manifest=$(git show "FETCH_HEAD:$manifest" 2>/dev/null) || fail "existing $branch has no $manifest"
    remote_version=$(printf '%s' "$remote_manifest" | python3 -c '
import sys, tomllib
data = tomllib.loads(sys.stdin.read())
version = data.get("package", {}).get("version")
if isinstance(version, dict) or not isinstance(version, str) or not version:
    version = data.get("workspace", {}).get("package", {}).get("version")
print(version if isinstance(version, str) else "")
') || fail "cannot parse $manifest on existing $branch"
    [ "$remote_version" = "$next" ] || fail "existing $branch carries version $remote_version, not next $next; delete it and re-run"
    echo "$branch already exists at $next; leaving it as is" ;;
  2)
    git -c user.name=github-actions -c user.email=github-actions@github.com checkout -b "$branch"
    git -c user.name=github-actions -c user.email=github-actions@github.com commit -m "$title"
    git push -u origin "$branch"
    ;;
  *) fail "git ls-remote failed ($rc)" ;;
esac
pr=$(gh pr list --head "$branch" --base "$BUMP_BASE" --json number,isCrossRepository \
  --jq 'map(select(.isCrossRepository | not)) | .[0].number // empty')
if [ -z "$pr" ]; then
  pr=$(gh pr create --base "$BUMP_BASE" --head "$branch" --title "$title" --body "$body")
fi
if [ "${AUTO_MERGE:-true}" = true ]; then
  gh pr merge "$pr" --auto --rebase
fi
out next "$next"; out bumped true; out pr "$pr"
echo "bump PR: $pr"
