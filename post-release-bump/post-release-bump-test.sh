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
  "pr merge"*) ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$tmp/bin/gh"

setup() {
  rm -rf "$tmp/repo" "$tmp/remote.git" "$tmp/gh.log" "$tmp/out"
  git init -q --bare "$tmp/remote.git"
  git init -q -b main "$tmp/repo"
  git -C "$tmp/repo" config user.name Test
  git -C "$tmp/repo" config user.email test@example.invalid
  printf '[package]\nname = "x"\nversion = "1.2.3"\n' >"$tmp/repo/Cargo.toml"
  printf 'lock\n' >"$tmp/repo/Cargo.lock"
  mkdir -p "$tmp/repo/man"; printf 'page 1.2.3\n' >"$tmp/repo/man/x.1"
  git -C "$tmp/repo" add -A; git -C "$tmp/repo" commit -qm base
  git -C "$tmp/repo" remote add origin "$tmp/remote.git"
  git -C "$tmp/repo" push -q origin main
}
run() {
  (cd "$tmp/repo" && PATH="$tmp/bin:$PATH" GH_LOG="$tmp/gh.log" GITHUB_OUTPUT="$tmp/out" \
    BUMP_TOKEN="${TOKEN-github_pat_test}" RELEASED="${RELEASED-1.2.3}" NEXT_INPUT="${NEXT_INPUT-}" \
    BUMP_COMMAND="${BUMP_COMMAND-sed -i.bak \"s/1.2.3/\$NEXT/\" Cargo.toml man/x.1 && rm -f Cargo.toml.bak man/x.1.bak}" \
    MANIFEST=Cargo.toml BUMP_PATHS=$'Cargo.toml\nCargo.lock\nman' BUMP_ALLOWED="${BUMP_ALLOWED-}" \
    BUMP_BASE=main BRANCH_PREFIX=release/bump- BUMP_TITLE='' BUMP_BODY='' AUTO_MERGE="${AUTO_MERGE-true}" \
    WORKING_DIRECTORY=. bash "$here/post-release-bump.sh")
}

setup; run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "happy path"; }
grep -q '^next=1.2.4$' "$tmp/out" || fail "next output"
grep -q '^bumped=true$' "$tmp/out" || fail "bumped output"
git -C "$tmp/remote.git" show-ref --verify -q refs/heads/release/bump-1.2.4 || fail "branch pushed"
grep -q 'pr create --base main --head release/bump-1.2.4' "$tmp/gh.log" || fail "pr create"
grep -q 'pr merge https://example.invalid/pr/7 --auto --rebase' "$tmp/gh.log" || fail "auto-merge"

setup; TOKEN='' run >"$tmp/log" 2>&1 && fail "empty token accepted"; grep -q 'fine-grained PAT' "$tmp/log" || fail "empty token message"
setup; TOKEN=ghs_test run >"$tmp/log" 2>&1 && fail "ghs token accepted"; grep -q 'not a fine-grained PAT' "$tmp/log" || fail "ghs message"
setup; RELEASED=1.2.3-rc.1 run >"$tmp/log" 2>&1 || fail "prerelease skip"; grep -q '^bumped=false$' "$tmp/out" || fail "prerelease output"
setup; RELEASED=1.2.2 run >"$tmp/log" 2>&1 || fail "already bumped skip"; grep -q 'nothing to bump' "$tmp/log" || fail "already bumped message"
setup; # shellcheck disable=SC2016
BUMP_COMMAND='sed -i.bak "s/1.2.3/$NEXT/" Cargo.toml && rm -f Cargo.toml.bak && echo stray > stray.txt' \
  run >"$tmp/log" 2>&1 && fail "stray accepted"; grep -q 'outside the allowed paths' "$tmp/log" || fail "stray message"
setup; # shellcheck disable=SC2016
BUMP_COMMAND='true' run >"$tmp/log" 2>&1 && fail "no-change accepted"; grep -q 'not next 1.2.4' "$tmp/log" || fail "no-change message"
setup; FAKE_PR=9 AUTO_MERGE=false run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "existing PR"; }
grep -q 'pr create' "$tmp/gh.log" && fail "created duplicate PR"; grep -q '^pr=9$' "$tmp/out" || fail "existing PR output"

setup; RELEASED=1.2.4 run >"$tmp/log" 2>&1 && fail "behind manifest skipped"; grep -q 'not past it' "$tmp/log" || fail "behind message"
setup; BUMP_COMMAND='echo "# comment" >> Cargo.toml' run >"$tmp/log" 2>&1 && fail "no-op version accepted"; grep -q 'not next 1.2.4' "$tmp/log" || fail "no-op version message"
setup; NEXT_INPUT=0.0.1 run >"$tmp/log" 2>&1 && fail "downgrade accepted"; grep -q 'not greater' "$tmp/log" || fail "downgrade message"
setup; git -C "$tmp/repo" checkout -qb release/bump-1.2.4; echo stray >"$tmp/repo/stray.txt"; git -C "$tmp/repo" add stray.txt; git -C "$tmp/repo" commit -qm stray; git -C "$tmp/repo" push -q origin release/bump-1.2.4; git -C "$tmp/repo" checkout -q main; git -C "$tmp/repo" branch -qD release/bump-1.2.4
run >"$tmp/log" 2>&1 && fail "stale branch reused"; grep -q 'existing release/bump-1.2.4 carries version 1.2.3' "$tmp/log" || fail "stale branch message"
setup; run >"$tmp/log" 2>&1 || fail "base filter run"; grep -q 'pr list --head release/bump-1.2.4 --base main' "$tmp/gh.log" || fail "pr list base filter"

echo "post-release-bump tests passed"
