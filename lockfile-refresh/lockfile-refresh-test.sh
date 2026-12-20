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
  "auth setup-git"*) ;;
  "pr list"*) printf '%s' "${FAKE_PR:-}" ;;
  "pr create"*) echo "https://example.invalid/pr/7" ;;
  "pr edit"*) ;;
  "pr merge"*) ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
EOF
cat >"$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CURL_LOG"
out=""; prev=""
for a in "$@"; do
  [ "$prev" = "-o" ] && out=$a
  prev=$a
done
case "$*" in
  *"/pulls"*) printf '%s' "${FAKE_PR_CODE:-422}" ;;
  *) printf '{"permissions":{"push":%s}}' "${FAKE_PUSH:-true}" >"$out"
     printf '%s' "${FAKE_REPO_CODE:-200}" ;;
esac
EOF
cat >"$tmp/bin/cargo" <<'EOF'
#!/usr/bin/env bash
[ "$1" = update ] || { echo "unexpected cargo call: $*" >&2; exit 1; }
if [ -n "${FAKE_CARGO_STRAY:-}" ]; then echo stray >stray.txt; fi
if [ -z "${FAKE_CARGO_NOOP:-}" ]; then
  printf '[[package]]\nname = "aaa"\nversion = "2.0.0"\n' >Cargo.lock
fi
EOF
chmod +x "$tmp/bin/gh" "$tmp/bin/curl" "$tmp/bin/cargo"

setup() {
  rm -rf "$tmp/repo" "$tmp/remote.git" "$tmp/gh.log" "$tmp/curl.log" "$tmp/out"
  git init -q --bare "$tmp/remote.git"
  git init -q -b main "$tmp/repo"
  git -C "$tmp/repo" config user.name Test
  git -C "$tmp/repo" config user.email test@example.invalid
  printf '[[package]]\nname = "aaa"\nversion = "1.0.0"\n' >"$tmp/repo/Cargo.lock"
  git -C "$tmp/repo" add -A; git -C "$tmp/repo" commit -qm base
  git -C "$tmp/repo" remote add origin "$tmp/remote.git"
  git -C "$tmp/repo" push -q origin main
}
run() {
  (cd "$tmp/repo" && PATH="$tmp/bin:$PATH" GH_LOG="$tmp/gh.log" CURL_LOG="$tmp/curl.log" \
    GITHUB_OUTPUT="$tmp/out" GITHUB_REPOSITORY=owner/repo \
    REFRESH_TOKEN="${TOKEN-github_pat_test}" TOKEN_NAME=BUMP_PAT \
    BASE_INPUT="${BASE_INPUT-}" DEFAULT_BRANCH=main BRANCH="${BRANCH-lockfile-refresh}" \
    TITLE='chore(deps): refresh Cargo.lock' AUTO_MERGE="${AUTO_MERGE-false}" \
    WORKING_DIRECTORY=. LOCKFILE_REFRESH_RETRY_SLEEP=0 \
    bash "$here/lockfile-refresh.sh")
}

setup; run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "happy path"; }
grep -q '^changed=true$' "$tmp/out" || fail "changed output"
git -C "$tmp/remote.git" show-ref --verify -q refs/heads/lockfile-refresh || fail "branch pushed"
grep -q 'pr create --base main --head lockfile-refresh' "$tmp/gh.log" || fail "pr create"
grep -q 'aaa 1.0.0 -> 2.0.0' "$tmp/gh.log" && fail "body leaked into gh log args" || true

setup; FAKE_CARGO_NOOP=1 run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "noop"; }
grep -q '^changed=false$' "$tmp/out" || fail "noop output"
grep -q 'pr create' "$tmp/gh.log" && fail "noop opened PR" || true

setup; TOKEN='' run >"$tmp/log" 2>&1 && fail "empty token accepted"
grep -q 'secrets.BUMP_PAT is not set' "$tmp/log" || fail "empty token names secret"
setup; TOKEN='ghs_x' run >"$tmp/log" 2>&1 && fail "ghs token accepted"
setup; FAKE_PUSH=false run >"$tmp/log" 2>&1 && fail "no-push token accepted"
grep -q 'push permission' "$tmp/log" || fail "no-push message"
setup; FAKE_PR_CODE=403 run >"$tmp/log" 2>&1 && fail "no-pr-write token accepted"
grep -q 'lacks pull-requests:write' "$tmp/log" || fail "no-pr-write message"
setup; FAKE_CARGO_STRAY=1 run >"$tmp/log" 2>&1 && fail "stray change accepted"
grep -q 'unexpected changed files' "$tmp/log" || fail "stray message"

# Reused branch with a maintainer commit refuses.
setup
git -C "$tmp/repo" checkout -qb lockfile-refresh
echo x >"$tmp/repo/other.txt"; git -C "$tmp/repo" add other.txt
git -C "$tmp/repo" commit -qm other; git -C "$tmp/repo" push -q origin lockfile-refresh
git -C "$tmp/repo" checkout -q main; git -C "$tmp/repo" branch -qD lockfile-refresh
run >"$tmp/log" 2>&1 && fail "maintainer branch reused"
grep -q 'non-lockfile changes' "$tmp/log" || fail "reuse refusal message"

# Reused lockfile-only branch + existing PR: body refreshed, no create.
setup
git -C "$tmp/repo" checkout -qb lockfile-refresh
printf '[[package]]\nname = "aaa"\nversion = "1.5.0"\n' >"$tmp/repo/Cargo.lock"
git -C "$tmp/repo" add Cargo.lock; git -C "$tmp/repo" commit -qm old
git -C "$tmp/repo" push -q origin lockfile-refresh
git -C "$tmp/repo" checkout -q main; git -C "$tmp/repo" branch -qD lockfile-refresh
FAKE_PR=9 run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "reuse path"; }
grep -q 'pr edit 9' "$tmp/gh.log" || fail "existing PR body not refreshed"
grep -q 'pr create' "$tmp/gh.log" && fail "created duplicate PR" || true
grep -q '^pr=9$' "$tmp/out" || fail "reuse pr output"

grep -q 'github_pat' "$tmp/curl.log" && fail "token in curl argv" || true

setup; BRANCH=main run >"$tmp/log" 2>&1 && fail "branch==base accepted"
grep -q 'push straight to the base' "$tmp/log" || fail "branch==base message"
grep -q '1.0.0' <<<"$(git -C "$tmp/remote.git" show main:Cargo.lock)" || fail "main was pushed to"
setup; BASE_INPUT='main","head":"evil' run >"$tmp/log" 2>&1 && fail "injected base accepted"

# A stale local refresh branch must not hide a maintainer commit
# on the remote branch from the reuse guard.
setup
git -C "$tmp/repo" checkout -qb lockfile-refresh
printf '[[package]]\nname = "aaa"\nversion = "1.5.0"\n' >"$tmp/repo/Cargo.lock"
git -C "$tmp/repo" add Cargo.lock; git -C "$tmp/repo" commit -qm old
git -C "$tmp/repo" push -q origin lockfile-refresh
echo x >"$tmp/repo/other.txt"; git -C "$tmp/repo" add other.txt
git -C "$tmp/repo" commit -qm other; git -C "$tmp/repo" push -q origin lockfile-refresh
git -C "$tmp/repo" reset -q --hard HEAD~1
git -C "$tmp/repo" checkout -q main
run >"$tmp/log" 2>&1 && fail "stale local branch hid maintainer commit"
grep -q 'non-lockfile changes' "$tmp/log" || fail "stale-local refusal message"


# The action pins the retry-sleep test hook empty against an
# inherited job environment hanging or killing the retry path.
grep -qF 'LOCKFILE_REFRESH_RETRY_SLEEP: ""' "$here/action.yml" \
  || fail "action does not pin the retry-sleep hook against inherited job env"

echo "lockfile-refresh tests passed"
