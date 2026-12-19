#!/usr/bin/env bash
# Publish crates in dependency order. A version already on
# crates.io skips, so a re-run after a partial publish completes
# instead of aborting; only a confirmed 404 publishes, and an
# unknown registry state fails rather than publishing blind.
set -euo pipefail
fail() { echo "::error::$*" >&2; exit 1; }
[ -n "${CARGO_REGISTRY_TOKEN:-}" ] || fail "token is empty"
[[ ${VERSION:-} =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?$ ]] \
  || fail "version '${VERSION:-}' is not a bare X.Y.Z"
[ -n "${CRATES:-}" ] || fail "crates is empty"
api=${CRATES_PUBLISH_API:-https://crates.io/api/v1}
retry_sleep=${CRATES_PUBLISH_RETRY_SLEEP:-10}
cd "${WORKING_DIRECTORY:-.}"
while IFS= read -r crate; do
  crate=${crate#"${crate%%[![:space:]]*}"}; crate=${crate%"${crate##*[![:space:]]}"}
  [ -n "$crate" ] || continue
  case "$crate" in *[!A-Za-z0-9_-]*) fail "crate name '$crate' is invalid" ;; esac
  status=""
  for attempt in 1 2 3; do
    # Existence check against the public API: no credential is
    # sent, the token stays scoped to cargo publish itself.
    status=$(curl -s -o /dev/null -w '%{http_code}' \
      "$api/crates/$crate/$VERSION") || status=000
    case "$status" in 200|404) break ;; esac
    if [ "$attempt" -lt 3 ]; then
      echo "crates.io lookup for $crate $VERSION returned HTTP $status; retrying" >&2
      sleep "$retry_sleep"
    fi
  done
  case "$status" in
    200) echo "$crate $VERSION already on crates.io, skipping" ;;
    404)
      echo "publishing $crate $VERSION"
      # Arguments split on whitespace by design: flags, not paths.
      # shellcheck disable=SC2086
      cargo publish -p "$crate" ${PUBLISH_ARGS:---locked} ;;
    *) fail "crates.io lookup for $crate $VERSION returned HTTP $status after 3 attempts; refusing to publish on unknown state" ;;
  esac
done <<<"$CRATES"
