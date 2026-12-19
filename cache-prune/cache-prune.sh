#!/usr/bin/env bash
# Older cache generations are LRU pressure once a newer one for
# the same key prefix exists: keep the newest per prefix, delete
# the rest. A key trailing hash segment is what changes per
# generation; stripping it groups generations together.
set -euo pipefail
fail() { echo "::error::$*" >&2; exit 1; }
repo=${REPOSITORY_INPUT:-${GITHUB_REPOSITORY:-}}
[ -n "$repo" ] || fail "repository is empty"
[[ ${LIMIT:-1000} =~ ^[1-9][0-9]*$ ]] || fail "limit '${LIMIT:-}' is not a positive integer"
gh cache list --repo "$repo" --limit "${LIMIT:-1000}" --json id,key,createdAt |
  jq -r '.[] | [(.key | sub("-[0-9a-fA-F]{6,64}$"; "")), .createdAt, .id] | @tsv' |
  sort -t "$(printf '\t')" -k1,1 -k2,2r |
  awk -F'\t' 'NR == 1 || $1 != prev { prev = $1; next } { print $3 }' |
  while read -r id; do
    echo "Deleting superseded cache id $id"
    gh cache delete "$id" --repo "$repo"
  done
