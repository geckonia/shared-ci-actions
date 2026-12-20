#!/usr/bin/env bash
# Dependabot auto-merge policy. Enable: the PR is Dependabot's
# own, same-repository, open, and not a draft, every updated
# dependency is minor/patch, none is excluded, and every commit
# author is dependabot[bot] (a human push vetoes). Anything
# else leaves the PR manual and clears a stale auto-merge
# flag. Revoke: clear the flag when present.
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
# The PR identity, read whole: fetch-metadata describes the
# dependencies, but only the PR itself says whose it is, where
# its head lives, and whether it can merge at all. An
# unreadable identity fails; a definite ineligible one leaves
# the PR manual.
read_identity() {
  local json fields
  json=$(gh pr view "$PR_NUMBER" --repo "$repo" \
    --json author,headRepository,isCrossRepository,isDraft,state,headRefOid) \
    || fail "cannot read PR #$PR_NUMBER"
  fields=$(printf '%s' "$json" | jq -r '
    [(.author.login // ""), (.headRepository.nameWithOwner // ""),
     (.isCrossRepository | tostring), (.isDraft | tostring),
     (.state // ""), (.headRefOid // "")] | @tsv' 2>/dev/null) \
    || fail "cannot parse PR #$PR_NUMBER identity"
  IFS="$(printf '\t')" read -r pr_author head_repo cross draft state head_oid \
    <<<"$fields"
  case "$cross" in true|false) ;; *) fail "cannot parse PR #$PR_NUMBER identity" ;; esac
  case "$draft" in true|false) ;; *) fail "cannot parse PR #$PR_NUMBER identity" ;; esac
  [ -n "$pr_author" ] && [ -n "$state" ] && [ -n "$head_oid" ] \
    || fail "cannot parse PR #$PR_NUMBER identity"
}
head_in_repo() {
  # Repository names compare case-insensitively, as GitHub
  # resolves them.
  local repo_lc head_lc
  repo_lc=$(printf '%s' "$repo" | tr '[:upper:]' '[:lower:]')
  head_lc=$(printf '%s' "$head_repo" | tr '[:upper:]' '[:lower:]')
  [ "$head_lc" = "$repo_lc" ]
}
identity_reason() {
  if [ "$pr_author" != "dependabot[bot]" ]; then
    echo "PR author is not dependabot[bot]"
  elif [ "$cross" != false ] || ! head_in_repo; then
    echo "PR head is not in $repo"
  elif [ "$state" != OPEN ]; then
    echo "PR is not open"
  elif [ "$draft" != false ]; then
    echo "PR is a draft"
  fi
}
read_identity
reason=$(identity_reason)
if [ -n "$reason" ]; then
  echo "$reason; leaving manual"
  disable_auto
  exit 0
fi
before=$head_oid
excluded_json=$(printf '%s\n' "${EXCLUDED_DEPS:-}" \
  | sed -e 's/\r$//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
  | jq -R . | jq -cs 'map(select(length > 0) | ascii_downcase)')
ok=$(printf '%s' "${DEPS_JSON:-}" | jq -r --argjson excluded "$excluded_json" '
  . // [] | if length > 0
    and all(.dependencyName | type == "string" and test("\\S"))
    and all(.updateType == "version-update:semver-minor"
         or .updateType == "version-update:semver-patch")
    and all((.dependencyName | gsub("^\\s+|\\s+$"; "") | ascii_downcase) as $name
      | $excluded | index($name) | not)
  then "true" else "false" end' 2>/dev/null || echo false)
if [ "$ok" != true ]; then
  echo "dependency policy does not allow auto-merge; leaving manual"
  disable_auto
  exit 0
fi
authors=$(gh api "repos/$repo/pulls/$PR_NUMBER/commits" --paginate \
  | jq -sr 'add | [.[] | (.author.login // "UNKNOWN")] | unique | join(",")' 2>/dev/null || echo UNKNOWN)
read_identity
after=$head_oid
if [ "$before" != "$after" ]; then
  echo "HEAD moved during check; clearing any stale flag"
  disable_auto
  exit 0
fi
reason=$(identity_reason)
if [ -n "$reason" ]; then
  echo "$reason; leaving manual"
  disable_auto
  exit 0
fi
if [ "$authors" = "dependabot[bot]" ]; then
  # Bind the enable to the checked head, then re-read the
  # identity: a head or author that moved under the enable
  # clears the flag again and fails the step.
  gh pr merge --auto --rebase --match-head-commit "$after" \
    "$PR_NUMBER" --repo "$repo"
  read_identity
  if [ "$head_oid" != "$after" ] \
      || [ "$pr_author" != "dependabot[bot]" ] \
      || [ "$cross" != false ] || ! head_in_repo \
      || [ "$draft" != false ] \
      || { [ "$state" != OPEN ] && [ "$state" != MERGED ]; }; then
    disable_auto
    fail "PR #$PR_NUMBER identity changed while enabling auto-merge; flag cleared"
  fi
else
  safe=$(printf '%s' "$authors" | tr '\r\n' '  ' | cut -c1-200)
  echo "non-Dependabot commits present ($safe); leaving manual"
  disable_auto
fi
