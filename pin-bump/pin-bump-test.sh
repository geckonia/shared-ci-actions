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
  "api repos/up/stream/tags"*) printf 'v1.0.0\nv1.2.0\nv1.10.0\n' ;;
  "api repos/up/stream/git/refs/tags/"*) printf '{"object":{"sha":"0123456789abcdef0123456789abcdef01234567","type":"commit"}}' ;;
  "pr list"*) printf '%s' "${FAKE_PR:-}" ;;
  "pr create"*) echo "https://example.invalid/pr/7" ;;
  "pr edit"*) ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
EOF
cat >"$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
out=""; prev=""
for a in "$@"; do [ "$prev" = "-o" ] && out=$a; prev=$a; done
case "$*" in
  *"/pulls"*) printf '422' ;;
  *) printf '{"permissions":{"push":true}}' >"$out"; printf '200' ;;
esac
EOF
chmod +x "$tmp/bin/gh" "$tmp/bin/curl"
setup() {
  rm -rf "$tmp/repo" "$tmp/remote.git" "$tmp/gh.log" "$tmp/out"
  git init -q --bare "$tmp/remote.git"
  git init -q -b main "$tmp/repo"
  git -C "$tmp/repo" config user.name Test
  git -C "$tmp/repo" config user.email test@example.invalid
  printf 'ARG TAG=v1.0.0\n' >"$tmp/repo/Dockerfile"
  git -C "$tmp/repo" add -A; git -C "$tmp/repo" commit -qm base
  git -C "$tmp/repo" remote add origin "$tmp/remote.git"
  git -C "$tmp/repo" push -q origin main
}
run() {
  (cd "$tmp/repo" && PATH="$tmp/bin:$PATH" GH_LOG="$tmp/gh.log" GITHUB_OUTPUT="$tmp/out" \
    GITHUB_REPOSITORY=owner/repo PIN_TOKEN=github_pat_test TOKEN_NAME=BUMP_PAT \
    UPSTREAM=up/stream TAG_PATTERN='^v[0-9]+\.[0-9]+\.[0-9]+$' \
    CURRENT_COMMAND="grep -o 'v[0-9.]*' Dockerfile" \
    UPDATE_COMMAND="${UPDATE_COMMAND:-sed -i.bak \"s/\$CURRENT/\$LATEST/\" Dockerfile && rm -f Dockerfile.bak}" \
    PIN_PATHS="${PIN_PATHS:-Dockerfile}" BRANCH=pin-bump BASE_INPUT='' DEFAULT_BRANCH=main \
    TITLE='chore(deps): bump pin to {latest}' BODY='' AUTO_MERGE=false \
    WORKING_DIRECTORY=. PIN_BUMP_RETRY_SLEEP=0 PAT_CHECK_RETRY_SLEEP=0 \
    bash "$here/pin-bump.sh")
}
setup; run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "happy"; }
grep -qx 'latest=v1.10.0' "$tmp/out" || fail "latest by version sort"
grep -qx 'changed=true' "$tmp/out" || fail "changed"
grep -qx 'ARG TAG=v1.10.0' <<<"$(git -C "$tmp/remote.git" show pin-bump:Dockerfile)" || fail "pin updated"
grep -q 'pr create --base main --head pin-bump' "$tmp/gh.log" || fail "pr create"
setup
printf 'ARG TAG=v1.10.0\n' >"$tmp/repo/Dockerfile"
git -C "$tmp/repo" commit -qam current; git -C "$tmp/repo" push -q origin main
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "current"; }
grep -qx 'changed=false' "$tmp/out" || fail "current noop"
# A paths entry naming a directory with a trailing slash
# stages and allows the files under it, as post-release-bump
# paths do.
setup
mkdir -p "$tmp/repo/sub"
printf 'ARG TAG=v1.0.0\n' >"$tmp/repo/sub/Dockerfile"
git -C "$tmp/repo" add -A; git -C "$tmp/repo" commit -qm sub
git -C "$tmp/repo" push -q origin main
# shellcheck disable=SC2016 # $CURRENT/$LATEST expand in the update command
PIN_PATHS='sub/' \
  UPDATE_COMMAND='sed -i.bak "s/$CURRENT/$LATEST/" sub/Dockerfile && rm -f sub/Dockerfile.bak' \
  run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "trailing slash paths"; }
grep -qx 'changed=true' "$tmp/out" || fail "trailing slash changed"
grep -qx 'ARG TAG=v1.10.0' <<<"$(git -C "$tmp/remote.git" show pin-bump:sub/Dockerfile)" \
  || fail "trailing slash pin updated"

# The action pins the retry-sleep test hook empty against an
# inherited job environment hanging or killing the retry path.
grep -qF 'PIN_BUMP_RETRY_SLEEP: ""' "$here/action.yml" \
  || fail "action does not pin the retry-sleep hook against inherited job env"

echo "pin-bump tests passed"
