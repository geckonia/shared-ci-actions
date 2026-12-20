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
  "pr view"*"autoMergeRequest"*) printf '%s' "${FAKE_AUTO:-false}" ;;
  "pr view"*"author"*)
    printf '{"author":{"login":"%s"},"headRepository":{"nameWithOwner":"%s"},"isCrossRepository":%s,"isDraft":%s,"state":"%s","headRefOid":"%s"}' \
      "${FAKE_PR_AUTHOR:-dependabot[bot]}" \
      "${FAKE_HEAD_REPO:-owner/repo}" \
      "${FAKE_CROSS:-false}" "${FAKE_DRAFT:-false}" \
      "${FAKE_STATE:-OPEN}" "${FAKE_HEAD:-abc123}" ;;
  "pr view"*"headRefOid"*) printf '%s' "${FAKE_HEAD:-abc123}" ;;
  "api "*"commits"*) printf '[{"author":{"login":"%s"}}]' "${FAKE_AUTHOR:-dependabot[bot]}" ;;
  "pr merge"*) ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$tmp/bin/gh"
default_deps='[{"dependencyName":"serde","updateType":"version-update:semver-minor"}]'
run() {
  PATH="$tmp/bin:$PATH" GH_LOG="$tmp/gh.log" MODE="${MODE-enable}" PR_NUMBER=7 \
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
echo "dependabot-automerge tests passed"
