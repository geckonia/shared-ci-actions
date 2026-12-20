#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$tmp/bin"
cat >"$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CURL_LOG"
cat >/dev/null
out=""; prev=""
for a in "$@"; do [ "$prev" = "-o" ] && out=$a; prev=$a; done
case "$*" in
  *"/pulls"*) printf '%s' "${FAKE_PR_CODE:-422}" ;;
  *) printf '{"permissions":{"push":%s}}' "${FAKE_PUSH:-true}" >"$out"; printf '200' ;;
esac
EOF
chmod +x "$tmp/bin/curl"
run() {
  PATH="$tmp/bin:$PATH" CURL_LOG="$tmp/curl.log" PAT_TOKEN="${TOKEN-github_pat_test}" \
    TOKEN_NAME=BUMP_PAT REPOSITORY_INPUT=owner/repo BASE_INPUT=main \
    PAT_CHECK_RETRY_SLEEP=0 bash "$here/pat-check.sh"
}
: >"$tmp/curl.log"; run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "happy"; }
grep -q github_pat "$tmp/curl.log" && fail "token in argv" || true
TOKEN='' run >"$tmp/log" 2>&1 && fail "empty accepted"
grep -q 'secrets.BUMP_PAT is not set' "$tmp/log" || fail "names secret"
FAKE_PUSH=false run >"$tmp/log" 2>&1 && fail "no-push accepted"
FAKE_PR_CODE=403 run >"$tmp/log" 2>&1 && fail "no-pr-write accepted"
# An inherited API override must not redirect the token probe.
: >"$tmp/curl.log"
PAT_CHECK_API=https://example.invalid run >"$tmp/log" 2>&1 \
  && fail "API override accepted"
grep -q 'PAT_CHECK_API' "$tmp/log" || fail "API override unnamed"
[ ! -s "$tmp/curl.log" ] || fail "API override reached curl"
grep -qF 'PAT_CHECK_API: "https://api.github.com"' "$here/action.yml" \
  || fail "action does not pin the API against inherited job env"

# The action pins the retry-sleep test hook empty against an
# inherited job environment hanging or killing the retry path.
grep -qF 'PAT_CHECK_RETRY_SLEEP: ""' "$here/action.yml" \
  || fail "action does not pin the retry-sleep hook against inherited job env"

echo "pat-check tests passed"
