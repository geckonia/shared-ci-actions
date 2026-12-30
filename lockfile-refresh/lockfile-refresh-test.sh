#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$tmp/bin"
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
prev=""
for a in "$@"; do
  if [ "$prev" = "--body-file" ]; then cat "$a" >>"$GH_BODY_LOG"; fi
  prev=$a
done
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
if [ -n "${FAKE_CARGO_NESTED_LOCK:-}" ]; then
  mkdir -p member
  printf '[[package]]\nname = "aaa"\nversion = "9.9.9"\n' >member/Cargo.lock
fi
if [ -n "${FAKE_CARGO_ADD_TOML:-}" ]; then
  mkdir -p member
  printf '%s\n' '[package]' 'name = "member"' 'version = "0.1.0"' \
    >member/Cargo.toml
fi
if [ -n "${FAKE_CARGO_TOML_EDIT:-}" ]; then
  printf '%s\n' '[package]' 'name = "fixture"' 'version = "0.2.0"' '' \
    '[dependencies]' 'opensuse-spec-model = "0.5.1"' >Cargo.toml
fi
if [ -n "${FAKE_CARGO_DELETE_TOML:-}" ]; then rm Cargo.toml; fi
if [ -n "${FAKE_CARGO_TYPECHANGE_TOML:-}" ]; then
  rm Cargo.toml; ln -s Cargo.lock Cargo.toml
fi
if [ -n "${FAKE_CARGO_OWN_BUMP:-}" ]; then
  printf '[[package]]\nname = "opensuse-spec-model"\nversion = "0.5.7"\n' >Cargo.lock
elif [ -z "${FAKE_CARGO_NOOP:-}" ]; then
  printf '[[package]]\nname = "aaa"\nversion = "2.0.0"\n' >Cargo.lock
fi
EOF
chmod +x "$tmp/bin/gh" "$tmp/bin/curl" "$tmp/bin/cargo"

setup() {
  local own=${SETUP_OWN:-} diverged=${SETUP_OWN_DIVERGED:-}
  unset SETUP_OWN SETUP_OWN_DIVERGED
  rm -rf "$tmp/repo" "$tmp/remote.git" "$tmp/gh.log" "$tmp/gh-body.log" "$tmp/curl.log" "$tmp/out"
  git init -q --bare "$tmp/remote.git"
  git init -q -b main "$tmp/repo"
  git -C "$tmp/repo" config user.name Test
  git -C "$tmp/repo" config user.email test@example.invalid
  if [ -n "$own" ] || [ -n "$diverged" ]; then
    printf '%s\n' '[package]' 'name = "fixture"' 'version = "0.1.0"' '' \
      '[dependencies]' 'opensuse-spec-model = "0.5.1"' \
      >"$tmp/repo/Cargo.toml"
    if [ -n "$diverged" ]; then
      printf '[[package]]\nname = "opensuse-spec-model"\nversion = "0.5.7"\n' >"$tmp/repo/Cargo.lock"
    else
      printf '[[package]]\nname = "opensuse-spec-model"\nversion = "0.5.1"\n' >"$tmp/repo/Cargo.lock"
    fi
  else
    printf '%s\n' '[package]' 'name = "fixture"' 'version = "0.1.0"' '' \
      '[dependencies]' 'aaa = "1.0.0"' >"$tmp/repo/Cargo.toml"
    printf '[[package]]\nname = "aaa"\nversion = "1.0.0"\n' >"$tmp/repo/Cargo.lock"
  fi
  git -C "$tmp/repo" add -A; git -C "$tmp/repo" commit -qm base
  git -C "$tmp/repo" remote add origin "$tmp/remote.git"
  git -C "$tmp/repo" push -q origin main
}
run() {
  (cd "$tmp/repo" && PATH="$tmp/bin:$PATH" GH_LOG="$tmp/gh.log" GH_BODY_LOG="$tmp/gh-body.log" CURL_LOG="$tmp/curl.log" \
    GITHUB_OUTPUT="$tmp/out" GITHUB_REPOSITORY=owner/repo \
    REFRESH_TOKEN="${TOKEN-github_pat_test}" TOKEN_NAME=BUMP_PAT \
    BASE_INPUT="${BASE_INPUT-}" DEFAULT_BRANCH=main BRANCH="${BRANCH-lockfile-refresh}" \
    TITLE='chore(deps): refresh Cargo.lock' AUTO_MERGE="${AUTO_MERGE-false}" \
    WORKING_DIRECTORY="${WORKING_DIRECTORY-.}" LOCKFILE_REFRESH_RETRY_SLEEP=0 \
    bash "${REFRESH_SCRIPT:-$here/lockfile-refresh.sh}")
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
grep -q 'changes besides a modified root Cargo.lock and own-crate Cargo.toml alignment' "$tmp/log" || fail "reuse refusal message"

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
grep -q 'changes besides a modified root Cargo.lock and own-crate Cargo.toml alignment' "$tmp/log" || fail "stale-local refusal message"


# cargo update bumps an own crate in Cargo.lock alone; the
# refresh aligns the Cargo.toml requirement on the same branch
# and states the alignment in the PR body.
SETUP_OWN=1 setup
FAKE_CARGO_OWN_BUMP=1 run >"$tmp/log" 2>&1 \
  || { cat "$tmp/log"; fail "own-crate bump"; }
grep -q '^changed=true$' "$tmp/out" || fail "own-crate bump output"
grep -qx 'opensuse-spec-model = "0.5.7"' <<<"$(git -C "$tmp/remote.git" show lockfile-refresh:Cargo.toml)" \
  || fail "own-crate requirement not aligned on the branch"
grep -qx 'version = "0.5.7"' <<<"$(git -C "$tmp/remote.git" show lockfile-refresh:Cargo.lock)" \
  || fail "own-crate lock bump missing on the branch"
grep -qF 'Own-crate Cargo.toml requirements are aligned' \
  "$tmp/gh-body.log" || fail "PR body alignment line"
grep -qF 'opensuse-spec-model 0.5.1 -> 0.5.7' "$tmp/gh-body.log" \
  || fail "PR body updated crates"

# A pre-diverged own-crate requirement with a fresh lockfile
# still opens a PR: the Cargo.toml alignment alone is the change.
SETUP_OWN_DIVERGED=1 setup
FAKE_CARGO_NOOP=1 run >"$tmp/log" 2>&1 \
  || { cat "$tmp/log"; fail "toml-only alignment"; }
grep -q '^changed=true$' "$tmp/out" || fail "toml-only output"
grep -q 'pr create' "$tmp/gh.log" || fail "toml-only PR not opened"
grep -qx 'opensuse-spec-model = "0.5.7"' <<<"$(git -C "$tmp/remote.git" show lockfile-refresh:Cargo.toml)" \
  || fail "toml-only requirement not aligned on the branch"
grep -qF 'no Cargo.lock entries changed' "$tmp/gh-body.log" \
  || fail "toml-only PR body line"

# A reused branch carrying Cargo.lock and Cargo.toml changes
# is automation output and reuses; a stray file beside them
# still refuses.
SETUP_OWN=1 setup
git -C "$tmp/repo" checkout -qb lockfile-refresh
printf '[[package]]\nname = "opensuse-spec-model"\nversion = "0.5.5"\n' \
  >"$tmp/repo/Cargo.lock"
printf '%s\n' '[package]' 'name = "fixture"' 'version = "0.1.0"' '' \
  '[dependencies]' 'opensuse-spec-model = "0.5.5"' \
  >"$tmp/repo/Cargo.toml"
git -C "$tmp/repo" add Cargo.lock Cargo.toml
git -C "$tmp/repo" commit -qm old
git -C "$tmp/repo" push -q origin lockfile-refresh
git -C "$tmp/repo" checkout -q main
git -C "$tmp/repo" branch -qD lockfile-refresh
FAKE_PR=9 FAKE_CARGO_OWN_BUMP=1 run >"$tmp/log" 2>&1 \
  || { cat "$tmp/log"; fail "reused lock and toml branch"; }
grep -q 'pr edit 9' "$tmp/gh.log" || fail "reused lock and toml PR"
grep -qx 'opensuse-spec-model = "0.5.7"' <<<"$(git -C "$tmp/remote.git" show lockfile-refresh:Cargo.toml)" \
  || fail "reused branch requirement not realigned"

SETUP_OWN=1 setup
FAKE_CARGO_OWN_BUMP=1 FAKE_CARGO_STRAY=1 run >"$tmp/log" 2>&1 \
  && fail "stray change beside alignment accepted"
grep -q 'unexpected changed files' "$tmp/log" \
  || fail "stray beside alignment message"

# A nested manifest under a directory name holding a space
# aligns and stages by its full path.
SETUP_OWN=1 setup
mkdir -p "$tmp/repo/member dir"
printf '%s\n' '[package]' 'name = "member"' 'version = "0.1.0"' '' \
  '[dependencies]' 'opensuse-spec-model = "0.5.1"' \
  >"$tmp/repo/member dir/Cargo.toml"
git -C "$tmp/repo" add -A
git -C "$tmp/repo" commit -qm member
git -C "$tmp/repo" push -q origin main
FAKE_CARGO_OWN_BUMP=1 run >"$tmp/log" 2>&1 \
  || { cat "$tmp/log"; fail "nested space path"; }
grep -qx 'opensuse-spec-model = "0.5.7"' <<<"$(git -C "$tmp/remote.git" show 'lockfile-refresh:member dir/Cargo.toml')" \
  || fail "nested space path requirement not aligned"

# A missing toml-lock.py sibling fails before cargo update
# moves the lockfile.
setup
mkdir -p "$tmp/actions"
cp -R "$here" "$tmp/actions/lockfile-refresh"
cp -R "$here/../pat-check" "$tmp/actions/pat-check"
cp -R "$here/../lockfile-crates" "$tmp/actions/lockfile-crates"
REFRESH_SCRIPT="$tmp/actions/lockfile-refresh/lockfile-refresh.sh" \
  run >"$tmp/log" 2>&1 && fail "missing toml-lock sibling accepted"
grep -q 'toml-lock.py is missing beside lockfile-refresh' "$tmp/log" \
  || fail "missing toml-lock sibling message"
grep -qx 'version = "1.0.0"' "$tmp/repo/Cargo.lock" \
  || fail "missing sibling still ran cargo update"


# The reused-branch guard allows a modified root Cargo.lock and
# own-crate Cargo.toml alignment only: a nested Cargo.lock, an
# added, deleted, typechanged, or renamed Cargo.toml, a mode
# change, and a maintainer Cargo.toml edit each refuse reuse.
expect_reuse_refused() {
  run >"$tmp/log" 2>&1 && fail "$1 branch reused"
  grep -q 'changes besides a modified root Cargo.lock and own-crate Cargo.toml alignment' \
    "$tmp/log" || fail "$1 refusal message: $(cat "$tmp/log")"
  if [ -f "$tmp/gh.log" ]; then
    grep -q 'pr create' "$tmp/gh.log" && fail "$1 opened a PR" || true
  fi
}
push_refresh_branch() {
  git -C "$tmp/repo" checkout -qb lockfile-refresh
}
finish_refresh_branch() {
  git -C "$tmp/repo" add -A
  git -C "$tmp/repo" commit -qm branch
  git -C "$tmp/repo" push -q origin lockfile-refresh
  git -C "$tmp/repo" checkout -q main
  git -C "$tmp/repo" branch -qD lockfile-refresh
}

setup; push_refresh_branch
mkdir -p "$tmp/repo/member"
printf '[[package]]\nname = "aaa"\nversion = "9.9.9"\n' \
  >"$tmp/repo/member/Cargo.lock"
finish_refresh_branch
expect_reuse_refused "nested lock added"

setup
mkdir -p "$tmp/repo/member"
printf '[[package]]\nname = "aaa"\nversion = "1.0.0"\n' \
  >"$tmp/repo/member/Cargo.lock"
git -C "$tmp/repo" add -A; git -C "$tmp/repo" commit -qm nested
git -C "$tmp/repo" push -q origin main
push_refresh_branch
printf '[[package]]\nname = "aaa"\nversion = "9.9.9"\n' \
  >"$tmp/repo/member/Cargo.lock"
finish_refresh_branch
expect_reuse_refused "nested lock modified"

setup; push_refresh_branch
mkdir -p "$tmp/repo/member"
printf '%s\n' '[package]' 'name = "member"' 'version = "0.1.0"' \
  >"$tmp/repo/member/Cargo.toml"
finish_refresh_branch
expect_reuse_refused "manifest added"

setup; push_refresh_branch
git -C "$tmp/repo" rm -q Cargo.toml
finish_refresh_branch
expect_reuse_refused "manifest deleted"

setup; push_refresh_branch
rm "$tmp/repo/Cargo.toml"
ln -s Cargo.lock "$tmp/repo/Cargo.toml"
finish_refresh_branch
expect_reuse_refused "manifest typechanged"

setup; push_refresh_branch
mkdir -p "$tmp/repo/member"
git -C "$tmp/repo" mv Cargo.toml member/Cargo.toml
finish_refresh_branch
expect_reuse_refused "manifest renamed"

setup; push_refresh_branch
chmod +x "$tmp/repo/Cargo.toml"
finish_refresh_branch
expect_reuse_refused "manifest mode changed"

SETUP_OWN=1 setup; push_refresh_branch
printf '%s\n' '[package]' 'name = "fixture"' 'version = "0.1.0"' '' \
  '[dependencies]' 'opensuse-spec-model = "0.5.5"' \
  >"$tmp/repo/Cargo.toml"
finish_refresh_branch
expect_reuse_refused "maintainer requirement edit"

SETUP_OWN=1 setup; push_refresh_branch
printf '%s\n' '[package]' 'name = "fixture"' 'version = "0.2.0"' '' \
  '[dependencies]' 'opensuse-spec-model = "0.5.1"' \
  >"$tmp/repo/Cargo.toml"
finish_refresh_branch
expect_reuse_refused "maintainer package edit"

# The changed-files guard holds the refresh output to the same
# bound: cargo side effects beside the root lockfile and the
# alignment refuse before any commit or PR.
expect_refresh_refused() {
  grep -q 'unexpected changed files' "$tmp/log" \
    || fail "$1 refusal message: $(cat "$tmp/log")"
  git -C "$tmp/remote.git" show-ref --verify -q refs/heads/lockfile-refresh \
    && fail "$1 pushed the refresh branch" || true
}

SETUP_OWN=1 setup
FAKE_CARGO_OWN_BUMP=1 FAKE_CARGO_NESTED_LOCK=1 run >"$tmp/log" 2>&1 \
  && fail "nested lock change accepted"
expect_refresh_refused "nested lock change"

SETUP_OWN=1 setup
mkdir -p "$tmp/repo/member"
printf '[[package]]\nname = "aaa"\nversion = "1.0.0"\n' \
  >"$tmp/repo/member/Cargo.lock"
git -C "$tmp/repo" add -A; git -C "$tmp/repo" commit -qm nested
git -C "$tmp/repo" push -q origin main
FAKE_CARGO_OWN_BUMP=1 FAKE_CARGO_NESTED_LOCK=1 run >"$tmp/log" 2>&1 \
  && fail "nested lock modification accepted"
expect_refresh_refused "nested lock modification"

SETUP_OWN=1 setup
FAKE_CARGO_OWN_BUMP=1 FAKE_CARGO_ADD_TOML=1 run >"$tmp/log" 2>&1 \
  && fail "added manifest accepted"
expect_refresh_refused "added manifest"

SETUP_OWN=1 setup
FAKE_CARGO_OWN_BUMP=1 FAKE_CARGO_TOML_EDIT=1 run >"$tmp/log" 2>&1 \
  && fail "non-alignment manifest edit accepted"
expect_refresh_refused "non-alignment manifest edit"

setup
FAKE_CARGO_DELETE_TOML=1 run >"$tmp/log" 2>&1 \
  && fail "deleted manifest accepted"
git -C "$tmp/remote.git" show-ref --verify -q refs/heads/lockfile-refresh \
  && fail "deleted manifest pushed the refresh branch" || true

setup
FAKE_CARGO_TYPECHANGE_TOML=1 run >"$tmp/log" 2>&1 \
  && fail "typechanged manifest accepted"
expect_refresh_refused "typechanged manifest"

# A working directory below the checkout root guards and stages
# by paths relative to that directory.
SETUP_OWN=1 setup
mkdir -p "$tmp/repo/sub"
git -C "$tmp/repo" mv Cargo.toml Cargo.lock sub/
git -C "$tmp/repo" commit -qm sub
git -C "$tmp/repo" push -q origin main
WORKING_DIRECTORY=sub FAKE_CARGO_OWN_BUMP=1 run >"$tmp/log" 2>&1 \
  || { cat "$tmp/log"; fail "subdirectory working directory"; }
grep -qx 'opensuse-spec-model = "0.5.7"' \
  <<<"$(git -C "$tmp/remote.git" show lockfile-refresh:sub/Cargo.toml)" \
  || fail "subdirectory requirement not aligned on the branch"


# A reused branch change outside the working directory refuses
# reuse from a subdirectory working directory.
SETUP_OWN=1 setup
mkdir -p "$tmp/repo/sub"
git -C "$tmp/repo" mv Cargo.toml Cargo.lock sub/
git -C "$tmp/repo" commit -qm sub
git -C "$tmp/repo" push -q origin main
push_refresh_branch
echo x >"$tmp/repo/other.txt"
finish_refresh_branch
(WORKING_DIRECTORY=sub; expect_reuse_refused "outside working directory")

# The action pins the retry-sleep test hook empty against an
# inherited job environment hanging or killing the retry path.
grep -qF 'LOCKFILE_REFRESH_RETRY_SLEEP: ""' "$here/action.yml" \
  || fail "action does not pin the retry-sleep hook against inherited job env"

echo "lockfile-refresh tests passed"
