#!/usr/bin/env bash
# Dependabot auto-merge policy. Enable: every updated dependency
# is minor/patch, none is excluded, and every commit author is
# dependabot[bot] (a human push vetoes). Anything else leaves
# the PR manual and clears a stale auto-merge flag. Revoke:
# clear the flag when present.
set -euo pipefail
fail() { echo "::error::$*" >&2; exit 1; }
case ${MODE:-} in enable|revoke) ;; *) fail "mode must be enable or revoke" ;; esac
[[ ${PR_NUMBER:-} =~ ^[1-9][0-9]*$ ]] || fail "pr-number '${PR_NUMBER:-}' is not a number"
repo=${REPOSITORY_INPUT:-${GITHUB_REPOSITORY:-}}
[ -n "$repo" ] || fail "repository is empty"
disable_auto() {
  local state
  state=$(gh pr view "$PR_NUMBER" --repo "$repo" --json autoMergeRequest -q '.autoMergeRequest != null') \
    || fail "cannot read auto-merge state of PR #$PR_NUMBER"
  case "$state" in
    true) gh pr merge --disable-auto "$PR_NUMBER" --repo "$repo" ;;
    false) ;;
    *) fail "unexpected auto-merge state '$state' for PR #$PR_NUMBER" ;;
  esac
}
if [ "$MODE" = revoke ]; then
  disable_auto
  exit 0
fi
excluded_json=$(printf '%s\n' "${EXCLUDED_DEPS:-}" \
  | sed -e 's/\r$//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
  | jq -R . | jq -cs 'map(select(length > 0))')
ok=$(printf '%s' "${DEPS_JSON:-}" | jq -r --argjson excluded "$excluded_json" '
  . // [] | if length > 0
    and all(.dependencyName | type == "string" and test("\\S"))
    and all(.updateType == "version-update:semver-minor"
         or .updateType == "version-update:semver-patch")
    and all((.dependencyName | gsub("^\\s+|\\s+$"; "")) as $name | $excluded | index($name) | not)
  then "true" else "false" end' 2>/dev/null || echo false)
if [ "$ok" != true ]; then
  echo "dependency policy does not allow auto-merge; leaving manual"
  disable_auto
  exit 0
fi
before=$(gh pr view "$PR_NUMBER" --repo "$repo" --json headRefOid -q .headRefOid)
authors=$(gh api "repos/$repo/pulls/$PR_NUMBER/commits" --paginate \
  | jq -sr 'add | [.[] | (.author.login // "UNKNOWN")] | unique | join(",")' 2>/dev/null || echo UNKNOWN)
after=$(gh pr view "$PR_NUMBER" --json headRefOid -q .headRefOid --repo "$repo")
if [ "$before" != "$after" ]; then
  echo "HEAD moved during check; clearing any stale flag"
  disable_auto
  exit 0
fi
if [ "$authors" = "dependabot[bot]" ]; then
  gh pr merge --auto --rebase "$PR_NUMBER" --repo "$repo"
else
  safe=$(printf '%s' "$authors" | tr '\r\n' '  ' | cut -c1-200)
  echo "non-Dependabot commits present ($safe); leaving manual"
  disable_auto
fi
