#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
# Physical path: toml-lock.py refuses symlinked path
# components, and a logical temporary path can carry one.
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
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
if [ -n "${FAKE_CARGO_TOML_EDIT:-}" ]; then
  printf 'description = "edited"\n' >>Cargo.toml
fi
if [ -n "${FAKE_CARGO_NESTED_LOCK:-}" ]; then
  mkdir -p member
  printf '[[package]]\nname = "aaa"\nversion = "9.9.9"\n' >member/Cargo.lock
fi
if [ -n "${FAKE_CARGO_ADD_TOML:-}" ]; then
  mkdir -p member
  printf '%s\n' '[package]' 'name = "member"' 'version = "0.1.0"' >member/Cargo.toml
fi
if [ -n "${FAKE_CARGO_OWN_BUMP:-}" ]; then
  printf '[[package]]\nname = "opensuse-spec-model"\nversion = "0.5.7"\n' >Cargo.lock
elif [ -z "${FAKE_CARGO_NOOP:-}" ]; then
  printf '[[package]]\nname = "aaa"\nversion = "2.0.0"\n' >Cargo.lock
fi
if [ -n "${FAKE_CARGO_CHMOD_TOML:-}" ]; then chmod +x Cargo.toml; fi
if [ -n "${FAKE_CARGO_DELETE_TOML:-}" ]; then rm Cargo.toml; fi
if [ -n "${FAKE_CARGO_DELETE_LOCK:-}" ]; then rm Cargo.lock; fi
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
  (cd "$tmp/repo" && PATH="${EXTRA_PATH:-}$tmp/bin:$PATH" GH_LOG="$tmp/gh.log" GH_BODY_LOG="$tmp/gh-body.log" CURL_LOG="$tmp/curl.log" \
    GITHUB_OUTPUT="$tmp/out" GITHUB_REPOSITORY="${TEST_GITHUB_REPOSITORY-owner/repo}" \
    REFRESH_TOKEN="${TOKEN-github_pat_test}" TOKEN_NAME=BUMP_PAT \
    BASE_INPUT="${BASE_INPUT-}" DEFAULT_BRANCH="${TEST_DEFAULT_BRANCH-main}" BRANCH="${BRANCH-lockfile-refresh}" \
    TITLE='chore(deps): refresh Cargo.lock' AUTO_MERGE="${AUTO_MERGE-false}" \
    WORKING_DIRECTORY="${WORKING_DIRECTORY-.}" LOCKFILE_REFRESH_RETRY_SLEEP=0 \
    bash "${REFRESH_SCRIPT:-$here/lockfile-refresh.sh}")
}

# A refusal before cargo update or branch checkout leaves the
# working tree, HEAD, local branch and tag refs, and remote
# refs unchanged. Remote-tracking refs and git config move during
# fetch and setup, so they stay outside the snapshot. The
# changed-files guard runs after cargo update has moved the
# working tree, so its cases assert no commit and no push.
mode_of() {
  local mode
  mode=$(stat -c '%a' -- "$1" 2>/dev/null) || mode=
  if [[ $mode =~ ^[0-7]+$ ]]; then
    printf '%s' "$mode"; return 0
  fi
  mode=$(stat -f '%Lp' -- "$1" 2>/dev/null) || mode=
  if [[ $mode =~ ^[0-7]+$ ]]; then
    printf '%s' "$mode"; return 0
  fi
  return 1
}
snapshot_tree() {
  git -C "$tmp/repo" symbolic-ref -q HEAD || echo detached
  git -C "$tmp/repo" rev-parse HEAD
  git -C "$tmp/repo" for-each-ref \
    --format='%(refname) %(objectname)' refs/heads refs/tags
  git -C "$tmp/repo" status --porcelain=v1 --no-renames
  git -C "$tmp/remote.git" show-ref || true
  (cd "$tmp/repo" && find . -path ./.git -prune -o -print | sort |
    while IFS= read -r path; do
      mode=$(mode_of "$path") || fail "cannot stat $path"
      if [ -L "$path" ]; then
        printf 'link %s %s -> %s\n' "$path" "$mode" "$(readlink "$path")"
      elif [ -f "$path" ]; then
        printf 'file %s %s ' "$path" "$mode"
        cksum <"$path"
      elif [ -d "$path" ]; then
        printf 'dir %s %s\n' "$path" "$mode"
      else
        printf 'other %s %s\n' "$path" "$mode"
      fi
    done)
}
expect_unchanged() { # label before
  local after
  after=$(snapshot_tree)
  if [ "$after" != "$2" ]; then
    printf 'before:\n%s\nafter:\n%s\n' "$2" "$after" >&2
    fail "$1 refusal changed the checkout or remote"
  fi
}
snapshot_remote_head() {
  git -C "$tmp/remote.git" show-ref || true
  git -C "$tmp/repo" rev-parse HEAD
}
expect_no_commit_or_push() { # label before
  local after
  after=$(snapshot_remote_head)
  if [ "$after" != "$2" ]; then
    printf 'before:\n%s\nafter:\n%s\n' "$2" "$after" >&2
    fail "$1 refusal committed or pushed"
  fi
}

# The snapshot itself sees every change it records, one
# channel at a time, so a refusal making any of them cannot
# pass as unchanged and removing a channel from the helper
# fails here instead of weakening every refusal case below.
expect_snapshot_change() { # label before
  [ "$(snapshot_tree)" != "$2" ] \
    || fail "snapshot misses $1"
}
expect_remote_head_change() { # label before
  [ "$(snapshot_remote_head)" != "$2" ] \
    || fail "remote/head snapshot misses $1"
}
setup
chmod 640 "$tmp/repo/Cargo.toml"; before=$(snapshot_tree)
chmod 600 "$tmp/repo/Cargo.toml"
expect_snapshot_change "a file mode change" "$before"
chmod 644 "$tmp/repo/Cargo.toml"
chmod 750 "$tmp/repo"; before=$(snapshot_tree)
chmod 700 "$tmp/repo"
expect_snapshot_change "a directory mode change" "$before"
chmod 755 "$tmp/repo"
printf 'aaaa\n' >"$tmp/repo/untracked.txt"; before=$(snapshot_tree)
printf 'bbbb\n' >"$tmp/repo/untracked.txt"
expect_snapshot_change "a same-length content change" "$before"
rm "$tmp/repo/untracked.txt"
before=$(snapshot_tree); mkdir "$tmp/repo/empty-dir"
expect_snapshot_change "an empty directory" "$before"
rmdir "$tmp/repo/empty-dir"
ln -s Cargo.toml "$tmp/repo/link"; before=$(snapshot_tree)
rm "$tmp/repo/link"; ln -s Cargo.lock "$tmp/repo/link"
expect_snapshot_change "a symlink target change" "$before"
rm "$tmp/repo/link"
mkdir -p "$tmp/repo/.git/info"
echo fifo >>"$tmp/repo/.git/info/exclude"; before=$(snapshot_tree)
mkfifo "$tmp/repo/fifo"
expect_snapshot_change "a fifo" "$before"
rm "$tmp/repo/fifo"
printf 'description = "edited"\n' >>"$tmp/repo/Cargo.toml"
before=$(snapshot_tree); git -C "$tmp/repo" add Cargo.toml
expect_snapshot_change "an index-only change" "$before"
git -C "$tmp/repo" reset -q --hard HEAD
before=$(snapshot_tree); git -C "$tmp/repo" branch snapshot-branch
expect_snapshot_change "a local branch" "$before"
before=$(snapshot_tree); git -C "$tmp/repo" checkout -q snapshot-branch
expect_snapshot_change "a HEAD branch change" "$before"
git -C "$tmp/repo" checkout -q main
before=$(snapshot_tree); git -C "$tmp/repo" tag v0
expect_snapshot_change "a local tag" "$before"
before=$(snapshot_tree)
git -C "$tmp/remote.git" update-ref refs/heads/remote-only \
  "$(git -C "$tmp/repo" rev-parse HEAD)"
expect_snapshot_change "a remote-only ref" "$before"
git -C "$tmp/repo" checkout -qb snapshot-empty
git -C "$tmp/repo" commit -q --allow-empty -m empty
git -C "$tmp/repo" checkout -q --detach main; before=$(snapshot_tree)
git -C "$tmp/repo" checkout -q --detach snapshot-empty
expect_snapshot_change "a detached HEAD move" "$before"
git -C "$tmp/repo" checkout -q main
before=$(snapshot_tree)
git -C "$tmp/repo" branch -f snapshot-branch snapshot-empty
expect_snapshot_change "a local branch move" "$before"
before=$(snapshot_tree)
git -C "$tmp/repo" tag -f v0 snapshot-empty >/dev/null
expect_snapshot_change "a local tag move" "$before"
before=$(snapshot_remote_head)
git -C "$tmp/remote.git" update-ref refs/heads/remote-head-only \
  "$(git -C "$tmp/repo" rev-parse HEAD)"
expect_remote_head_change "a remote-only ref" "$before"
before=$(snapshot_remote_head)
git -C "$tmp/repo" checkout -q --detach snapshot-empty
expect_remote_head_change "a HEAD move" "$before"
git -C "$tmp/repo" checkout -q main

setup; run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "happy path"; }
grep -q '^changed=true$' "$tmp/out" || fail "changed output"
git -C "$tmp/remote.git" show-ref --verify -q refs/heads/lockfile-refresh || fail "branch pushed"
grep -q 'pr create --base main --head lockfile-refresh' "$tmp/gh.log" || fail "pr create"
grep -q 'aaa 1.0.0 -> 2.0.0' "$tmp/gh.log" && fail "body leaked into gh log args" || true

setup; FAKE_CARGO_NOOP=1 run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "noop"; }
grep -q '^changed=false$' "$tmp/out" || fail "noop output"
grep -q 'pr create' "$tmp/gh.log" && fail "noop opened PR" || true

setup; before=$(snapshot_tree); TOKEN='' run >"$tmp/log" 2>&1 && fail "empty token accepted"
expect_unchanged "empty token" "$before"
grep -q 'secrets.BUMP_PAT is not set' "$tmp/log" || fail "empty token names secret"
setup; before=$(snapshot_tree); TOKEN='ghs_x' run >"$tmp/log" 2>&1 && fail "ghs token accepted"
expect_unchanged "non-PAT token" "$before"
setup; before=$(snapshot_tree); FAKE_PUSH=false run >"$tmp/log" 2>&1 && fail "no-push token accepted"
expect_unchanged "no-push token" "$before"
grep -q 'push permission' "$tmp/log" || fail "no-push message"
setup; before=$(snapshot_tree); FAKE_PR_CODE=403 run >"$tmp/log" 2>&1 && fail "no-pr-write token accepted"
expect_unchanged "no-pull-requests-write token" "$before"
grep -q 'lacks pull-requests:write' "$tmp/log" || fail "no-pr-write message"
setup; before=$(snapshot_remote_head); FAKE_CARGO_STRAY=1 run >"$tmp/log" 2>&1 && fail "stray change accepted"
expect_no_commit_or_push "stray change" "$before"
grep -q 'unexpected changed files' "$tmp/log" || fail "stray message"

# Reused branch with a maintainer commit refuses.
setup
git -C "$tmp/repo" checkout -qb lockfile-refresh
echo x >"$tmp/repo/other.txt"; git -C "$tmp/repo" add other.txt
git -C "$tmp/repo" commit -qm other; git -C "$tmp/repo" push -q origin lockfile-refresh
git -C "$tmp/repo" checkout -q main; git -C "$tmp/repo" branch -qD lockfile-refresh
before=$(snapshot_tree)
run >"$tmp/log" 2>&1 && fail "maintainer branch reused"
expect_unchanged "maintainer branch" "$before"
grep -q 'changes besides Cargo.lock and Cargo.toml' "$tmp/log" || fail "reuse refusal message"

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

setup; before=$(snapshot_tree); BRANCH=main run >"$tmp/log" 2>&1 && fail "branch==base accepted"
expect_unchanged "branch equals base" "$before"
grep -q 'push straight to the base' "$tmp/log" || fail "branch==base message"
grep -q '1.0.0' <<<"$(git -C "$tmp/remote.git" show main:Cargo.lock)" || fail "main was pushed to"
setup; before=$(snapshot_tree); BASE_INPUT='main","head":"evil' run >"$tmp/log" 2>&1 && fail "injected base accepted"
expect_unchanged "injected base" "$before"

setup; before=$(snapshot_tree); AUTO_MERGE=maybe run >"$tmp/log" 2>&1 && fail "invalid auto-merge accepted"
expect_unchanged "invalid auto-merge" "$before"
grep -q 'auto-merge must be true or false' "$tmp/log" || fail "invalid auto-merge message"
setup; before=$(snapshot_tree); BRANCH='bad..branch' run >"$tmp/log" 2>&1 && fail "invalid branch accepted"
expect_unchanged "invalid branch" "$before"
grep -qF "branch 'bad..branch' is not a valid branch name" "$tmp/log" || fail "invalid branch message"
setup; before=$(snapshot_tree); BASE_INPUT='bad..base' run >"$tmp/log" 2>&1 && fail "invalid base accepted"
expect_unchanged "invalid base" "$before"
grep -qF "base 'bad..base' is not a valid branch name" "$tmp/log" || fail "invalid base message"
setup; before=$(snapshot_tree); BRANCH=main BASE_INPUT=other run >"$tmp/log" 2>&1 && fail "branch is default accepted"
expect_unchanged "branch is default" "$before"
grep -q 'is the default branch' "$tmp/log" || fail "branch is default message"
setup; before=$(snapshot_tree); TEST_DEFAULT_BRANCH='' BASE_INPUT='' run >"$tmp/log" 2>&1 && fail "empty base accepted"
expect_unchanged "empty base" "$before"
grep -q 'base is empty' "$tmp/log" || fail "empty base message"
setup; before=$(snapshot_tree); TEST_GITHUB_REPOSITORY='' run >"$tmp/log" 2>&1 && fail "empty repository accepted"
expect_unchanged "empty repository" "$before"
grep -q 'GITHUB_REPOSITORY is empty' "$tmp/log" || fail "empty repository message"
setup; before=$(snapshot_tree); WORKING_DIRECTORY="$tmp" run >"$tmp/log" 2>&1 && fail "non-git working directory accepted"
expect_unchanged "non-git working directory" "$before"
grep -q 'working-directory is not a git checkout' "$tmp/log" || fail "non-git working directory message"
[ ! -e "$tmp/Cargo.lock" ] || fail "non-git working directory still ran cargo update"

# An unreachable origin refuses before branch checkout.
setup
git -C "$tmp/repo" remote set-url origin "$tmp/no-such-remote.git"
before=$(snapshot_tree)
run >"$tmp/log" 2>&1 && fail "unreachable origin accepted"
expect_unchanged "unreachable origin" "$before"
grep -q 'git ls-remote failed' "$tmp/log" \
  || fail "unreachable origin message: $(cat "$tmp/log")"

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
before=$(snapshot_tree)
run >"$tmp/log" 2>&1 && fail "stale local branch hid maintainer commit"
expect_unchanged "stale local branch" "$before"
grep -q 'changes besides Cargo.lock and Cargo.toml' "$tmp/log" || fail "stale-local refusal message"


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
before=$(snapshot_remote_head)
FAKE_CARGO_OWN_BUMP=1 FAKE_CARGO_STRAY=1 run >"$tmp/log" 2>&1 \
  && fail "stray change beside alignment accepted"
expect_no_commit_or_push "stray beside alignment" "$before"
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

# A reused branch carrying only a valid alignment in a
# spaced member path, with the lockfile unchanged, reuses:
# the reuse loop reads the NUL-delimited path and looks the
# manifest up with git show on both sides.
setup
mkdir -p "$tmp/repo/member dir"
printf '%s\n' '[package]' 'name = "member"' 'version = "0.1.0"' '' \
  '[dependencies]' 'geectl = "0.5.1"' \
  >"$tmp/repo/member dir/Cargo.toml"
printf '[[package]]\nname = "geectl"\nversion = "0.5.7"\n' \
  >>"$tmp/repo/Cargo.lock"
git -C "$tmp/repo" add -A
git -C "$tmp/repo" commit -qm member
git -C "$tmp/repo" push -q origin main
git -C "$tmp/repo" checkout -qb lockfile-refresh
printf '%s\n' '[package]' 'name = "member"' 'version = "0.1.0"' '' \
  '[dependencies]' 'geectl = "0.5.7"' \
  >"$tmp/repo/member dir/Cargo.toml"
git -C "$tmp/repo" add -A
git -C "$tmp/repo" commit -qm member-alignment-only
git -C "$tmp/repo" push -q origin lockfile-refresh
git -C "$tmp/repo" checkout -q main
git -C "$tmp/repo" branch -qD lockfile-refresh
FAKE_PR=9 FAKE_CARGO_NOOP=1 run >"$tmp/log" 2>&1 \
  || { cat "$tmp/log"; fail "reuse member alignment only"; }
grep -q 'pr edit 9' "$tmp/gh.log" \
  || fail "reuse member alignment PR not refreshed"
grep -qx 'geectl = "0.5.7"' \
  <<<"$(git -C "$tmp/remote.git" show 'lockfile-refresh:member dir/Cargo.toml')" \
  || fail "reuse member alignment not on the branch"
git -C "$tmp/remote.git" diff --quiet main lockfile-refresh -- Cargo.lock \
  || fail "reuse member alignment changed the lockfile"

# A missing toml-lock.py sibling fails before cargo update
# moves the lockfile.
setup
mkdir -p "$tmp/actions"
cp -R "$here" "$tmp/actions/lockfile-refresh"
cp -R "$here/../pat-check" "$tmp/actions/pat-check"
cp -R "$here/../lockfile-crates" "$tmp/actions/lockfile-crates"
before=$(snapshot_tree)
REFRESH_SCRIPT="$tmp/actions/lockfile-refresh/lockfile-refresh.sh" \
  run >"$tmp/log" 2>&1 && fail "missing toml-lock sibling accepted"
expect_unchanged "missing toml-lock sibling" "$before"
grep -q 'toml-lock.py is missing beside lockfile-refresh' "$tmp/log" \
  || fail "missing toml-lock sibling message"
grep -qx 'version = "1.0.0"' "$tmp/repo/Cargo.lock" \
  || fail "missing sibling still ran cargo update"

# The action pins the retry-sleep test hook empty against an
# inherited job environment hanging or killing the retry path.
grep -qF 'LOCKFILE_REFRESH_RETRY_SLEEP: ""' "$here/action.yml" \
  || fail "action does not pin the retry-sleep hook against inherited job env"

# A maintainer commit touching only Cargo.toml on the
# automation branch refuses reuse and stays on the remote: the
# branch is not reset or force-pushed over.
SETUP_OWN=1 setup
git -C "$tmp/repo" checkout -qb lockfile-refresh
printf 'description = "maintainer"\n' >>"$tmp/repo/Cargo.toml"
git -C "$tmp/repo" add Cargo.toml
git -C "$tmp/repo" commit -qm maintainer
git -C "$tmp/repo" push -q origin lockfile-refresh
git -C "$tmp/repo" checkout -q main
git -C "$tmp/repo" branch -qD lockfile-refresh
before=$(snapshot_tree)
run >"$tmp/log" 2>&1 && fail "maintainer toml branch reused"
expect_unchanged "maintainer toml branch" "$before"
grep -q 'changes besides Cargo.lock and Cargo.toml' "$tmp/log" \
  || fail "maintainer toml reuse message: $(cat "$tmp/log")"
grep -q 'description = "maintainer"' \
  <<<"$(git -C "$tmp/remote.git" show lockfile-refresh:Cargo.toml)" \
  || fail "maintainer toml commit was reset or pushed over"

# A reused branch aligning a requirement to a version the
# branch lockfile does not carry refuses reuse.
SETUP_OWN=1 setup
git -C "$tmp/repo" checkout -qb lockfile-refresh
printf '[[package]]\nname = "opensuse-spec-model"\nversion = "0.5.5"\n' \
  >"$tmp/repo/Cargo.lock"
printf '%s\n' '[package]' 'name = "fixture"' 'version = "0.1.0"' '' \
  '[dependencies]' 'opensuse-spec-model = "0.5.6"' \
  >"$tmp/repo/Cargo.toml"
git -C "$tmp/repo" add Cargo.lock Cargo.toml
git -C "$tmp/repo" commit -qm wrong-alignment
git -C "$tmp/repo" push -q origin lockfile-refresh
git -C "$tmp/repo" checkout -q main
git -C "$tmp/repo" branch -qD lockfile-refresh
before=$(snapshot_tree)
run >"$tmp/log" 2>&1 && fail "wrong-alignment branch reused"
expect_unchanged "wrong-alignment branch" "$before"
grep -q 'changes besides Cargo.lock and Cargo.toml' "$tmp/log" \
  || fail "wrong-alignment reuse message: $(cat "$tmp/log")"

# A reused branch carrying an added, deleted, or typechanged
# Cargo.toml, a nested Cargo.lock, or a deleted root Cargo.lock
# refuses reuse: automation only modifies the root lockfile and
# aligns existing manifests.
reuse_refuses() {
  local before
  before=$(snapshot_tree)
  run >"$tmp/log" 2>&1 && fail "$1 branch reused"
  grep -q 'changes besides Cargo.lock and Cargo.toml' "$tmp/log" \
    || fail "$1 reuse message: $(cat "$tmp/log")"
  expect_unchanged "$1" "$before"
}
push_reuse_branch() {
  git -C "$tmp/repo" add -A
  git -C "$tmp/repo" commit -qm "$1"
  git -C "$tmp/repo" push -q origin lockfile-refresh
  git -C "$tmp/repo" checkout -q main
  git -C "$tmp/repo" branch -qD lockfile-refresh
}

setup
git -C "$tmp/repo" checkout -qb lockfile-refresh
mkdir -p "$tmp/repo/member"
printf '%s\n' '[package]' 'name = "member"' 'version = "0.1.0"' \
  >"$tmp/repo/member/Cargo.toml"
push_reuse_branch added-toml
reuse_refuses "added Cargo.toml"

setup
git -C "$tmp/repo" checkout -qb lockfile-refresh
git -C "$tmp/repo" rm -q Cargo.toml
push_reuse_branch deleted-toml
reuse_refuses "deleted Cargo.toml"

setup
git -C "$tmp/repo" checkout -qb lockfile-refresh
rm "$tmp/repo/Cargo.toml"
ln -s Cargo.lock "$tmp/repo/Cargo.toml"
push_reuse_branch typechanged-toml
reuse_refuses "typechanged Cargo.toml"

setup
mkdir -p "$tmp/repo/member"
printf '[[package]]\nname = "aaa"\nversion = "1.0.0"\n' \
  >"$tmp/repo/member/Cargo.lock"
git -C "$tmp/repo" add -A; git -C "$tmp/repo" commit -qm nested-lock
git -C "$tmp/repo" push -q origin main
git -C "$tmp/repo" checkout -qb lockfile-refresh
printf '[[package]]\nname = "aaa"\nversion = "2.0.0"\n' \
  >"$tmp/repo/member/Cargo.lock"
push_reuse_branch nested-lock-change
reuse_refuses "nested Cargo.lock"

setup
git -C "$tmp/repo" checkout -qb lockfile-refresh
git -C "$tmp/repo" rm -q Cargo.lock
push_reuse_branch deleted-lock
reuse_refuses "deleted Cargo.lock"


# A dirty checkout refuses before cargo update, leaving the
# dirty content and the lockfile as they were.
setup
printf 'description = "dirty"\n' >>"$tmp/repo/Cargo.toml"
before=$(snapshot_tree)
run >"$tmp/log" 2>&1 && fail "dirty checkout accepted"
expect_unchanged "dirty checkout" "$before"
grep -q 'checkout is dirty before the refresh' "$tmp/log" \
  || fail "dirty checkout message: $(cat "$tmp/log")"

# An absent Cargo.lock on the checked-out main branch refuses
# before cargo update can create it.
setup
git -C "$tmp/repo" rm -q Cargo.lock
git -C "$tmp/repo" commit -qm missing-lock
git -C "$tmp/repo" push -q origin main
before=$(snapshot_tree)
run >"$tmp/log" 2>&1 && fail "missing Cargo.lock accepted"
expect_unchanged "missing Cargo.lock" "$before"
grep -q 'no Cargo.lock in the working directory' "$tmp/log" \
  || fail "missing Cargo.lock message: $(cat "$tmp/log")"
[ ! -e "$tmp/repo/Cargo.lock" ] && [ ! -L "$tmp/repo/Cargo.lock" ] \
  || fail "missing Cargo.lock refusal created the lockfile"

# A Cargo.lock directory is not a regular file and refuses
# the same way, leaving the directory in place.
setup
git -C "$tmp/repo" rm -q Cargo.lock
mkdir -p "$tmp/repo/Cargo.lock"
printf 'placeholder\n' >"$tmp/repo/Cargo.lock/placeholder"
git -C "$tmp/repo" add -A
git -C "$tmp/repo" commit -qm lockfile-directory
git -C "$tmp/repo" push -q origin main
before=$(snapshot_tree)
run >"$tmp/log" 2>&1 && fail "Cargo.lock directory accepted"
expect_unchanged "Cargo.lock directory" "$before"
grep -q 'no Cargo.lock in the working directory' "$tmp/log" \
  || fail "Cargo.lock directory message: $(cat "$tmp/log")"
[ -d "$tmp/repo/Cargo.lock" ] \
  || fail "Cargo.lock directory refusal removed the directory"

# A root Cargo.lock symlink targeting a regular file
# refuses before cargo update runs through the link.
setup
printf '[[package]]\nname = "aaa"\nversion = "1.0.0"\n' \
  >"$tmp/repo/lock-target"
rm "$tmp/repo/Cargo.lock"
ln -s lock-target "$tmp/repo/Cargo.lock"
git -C "$tmp/repo" add -A
git -C "$tmp/repo" commit -qm symlinked-lock
git -C "$tmp/repo" push -q origin main
before=$(snapshot_tree)
run >"$tmp/log" 2>&1 && fail "symlinked Cargo.lock accepted"
expect_unchanged "symlinked Cargo.lock" "$before"
grep -q 'Cargo.lock is a symlink' "$tmp/log" \
  || fail "symlinked Cargo.lock message: $(cat "$tmp/log")"
grep -qx 'version = "1.0.0"' "$tmp/repo/lock-target" \
  || fail "symlinked Cargo.lock still ran cargo update"

# Dangling and directory-target Cargo.lock symlinks give
# the same diagnostic, not a missing lockfile: the symlink
# check runs before the regular-file check they would
# otherwise fail.
for lock_link_target in no-such-target .; do
  setup
  rm "$tmp/repo/Cargo.lock"
  ln -s "$lock_link_target" "$tmp/repo/Cargo.lock"
  git -C "$tmp/repo" add -A
  git -C "$tmp/repo" commit -qm symlinked-lock
  git -C "$tmp/repo" push -q origin main
  before=$(snapshot_tree)
  run >"$tmp/log" 2>&1 \
    && fail "Cargo.lock symlink to $lock_link_target accepted"
  expect_unchanged "Cargo.lock symlink" "$before"
  grep -q 'Cargo.lock is a symlink' "$tmp/log" \
    || fail "Cargo.lock symlink to $lock_link_target message: $(cat "$tmp/log")"
  if [ "$lock_link_target" = no-such-target ]; then
    [ ! -e "$tmp/repo/no-such-target" ] \
      && [ ! -L "$tmp/repo/no-such-target" ] \
      || fail "dangling Cargo.lock symlink target was created"
  fi
done

# An automation branch with unrelated history refuses reuse
# instead of resetting over it.
setup
git -C "$tmp/repo" checkout -q --orphan lockfile-refresh
git -C "$tmp/repo" rm -q -rf .
git -C "$tmp/repo" commit -q --allow-empty -m unrelated
git -C "$tmp/repo" push -q origin lockfile-refresh
git -C "$tmp/repo" checkout -q main
git -C "$tmp/repo" branch -qD lockfile-refresh
before=$(snapshot_tree)
run >"$tmp/log" 2>&1 && fail "unrelated-history branch reused"
expect_unchanged "unrelated-history branch" "$before"
grep -q 'shares no history' "$tmp/log" \
  || fail "unrelated-history message: $(cat "$tmp/log")"

setup
git -C "$tmp/repo" checkout -qb lockfile-refresh
chmod +x "$tmp/repo/Cargo.toml"
push_reuse_branch mode-changed-toml
reuse_refuses "mode-changed Cargo.toml"

setup; before=$(snapshot_remote_head); FAKE_CARGO_CHMOD_TOML=1 run >"$tmp/log" 2>&1 \
  && fail "mode-changed manifest accepted"
expect_no_commit_or_push "mode-changed manifest" "$before"
grep -q 'unexpected changed files' "$tmp/log" \
  || fail "mode-changed manifest message: $(cat "$tmp/log")"

# A cargo update side effect editing Cargo.toml beyond the
# own-crate alignment refuses instead of entering the PR, as
# do a nested Cargo.lock and an added manifest. A deleted
# manifest or lockfile refuses in the alignment rewrite.
SETUP_OWN=1 setup
before=$(snapshot_remote_head)
FAKE_CARGO_OWN_BUMP=1 FAKE_CARGO_TOML_EDIT=1 run >"$tmp/log" 2>&1 \
  && fail "cargo toml side effect accepted"
expect_no_commit_or_push "cargo toml side effect" "$before"
grep -q 'unexpected changed files' "$tmp/log" \
  || fail "cargo toml side effect message: $(cat "$tmp/log")"
git -C "$tmp/remote.git" show-ref --verify -q refs/heads/lockfile-refresh \
  && fail "cargo toml side effect pushed a branch" || true

setup; before=$(snapshot_remote_head); FAKE_CARGO_NESTED_LOCK=1 run >"$tmp/log" 2>&1 \
  && fail "nested lock change accepted"
expect_no_commit_or_push "nested lock change" "$before"
grep -q 'unexpected changed files' "$tmp/log" \
  || fail "nested lock change message: $(cat "$tmp/log")"

setup; before=$(snapshot_remote_head); FAKE_CARGO_ADD_TOML=1 run >"$tmp/log" 2>&1 \
  && fail "added manifest accepted"
expect_no_commit_or_push "added manifest" "$before"
grep -q 'unexpected changed files' "$tmp/log" \
  || fail "added manifest message: $(cat "$tmp/log")"

setup; before=$(snapshot_remote_head); FAKE_CARGO_DELETE_TOML=1 run >"$tmp/log" 2>&1 \
  && fail "deleted manifest accepted"
expect_no_commit_or_push "deleted manifest" "$before"
grep -q 'no Cargo.toml in .' "$tmp/log" \
  || fail "deleted manifest message: $(cat "$tmp/log")"
setup; before=$(snapshot_remote_head); FAKE_CARGO_DELETE_LOCK=1 run >"$tmp/log" 2>&1 \
  && fail "deleted lockfile accepted"
expect_no_commit_or_push "deleted lockfile" "$before"
grep -q 'Cargo.lock is missing' "$tmp/log" \
  || fail "deleted lockfile message: $(cat "$tmp/log")"

# A symlinked manifest refuses the alignment rewrite after
# cargo update: the link and its target stay untouched and
# nothing is committed or pushed.
SETUP_OWN=1 setup
mv "$tmp/repo/Cargo.toml" "$tmp/repo/manifest-target.toml"
ln -s manifest-target.toml "$tmp/repo/Cargo.toml"
git -C "$tmp/repo" add -A
git -C "$tmp/repo" commit -qm symlinked-manifest
git -C "$tmp/repo" push -q origin main
before=$(snapshot_remote_head)
FAKE_CARGO_OWN_BUMP=1 run >"$tmp/log" 2>&1 \
  && fail "symlinked manifest accepted"
expect_no_commit_or_push "symlinked manifest" "$before"
grep -q 'Cargo.toml is a symlinked manifest' "$tmp/log" \
  || fail "symlinked manifest message: $(cat "$tmp/log")"
[ -L "$tmp/repo/Cargo.toml" ] \
  || fail "symlinked manifest link replaced"
grep -qx 'opensuse-spec-model = "0.5.1"' \
  "$tmp/repo/manifest-target.toml" \
  || fail "symlinked manifest target rewritten"

# No Python 3.11 or newer interpreter refuses before cargo
# update moves the lockfile, naming the requirement.
mkdir -p "$tmp/old-python"
for old_python in python3 python; do
  printf '%s\n' '#!/usr/bin/env bash' 'exit 1' \
    >"$tmp/old-python/$old_python"
  chmod +x "$tmp/old-python/$old_python"
done
setup
before=$(snapshot_tree)
EXTRA_PATH="$tmp/old-python:" run >"$tmp/log" 2>&1 \
  && fail "old python accepted"
expect_unchanged "old python" "$before"
grep -q 'needs Python 3.11 or newer as python3 or python on PATH' \
  "$tmp/log" \
  || fail "old python message: $(cat "$tmp/log")"
grep -qx 'version = "1.0.0"' "$tmp/repo/Cargo.lock" \
  || fail "old python still ran cargo update"

# A too-old python3 falls back to a python meeting the
# minimum instead of refusing. The linked interpreter is
# whichever host python3 or python first meets the minimum:
# linking host python3 unprobed links a too-old python3
# even when host python qualifies, and both then fail.
mkdir -p "$tmp/python-fallback"
printf '%s\n' '#!/usr/bin/env bash' 'exit 1' \
  >"$tmp/python-fallback/python3"
chmod +x "$tmp/python-fallback/python3"
host_python=""
for candidate in python3 python; do
  candidate_path=$(type -P "$candidate" || true)
  [ -n "$candidate_path" ] || continue
  case $candidate_path in
    /*) ;;
    */*) candidate_path=$PWD/$candidate_path ;;
  esac
  if "$candidate_path" \
      -c 'import sys; sys.exit(sys.version_info < (3, 11))' \
      >/dev/null 2>&1; then
    host_python=$candidate_path
    break
  fi
done
[ -n "$host_python" ] \
  || fail "no host python3 or python meets Python 3.11"
ln -s "$host_python" "$tmp/python-fallback/python"
setup
EXTRA_PATH="$tmp/python-fallback:" run >"$tmp/log" 2>&1 \
  || { cat "$tmp/log"; fail "python fallback"; }
grep -q '^changed=true$' "$tmp/out" || fail "python fallback output"


# A working directory below the checkout root refreshes its
# own root Cargo.lock and manifests by their root-relative
# paths.
SETUP_OWN=1 setup
mkdir -p "$tmp/repo/sub"
git -C "$tmp/repo" mv Cargo.toml Cargo.lock sub/
git -C "$tmp/repo" commit -qm subdir
git -C "$tmp/repo" push -q origin main
WORKING_DIRECTORY=sub FAKE_CARGO_OWN_BUMP=1 run >"$tmp/log" 2>&1 \
  || { cat "$tmp/log"; fail "subdir working directory"; }
grep -qx 'opensuse-spec-model = "0.5.7"' \
  <<<"$(git -C "$tmp/remote.git" show lockfile-refresh:sub/Cargo.toml)" \
  || fail "subdir requirement not aligned on the branch"
grep -qx 'version = "0.5.7"' \
  <<<"$(git -C "$tmp/remote.git" show lockfile-refresh:sub/Cargo.lock)" \
  || fail "subdir lock bump missing on the branch"


echo "lockfile-refresh tests passed"
