#!/usr/bin/env bash
# Verify a fine-grained PAT: push permission from the repos API,
# pull-requests write probed with a head that cannot be a branch
# (`~` is invalid in a ref name, so validation can never pass and
# the probe can never create a PR). Authorized answers 422;
# refused answers 403. Transient failures retry. Nothing secret
# is printed, and the token travels in a curl config on stdin,
# never in argv.
set -euo pipefail
fail() { echo "::error::$*" >&2; exit 1; }
token=${PAT_TOKEN:-}
token_name=${TOKEN_NAME:-LOCKFILE_REFRESH_PAT}
case "$token" in
  github_pat_*) ;;
  "") fail "secrets.$token_name is not set. Create a fine-grained PAT with contents:write and pull-requests:write and store it as $token_name." ;;
  *) fail "secrets.$token_name is not a fine-grained PAT (github_pat_)" ;;
esac
[[ $token =~ ^[A-Za-z0-9_.-]+$ ]] || fail "secrets.$token_name holds characters a PAT cannot contain"
repository=${REPOSITORY_INPUT:-${GITHUB_REPOSITORY:-}}
[ -n "$repository" ] || fail "repository is empty; cannot verify the token"
[[ $repository =~ ^[A-Za-z0-9_-][A-Za-z0-9_.-]*/\.?[A-Za-z0-9_-][A-Za-z0-9_.-]*$ ]] || fail "repository '$repository' is not owner/name"
base=${BASE_INPUT:-${DEFAULT_BRANCH:-}}
[ -n "$base" ] || fail "base is empty; cannot verify pull-requests write"
git check-ref-format "refs/heads/$base" 2>/dev/null || fail "base '$base' is not a valid branch name"
api=${PAT_CHECK_API:-https://api.github.com}
# The token probe goes to the GitHub API only: an inherited
# override would send the PAT to another host and could answer
# the scope probes itself.
[ "$api" = "https://api.github.com" ] \
  || fail "PAT_CHECK_API is not https://api.github.com"
retry_sleep=${PAT_CHECK_RETRY_SLEEP:-10}
resp_file=$(mktemp); trap 'rm -f "$resp_file"' EXIT
probe() { # url [data] -> sets code, body in $resp_file
  local url=$1 data=${2:-}
  if [ -n "$data" ]; then
    code=$(printf 'header = "Authorization: Bearer %s"\n' "$token" \
      | curl -s --connect-timeout 10 --max-time 30 -K - -o "$resp_file" -w '%{http_code}' -X POST "$url" \
      -H "Accept: application/vnd.github+json" -d "$data" 2>/dev/null) || code=000
  else
    code=$(printf 'header = "Authorization: Bearer %s"\n' "$token" \
      | curl -s --connect-timeout 10 --max-time 30 -K - -o "$resp_file" -w '%{http_code}' "$url" \
      -H "Accept: application/vnd.github+json" 2>/dev/null) || code=000
  fi
}
push_ok=""
for attempt in 1 2 3; do
  probe "$api/repos/$repository"
  case "$code" in
    200)
      if [ "$(jq -r '.permissions.push' "$resp_file" 2>/dev/null)" = "true" ]; then push_ok=1; break; fi
      fail "secrets.$token_name does not authenticate with push permission on $repository. Check the PAT is alive, scoped to this repo, and carries contents:write." ;;
    401) fail "secrets.$token_name does not authenticate on $repository. Check the PAT is alive." ;;
    403) fail "secrets.$token_name is refused on $repository (403). Check the PAT is alive and scoped to this repo." ;;
    000|429|500|502|503|504)
      if [ "$attempt" -lt 3 ]; then echo "token liveness attempt $attempt got HTTP $code; retrying..." >&2; sleep "$retry_sleep"; fi ;;
    *) fail "token liveness probe got unexpected HTTP $code from the API." ;;
  esac
done
[ -n "$push_ok" ] || fail "could not verify secrets.$token_name after 3 attempts; the API may be unreachable."
pr_write_ok=""
for attempt in 1 2 3; do
  probe "$api/repos/$repository/pulls" \
    "$(jq -cn --arg base "$base" '{head:"__pat-check-scope-probe~__",base:$base,title:"scope probe"}')"
  case "$code" in
    422) pr_write_ok=1; break ;;
    403) fail "secrets.$token_name lacks pull-requests:write on $repository. PR creation was refused (403). Add pull-requests:write to the PAT." ;;
    401) fail "secrets.$token_name does not authenticate on $repository. Check the PAT is alive." ;;
    000|429|500|502|503|504)
      if [ "$attempt" -lt 3 ]; then echo "PR-scope probe attempt $attempt got HTTP $code; retrying..." >&2; sleep "$retry_sleep"; fi ;;
    *) fail "PR-scope probe got unexpected HTTP $code from the API." ;;
  esac
done
[ -n "$pr_write_ok" ] || fail "could not verify pull-requests:write for secrets.$token_name after 3 attempts; the API may be unreachable."
echo "secrets.$token_name verified for $repository"
