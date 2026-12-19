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
  "pr view"*"headRefOid"*) printf 'abc123' ;;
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
    EXCLUDED_DEPS=rmcp REPOSITORY_INPUT=owner/repo \
    bash "$here/dependabot-automerge.sh"
}
: >"$tmp/gh.log"; run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "enable"; }
grep -qx 'pr merge --auto --rebase 7 --repo owner/repo' "$tmp/gh.log" || fail "auto-merge enabled"
: >"$tmp/gh.log"
DEPS_JSON='[{"dependencyName":"rmcp","updateType":"version-update:semver-patch"}]' FAKE_AUTO=true \
  run >"$tmp/log" 2>&1 || fail "excluded run"
grep -q 'pr merge --auto' "$tmp/gh.log" && fail "excluded dep auto-merged" || true
grep -qx 'pr merge --disable-auto 7 --repo owner/repo' "$tmp/gh.log" || fail "stale flag not cleared"
: >"$tmp/gh.log"; FAKE_AUTHOR=human run >"$tmp/log" 2>&1 || fail "human run"
grep -q 'pr merge --auto' "$tmp/gh.log" && fail "human commits auto-merged" || true
: >"$tmp/gh.log"; MODE=revoke FAKE_AUTO=true run >"$tmp/log" 2>&1 || fail "revoke"
grep -qx 'pr merge --disable-auto 7 --repo owner/repo' "$tmp/gh.log" || fail "revoke clears flag"
echo "dependabot-automerge tests passed"
