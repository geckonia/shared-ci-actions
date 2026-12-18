#!/usr/bin/env bash
# Tests for debug-rerun.sh with a stub curl recording its argv and
# stdin separately: the token belongs on stdin, never in argv.
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
cat > "$tmp/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CURL_LOG"
cat >> "$CURL_STDIN_LOG"
STUB
chmod +x "$tmp/bin/curl"
export PATH="$tmp/bin:$PATH"
export CURL_LOG="$tmp/curl.log"
export CURL_STDIN_LOG="$tmp/curl-stdin.log"

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

run_case() {
  INPUT_TOKEN=test-token INPUT_REPOSITORY=owner/repo INPUT_RUN_ID=42 \
    INPUT_CONCLUSION="$1" INPUT_RUN_ATTEMPT="$2" \
    INPUT_WORKFLOW_NAME="$3" bash "$script_dir/debug-rerun.sh"
}

# An eligible run posts one re-run request for its run id, with
# the token on stdin and not in argv.
: > "$CURL_LOG"
: > "$CURL_STDIN_LOG"
run_case failure 1 test > /dev/null
grep -q "repos/owner/repo/actions/runs/42/rerun-failed-jobs" "$CURL_LOG" \
  || fail "eligible run did not post: $(cat "$CURL_LOG")"
grep -q "enable_debug_logging" "$CURL_LOG" \
  || fail "debug logging not requested"
if grep -q "test-token" "$CURL_LOG"; then
  fail "token in curl argv"
fi
grep -q "Authorization: Bearer test-token" "$CURL_STDIN_LOG" \
  || fail "token not in curl stdin config"
: > "$CURL_LOG"
run_case timed_out 1 live > /dev/null
[ -s "$CURL_LOG" ] || fail "timed_out run did not post"

# A leading-zero attempt is still attempt 1.
: > "$CURL_LOG"
run_case failure 01 test > /dev/null
[ -s "$CURL_LOG" ] || fail "attempt 01 did not post"

# Guarded runs are no-op successes.
for spec in "success 1 test" "cancelled 1 test" "failure 2 test" \
    "failure 1 debug-rerun"; do
  : > "$CURL_LOG"
  # shellcheck disable=SC2086
  run_case $spec > /dev/null || fail "guarded run failed: $spec"
  [ ! -s "$CURL_LOG" ] || fail "guarded run posted: $spec"
done

# Malformed input exits non-zero and posts nothing.
: > "$CURL_LOG"
if run_case bogus 1 test > /dev/null 2>&1; then
  fail "unknown conclusion accepted"
fi
for spec in \
  "INPUT_TOKEN= INPUT_REPOSITORY=owner/repo INPUT_RUN_ID=42" \
  "INPUT_TOKEN=test-token INPUT_REPOSITORY=owner/repo/extra INPUT_RUN_ID=42" \
  "INPUT_TOKEN=test-token INPUT_REPOSITORY=../.. INPUT_RUN_ID=42" \
  "INPUT_TOKEN=test-token INPUT_REPOSITORY=owner/.. INPUT_RUN_ID=42" \
  "INPUT_TOKEN=test-token INPUT_REPOSITORY=owner/repo INPUT_RUN_ID=0" \
  "INPUT_TOKEN=test-token INPUT_REPOSITORY=owner/repo INPUT_RUN_ID=42 INPUT_SELF_NAME="; do
  # The unquoted expansion splits the NAME=value list for env.
  # shellcheck disable=SC2086
  if env $spec INPUT_CONCLUSION=failure INPUT_RUN_ATTEMPT=1 \
      INPUT_WORKFLOW_NAME=test bash "$script_dir/debug-rerun.sh" \
      > /dev/null 2>&1; then
    fail "malformed input accepted: $spec"
  fi
done
[ ! -s "$CURL_LOG" ] || fail "malformed input posted"

echo "debug-rerun tests passed"
