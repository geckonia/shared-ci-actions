#!/usr/bin/env bash
# Older cache generations are LRU pressure once a newer one for
# the same key prefix exists: keep the newest per prefix, delete
# the rest. A key trailing hash segment is what changes per
# generation; stripping it groups generations together. The
# group also names the ref and cache version: an entry on
# another ref, or under another version, is the newest its own
# jobs can restore and is never superseded by this ref's.
set -euo pipefail
fail() { echo "::error::$*" >&2; exit 1; }
repo=${REPOSITORY_INPUT:-${GITHUB_REPOSITORY:-}}
[ -n "$repo" ] || fail "repository is empty"
limit=${LIMIT:-1000}
[[ $limit =~ ^[1-9][0-9]*$ ]] && [ "${#limit}" -le 9 ] \
  || fail "limit '${LIMIT:-}' is not a positive integer"
list=$(gh cache list --repo "$repo" --limit "$limit" \
  --json id,key,ref,version,createdAt) \
  || fail "cannot list caches of $repo"
# A malformed list deletes nothing: grouping on partial fields
# would merge distinct refs or versions into one group, a
# non-integer id, one outside the canonical decimal form
# gh emits (1.0, 1E2), or one over 15 digits, past the exact
# integer range of a jq number, names no entry to delete, and
# createdAt must be the canonical UTC form gh emits, the form
# the lexical sort below orders chronologically; the
# round-trip through fromdateiso8601 rejects impossible dates
# the shape allows.
printf '%s' "$list" | jq -e '
  type == "array" and all(
    (.id | type == "number" and . > 0 and . == floor
      and (tostring | test("^[1-9][0-9]{0,14}$")))
    and (.key | type == "string" and length > 0)
    and (.ref | type == "string" and length > 0)
    and (.version | type == "string" and length > 0)
    and (.createdAt | type == "string"
      and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")
      and ((try (fromdateiso8601 | strftime("%Y-%m-%dT%H:%M:%SZ"))
        catch "") == .)))' \
  >/dev/null || fail "malformed cache list for $repo"
count=$(printf '%s' "$list" | jq 'length')
if [ "$count" -ge "$limit" ]; then
  echo "::warning::cache list stopped at the limit of $limit entries; older generations beyond it were not grouped"
fi
printf '%s' "$list" |
  jq -r '.[] | [.ref, .version,
    (.key | sub("-[0-9a-fA-F]{6,64}$"; "")), .createdAt, .id] | @tsv' |
  sort -t "$(printf '\t')" -k1,1 -k2,2 -k3,3 -k4,4r |
  awk -F'\t' '
    NR == 1 || $1 != pref || $2 != pversion || $3 != pkey {
      pref = $1; pversion = $2; pkey = $3; next
    }
    { print $5 }' |
  while read -r id; do
    echo "Deleting superseded cache id $id"
    gh cache delete "$id" --repo "$repo"
  done
