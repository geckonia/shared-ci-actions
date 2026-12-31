#!/usr/bin/env bash
# Publish crates in dependency order. A version already on
# crates.io skips, so a re-run after a partial publish completes
# instead of aborting; only a confirmed 404 publishes, and an
# unknown registry state fails rather than publishing blind.
set -euo pipefail
fail() { echo "::error::$*" >&2; exit 1; }
[ -n "${CARGO_REGISTRY_TOKEN:-}" ] || fail "token is empty"
[[ ${VERSION:-} =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-((0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)(\.(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*))?$ ]] \
  || fail "version '${VERSION:-}' is not a bare X.Y.Z or X.Y.Z-prerelease"
[ -n "${CRATES:-}" ] || fail "crates is empty"
api=${CRATES_PUBLISH_API:-https://crates.io/api/v1}
# The existence check decides publish or skip: an inherited
# override could answer it itself and skip or force a publish.
[ "$api" = "https://crates.io/api/v1" ] \
  || fail "CRATES_PUBLISH_API is not https://crates.io/api/v1"
retry_sleep=${CRATES_PUBLISH_RETRY_SLEEP:-10}
resp_file=$(mktemp)
trap 'rm -f "$resp_file"' EXIT
cd "${WORKING_DIRECTORY:-.}"
# The version input must match every named crate's manifest
# version: the registry check and the publish must name the
# same version.
manifest_versions=$(cargo metadata --no-deps --locked --format-version 1 | python3 -c '
import json, sys
for pkg in json.load(sys.stdin)["packages"]:
    print(pkg["name"], pkg["version"])
') || fail "cannot read crate versions from cargo metadata"
seen=" "
to_publish=""
# The license preflight runs `cargo package --list` for the
# crate about to publish, so it must see the packaging flags
# publish will see: --allow-dirty on a dirty tree, --locked
# only when publish-args carries it. Flags cargo package
# shares with publish carry over; publish-only flags
# (--dry-run, --token) stay out. Package-selection flags
# (-p/--package, --workspace, --exclude) refuse: selection
# belongs to the crates input, and a selector here could
# publish a crate the preflight never checked. An unknown
# flag refuses: guessing its preflight form could list a
# different package than publish ships. Parsed on first
# need, so a re-run with nothing left to publish never
# judges publish-args it will not use.
package_args=()
package_args_parsed=""
parse_package_args() {
  [ -n "$package_args_parsed" ] && return 0
  package_args_parsed=1
  set -f
  # shellcheck disable=SC2086
  set -- ${PUBLISH_ARGS---locked}
  set +f
  while [ $# -gt 0 ]; do
    arg=$1; shift
    case "$arg" in
      --allow-dirty|--no-verify|--all-features|\
      --no-default-features|--locked|--offline|--frozen|\
      --keep-going|--quiet|--verbose)
        package_args+=("$arg") ;;
      --index|--registry|--color|--config|--features|\
      --jobs|--target|--target-dir|--manifest-path|\
      -F|-j|-m|-Z)
        [ $# -gt 0 ] || fail "publish-args flag '$arg' needs a value"
        package_args+=("$arg" "$1"); shift ;;
      --index=*|--registry=*|--color=*|--config=*|\
      --features=*|--jobs=*|--target=*|--target-dir=*|\
      --manifest-path=*|-F?*|-j?*|-m?*|-Z?*)
        package_args+=("$arg") ;;
      -[vqn]*)
        case "$arg" in *[!vqn-]*) fail "publish-args flag '$arg' is not a known cargo publish flag" ;; esac
        case "$arg" in *v*) package_args+=(-v) ;; esac
        case "$arg" in *q*) package_args+=(-q) ;; esac ;;
      --dry-run|--token=*)
        ;;
      --token)
        [ $# -gt 0 ] || fail "publish-args flag '$arg' needs a value"
        shift ;;
      -p*|--package|--package=*|--workspace|--workspace=*|\
      --exclude|--exclude=*)
        fail "publish-args flag '$arg' selects packages; package selection belongs to the crates input" ;;
      *)
        fail "publish-args flag '$arg' is not a known cargo publish flag; refusing to guess its license-preflight form" ;;
    esac
  done
}
while IFS= read -r crate; do
  crate=${crate#"${crate%%[![:space:]]*}"}; crate=${crate%"${crate##*[![:space:]]}"}
  [ -n "$crate" ] || continue
  [[ $crate =~ ^[A-Za-z][A-Za-z0-9_-]{0,63}$ ]] || fail "crate name '$crate' is invalid"
  case "$seen" in *" $crate "*) fail "crate '$crate' is repeated" ;; esac
  seen="$seen$crate "
  manifest_version=$(printf '%s\n' "$manifest_versions" | awk -v c="$crate" '$1 == c { print $2 }')
  [ -n "$manifest_version" ] || fail "crate '$crate' is not a workspace package"
  [ "$manifest_version" = "$VERSION" ] \
    || fail "crate '$crate' manifest version $manifest_version is not version $VERSION"
  status=""
  for attempt in 1 2 3; do
    # Existence check against the public API: no credential is
    # sent, the token stays scoped to cargo publish itself.
    status=$(curl -s --connect-timeout 10 --max-time 30 \
      -A "geckonia-shared-ci-actions (crates-publish)" \
      -o "$resp_file" -w '%{http_code}' \
      "$api/crates/$crate/$VERSION") || status=000
    case "$status" in 200|404) break ;; esac
    if [ "$attempt" -lt 3 ]; then
      echo "crates.io lookup for $crate $VERSION returned HTTP $status; retrying" >&2
      sleep "$retry_sleep"
    fi
  done
  case "$status" in
    200)
      yanked=$(jq -r '.version.yanked' "$resp_file" 2>/dev/null) \
        || fail "crates.io response for $crate $VERSION is unreadable; refusing to publish on unknown state"
      case "$yanked" in
        true) fail "$crate $VERSION is yanked on crates.io; dependents cannot resolve it" ;;
        false) ;;
        *) fail "crates.io response for $crate $VERSION has no yanked flag; refusing to publish on unknown state" ;;
      esac
      echo "$crate $VERSION already on crates.io, skipping" ;;
    404)
      # The published .crate must carry the license text: a
      # workspace-root LICENSE does not reach member crates.
      parse_package_args
      package_files=$(cargo package --list -p "$crate" \
        ${package_args[@]+"${package_args[@]}"}) \
        || fail "cannot list package files for crate '$crate'"
      grep -qiE '^((UN)?LICEN[CS]E|COPYING)([-._].*)?$|^LICENSES/.+' <<<"$package_files" \
        || fail "crate '$crate' package ships no license file; add LICENSE to the crate root"
      to_publish="$to_publish $crate" ;;
    *) fail "crates.io lookup for $crate $VERSION returned HTTP $status after 3 attempts; refusing to publish on unknown state" ;;
  esac
done <<<"$CRATES"
# Publish only after every crate passed the registry and
# license checks, so a bad later crate cannot leave a partial
# publish behind.
for crate in $to_publish; do
  echo "publishing $crate $VERSION"
  # Arguments split on whitespace by design: flags, not
  # paths. Globbing is off so a flag value cannot expand.
  set -f
  # shellcheck disable=SC2086
  cargo publish -p "$crate" ${PUBLISH_ARGS---locked}
  set +f
done
