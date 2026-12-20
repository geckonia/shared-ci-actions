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
    || return 1
  case "$state" in
    true) gh pr merge --disable-auto "$PR_NUMBER" --repo "$repo" ;;
    false) ;;
    *) return 1 ;;
  esac
}
# Clearing is not gated on reading the flag state back: when
# that read fails, the disable still goes out directly.
clear_flag() {
  disable_auto || gh pr merge --disable-auto "$PR_NUMBER" \
    --repo "$repo" >/dev/null 2>&1
}
clear_or_fail() {
  clear_flag || fail "cannot clear auto-merge flag of PR #$PR_NUMBER"
}
# A failure after the flag may be set clears it before failing.
fail_cleared() {
  if clear_flag; then
    fail "$1; flag cleared"
  else
    fail "$1; could not clear auto-merge flag"
  fi
}
if [ "$MODE" = revoke ]; then
  clear_or_fail
  exit 0
fi
# The PR identity, read whole: fetch-metadata describes the
# dependencies, but only the PR itself says whose it is, where
# its head lives, and whether it can merge at all. An identity
# that cannot be read or parsed returns non-zero with the
# reason in identity_error, so the caller clears any flag
# before failing; a definite ineligible one leaves the PR
# manual. Every field is validated present and typed in jq:
# a null head repository or author is unparsable, never an
# empty field shifting the rest.
read_identity() {
  local json fields
  json=$(gh pr view "$PR_NUMBER" --repo "$repo" \
    --json author,headRepository,isCrossRepository,isDraft,state,headRefOid) \
    || { identity_error="cannot read PR #$PR_NUMBER"; return 1; }
  fields=$(printf '%s' "$json" | jq -er '
    select((.author.login | type == "string" and length > 0)
      and (.headRepository.nameWithOwner
        | type == "string" and length > 0)
      and (.isCrossRepository | type == "boolean")
      and (.isDraft | type == "boolean")
      and (.state | type == "string" and length > 0)
      and (.headRefOid | type == "string" and length > 0))
    | [.author.login, .headRepository.nameWithOwner,
       (.isCrossRepository | tostring), (.isDraft | tostring),
       .state, .headRefOid] | @tsv' 2>/dev/null) \
    || { identity_error="cannot parse PR #$PR_NUMBER identity"; return 1; }
  IFS="$(printf '\t')" read -r pr_author head_repo cross draft state head_oid \
    <<<"$fields"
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
read_identity || fail_cleared "$identity_error"
reason=$(identity_reason)
if [ -n "$reason" ]; then
  echo "$reason; leaving manual"
  clear_or_fail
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
  clear_or_fail
  exit 0
fi
authors=$(gh api "repos/$repo/pulls/$PR_NUMBER/commits" --paginate \
  | jq -sr 'add | [.[] | (.author.login // "UNKNOWN")] | unique | join(",")' 2>/dev/null || echo UNKNOWN)
read_identity || fail_cleared "$identity_error"
after=$head_oid
if [ "$before" != "$after" ]; then
  echo "HEAD moved during check; clearing any stale flag"
  clear_or_fail
  exit 0
fi
reason=$(identity_reason)
if [ -n "$reason" ]; then
  echo "$reason; leaving manual"
  clear_or_fail
  exit 0
fi
if [ "$authors" = "dependabot[bot]" ]; then
  # Bind the enable to the checked head, then re-read the
  # identity: a head or author that moved under the enable
  # clears the flag again and fails the step. A failed enable
  # command may still have set the flag, so it clears the
  # same way before failing.
  gh pr merge --auto --rebase --match-head-commit "$after" \
    "$PR_NUMBER" --repo "$repo" \
    || fail_cleared "cannot enable auto-merge for PR #$PR_NUMBER"
  read_identity || fail_cleared "$identity_error"
  if [ "$head_oid" != "$after" ] \
      || [ "$pr_author" != "dependabot[bot]" ] \
      || [ "$cross" != false ] || ! head_in_repo \
      || [ "$draft" != false ] \
      || { [ "$state" != OPEN ] && [ "$state" != MERGED ]; }; then
    fail_cleared \
      "PR #$PR_NUMBER identity changed while enabling auto-merge"
  fi
else
  safe=$(printf '%s' "$authors" | tr '\r\n' '  ' | cut -c1-200)
  echo "non-Dependabot commits present ($safe); leaving manual"
  clear_or_fail
fi
