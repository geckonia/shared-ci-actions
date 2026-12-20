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
  "pr view"*"autoMergeRequest"*)
    [ -n "${FAKE_AUTO_READ_FAIL:-}" ] && exit 1
    printf '%s' "${FAKE_AUTO:-false}" ;;
  "pr view"*"author"*)
    n=$(cat "$GH_COUNT" 2>/dev/null || echo 0); n=$((n + 1))
    printf '%s' "$n" >"$GH_COUNT"
    # A raw identity payload replaces the shaped one: for every
    # read, or only the post-enable recheck (the third read).
    if [ "$n" -ge 3 ] && [ -n "${FAKE_IDENTITY_AFTER:-}" ]; then
      [ "$FAKE_IDENTITY_AFTER" = __FAIL__ ] && exit 1
      printf '%s' "$FAKE_IDENTITY_AFTER"; exit 0
    fi
    if [ -n "${FAKE_IDENTITY:-}" ]; then
      printf '%s' "$FAKE_IDENTITY"; exit 0
    fi
    head_repo=${FAKE_HEAD_REPO:-owner/repo}
    # The third identity read is the post-enable recheck.
    if [ "$n" -ge 3 ] && [ -n "${FAKE_HEAD_REPO_AFTER:-}" ]; then
      head_repo=$FAKE_HEAD_REPO_AFTER
    fi
    printf '{"author":{"login":"%s"},"headRepository":{"nameWithOwner":"%s"},"isCrossRepository":%s,"isDraft":%s,"state":"%s","headRefOid":"%s"}' \
      "${FAKE_PR_AUTHOR:-dependabot[bot]}" \
      "$head_repo" \
      "${FAKE_CROSS:-false}" "${FAKE_DRAFT:-false}" \
      "${FAKE_STATE:-OPEN}" "${FAKE_HEAD:-abc123}" ;;
  "pr view"*"headRefOid"*) printf '%s' "${FAKE_HEAD:-abc123}" ;;
  "api "*"commits"*) printf '[{"author":{"login":"%s"}}]' "${FAKE_AUTHOR:-dependabot[bot]}" ;;
  "pr merge --auto"*)
    if [ -n "${FAKE_ENABLE_FAIL:-}" ]; then exit 1; fi ;;
  "pr merge --disable-auto"*)
    if [ -n "${FAKE_DISABLE_FAIL:-}" ]; then exit 1; fi ;;
  "pr merge"*) ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$tmp/bin/gh"
default_deps='[{"dependencyName":"serde","updateType":"version-update:semver-minor"}]'
run() {
  PATH="$tmp/bin:$PATH" GH_LOG="$tmp/gh.log" GH_COUNT="$tmp/count" \
    MODE="${MODE-enable}" PR_NUMBER=7 \
    DEPS_JSON="${DEPS_JSON-$default_deps}" \
    EXCLUDED_DEPS="${EXCLUDED_DEPS-rmcp}" REPOSITORY_INPUT=owner/repo \
    bash "$here/dependabot-automerge.sh"
}
: >"$tmp/gh.log"; run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "enable"; }
grep -qx 'pr merge --auto --rebase --match-head-commit abc123 7 --repo owner/repo' \
  "$tmp/gh.log" || fail "auto-merge not bound to the checked head"
: >"$tmp/gh.log"
DEPS_JSON='[{"dependencyName":"rmcp","updateType":"version-update:semver-patch"}]' FAKE_AUTO=true \
  run >"$tmp/log" 2>&1 || fail "excluded run"
grep -q 'pr merge --auto' "$tmp/gh.log" && fail "excluded dep auto-merged" || true
grep -qx 'pr merge --disable-auto 7 --repo owner/repo' "$tmp/gh.log" || fail "stale flag not cleared"
# Excluded names match case-insensitively, both ways.
: >"$tmp/gh.log"
DEPS_JSON='[{"dependencyName":"RMCP","updateType":"version-update:semver-patch"}]' \
  FAKE_AUTO=true run >"$tmp/log" 2>&1 || fail "excluded case run"
grep -q 'pr merge --auto' "$tmp/gh.log" && fail "excluded dep case variant auto-merged" || true
: >"$tmp/gh.log"
DEPS_JSON='[{"dependencyName":"rmcp","updateType":"version-update:semver-patch"}]' \
  EXCLUDED_DEPS=RMCP FAKE_AUTO=true run >"$tmp/log" 2>&1 || fail "excluded list case run"
grep -q 'pr merge --auto' "$tmp/gh.log" && fail "excluded list case variant auto-merged" || true
: >"$tmp/gh.log"; FAKE_AUTHOR=human run >"$tmp/log" 2>&1 || fail "human run"
grep -q 'pr merge --auto' "$tmp/gh.log" && fail "human commits auto-merged" || true
# The PR itself must be Dependabot's, same-repository, open,
# and not a draft; anything else stays manual and clears a
# stale flag.
for fake in 'FAKE_PR_AUTHOR=human' 'FAKE_CROSS=true' \
    'FAKE_HEAD_REPO=other/repo' 'FAKE_DRAFT=true' 'FAKE_STATE=CLOSED'; do
  : >"$tmp/gh.log"
  ( export "${fake?}" FAKE_AUTO=true; run ) >"$tmp/log" 2>&1 \
    || { cat "$tmp/log"; fail "identity run $fake"; }
  grep -q 'pr merge --auto' "$tmp/gh.log" \
    && fail "ineligible PR auto-merged: $fake" || true
  grep -qx 'pr merge --disable-auto 7 --repo owner/repo' "$tmp/gh.log" \
    || fail "stale flag not cleared: $fake"
done
: >"$tmp/gh.log"; MODE=revoke FAKE_AUTO=true run >"$tmp/log" 2>&1 || fail "revoke"
grep -qx 'pr merge --disable-auto 7 --repo owner/repo' "$tmp/gh.log" || fail "revoke clears flag"
# Repository names compare case-insensitively on the
# post-enable recheck too.
: >"$tmp/gh.log"; rm -f "$tmp/count"
FAKE_HEAD_REPO=Owner/Repo run >"$tmp/log" 2>&1 \
  || { cat "$tmp/log"; fail "head repo case run"; }
grep -qx 'pr merge --auto --rebase --match-head-commit abc123 7 --repo owner/repo' \
  "$tmp/gh.log" || fail "head repo case variant not auto-merged"
# A head repository that moves under the enable clears the
# flag again and fails the step, like a moved head or author.
: >"$tmp/gh.log"; rm -f "$tmp/count"
if FAKE_HEAD_REPO_AFTER=other/repo FAKE_AUTO=true \
    run >"$tmp/log" 2>&1; then
  fail "head repo moved under the enable accepted"
fi
grep -qx 'pr merge --auto --rebase --match-head-commit abc123 7 --repo owner/repo' \
  "$tmp/gh.log" || fail "enable missing before the recheck"
grep -qx 'pr merge --disable-auto 7 --repo owner/repo' "$tmp/gh.log" \
  || fail "flag not cleared after head repo moved"
grep -q 'identity changed while enabling auto-merge' "$tmp/log" \
  || fail "head repo move not named"
# An identity that cannot be parsed on the post-enable recheck
# clears the flag just enabled before failing: a null head
# repository, a null author or cross flag, a non-JSON body, and
# a failed read are all unparsable the same way.
for payload in \
  '{"author":{"login":"dependabot[bot]"},"headRepository":null,"isCrossRepository":false,"isDraft":false,"state":"OPEN","headRefOid":"abc123"}' \
  '{"author":null,"headRepository":{"nameWithOwner":"owner/repo"},"isCrossRepository":false,"isDraft":false,"state":"OPEN","headRefOid":"abc123"}' \
  '{"author":{"login":"dependabot[bot]"},"headRepository":{"nameWithOwner":"owner/repo"},"isCrossRepository":null,"isDraft":false,"state":"OPEN","headRefOid":"abc123"}' \
  'not-json' '__FAIL__'; do
  : >"$tmp/gh.log"; rm -f "$tmp/count"
  if FAKE_IDENTITY_AFTER="$payload" FAKE_AUTO=true \
      run >"$tmp/log" 2>&1; then
    fail "unparsable post-enable identity accepted: $payload"
  fi
  grep -qx 'pr merge --auto --rebase --match-head-commit abc123 7 --repo owner/repo' \
    "$tmp/gh.log" || fail "enable missing before the recheck: $payload"
  grep -qx 'pr merge --disable-auto 7 --repo owner/repo' "$tmp/gh.log" \
    || fail "flag not cleared on unparsable recheck: $payload"
  grep -q 'flag cleared' "$tmp/log" \
    || fail "recheck parse failure not named cleared: $payload"
done
# The clearing attempt is not gated on reading the flag state
# back: when that read fails, the disable still goes out.
: >"$tmp/gh.log"; rm -f "$tmp/count"
if FAKE_IDENTITY_AFTER='not-json' FAKE_AUTO_READ_FAIL=1 \
    run >"$tmp/log" 2>&1; then
  fail "unparsable post-enable identity accepted (state read down)"
fi
grep -qx 'pr merge --disable-auto 7 --repo owner/repo' "$tmp/gh.log" \
  || fail "disable not attempted when the state read failed"
# An unparsable identity before the enable clears a stale flag
# the same way and never enables.
: >"$tmp/gh.log"; rm -f "$tmp/count"
if FAKE_IDENTITY='not-json' FAKE_AUTO=true run >"$tmp/log" 2>&1; then
  fail "unparsable identity accepted"
fi
grep -q 'pr merge --auto' "$tmp/gh.log" \
  && fail "unparsable identity auto-merged" || true
grep -qx 'pr merge --disable-auto 7 --repo owner/repo' "$tmp/gh.log" \
  || fail "stale flag not cleared on unparsable identity"
# An enable command that fails may still have set the flag:
# the flag is cleared before the step fails.
: >"$tmp/gh.log"; rm -f "$tmp/count"
if FAKE_ENABLE_FAIL=1 FAKE_AUTO=true run >"$tmp/log" 2>&1; then
  fail "failed enable command accepted"
fi
grep -qx 'pr merge --auto --rebase --match-head-commit abc123 7 --repo owner/repo' \
  "$tmp/gh.log" || fail "enable missing before the failure"
grep -qx 'pr merge --disable-auto 7 --repo owner/repo' "$tmp/gh.log" \
  || fail "flag not cleared after the enable command failed"
grep -q 'flag cleared' "$tmp/log" \
  || fail "enable failure not named cleared"
# When that clearing also fails, the step fails naming it.
: >"$tmp/gh.log"; rm -f "$tmp/count"
if FAKE_ENABLE_FAIL=1 FAKE_DISABLE_FAIL=1 FAKE_AUTO=true \
    run >"$tmp/log" 2>&1; then
  fail "failed enable with failed clearing accepted"
fi
grep -qx 'pr merge --disable-auto 7 --repo owner/repo' "$tmp/gh.log" \
  || fail "clearing not attempted after the enable command failed"
grep -q 'could not clear auto-merge flag' "$tmp/log" \
  || fail "failed clearing not named"
echo "dependabot-automerge tests passed"
