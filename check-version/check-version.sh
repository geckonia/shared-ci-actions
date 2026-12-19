#!/usr/bin/env bash
# Derive the release version and assert the manifest carries it.
# Manifests parse with tomllib, the way cargo reads them; a
# member manifest with a literal version beside the workspace
# version fails instead of diverging silently.
set -euo pipefail
# Naming rules are ASCII: glob ranges must not follow locale
# collation, where a UTF-8 locale admits non-ASCII letters.
export LC_ALL=C
unset CDPATH
# External command stderr is log content, never workflow
# commands: control bytes strip and every line is prefixed.
run_sanitized() {
  local err_file rc
  err_file=$(command mktemp)
  rc=0; "$@" 2>"$err_file" || rc=$?
  if [ -s "$err_file" ]; then
    tr -d '\000-\010\013-\037\177' < "$err_file" | sed 's/^/ext: /' >&2
  fi
  rm -f "$err_file"
  return $rc
}
gh() { run_sanitized command gh "$@"; }
python3() { run_sanitized command python3 "$@"; }
# Log lines never carry control characters: a crafted name
# cannot inject a workflow command into the log.
safe() { printf '%s' "$1" | tr '\000-\037\177' '?'; }
fail() {
  printf '::error::%s' "$*" | tr '\000-\037\177' '?' >&2
  printf '\n' >&2
  exit 1
}
case "${WORKING_DIRECTORY-.}" in
  -|*[[:cntrl:]]*) echo "invalid working-directory input" >&2; exit 2 ;;
esac
cd -- "${WORKING_DIRECTORY-.}"
version=${VERSION_INPUT:-}
if [ -z "$version" ]; then
  case ${GITHUB_REF:-} in
    refs/tags/*) version=${GITHUB_REF#refs/tags/} ;;
    *) fail "version input is empty and the ref is not a tag" ;;
  esac
fi
# A version input never overrides the tag it releases.
case ${GITHUB_REF:-} in
  refs/tags/*)
    tag_version=${GITHUB_REF#refs/tags/}; tag_version=${tag_version#v}
    if [ -n "${VERSION_INPUT:-}" ] && [ "${VERSION_INPUT#v}" != "$tag_version" ]; then
      fail "version input ${VERSION_INPUT} != tag version $tag_version"
    fi ;;
esac
version=${version#v}
[[ $version =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)(\.(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*)?$ ]] \
  || fail "version '$version' is not a bare X.Y.Z or X.Y.Z-prerelease"
manifest=${MANIFEST-Cargo.toml}
case "$manifest" in
  ""|/*|..|../*|*/..|*/../*|*[[:cntrl:]]*)
    fail "invalid manifest input: $manifest" ;;
esac
[ -f "$manifest" ] || fail "manifest $manifest not found"
manifest_version=$(python3 - "$manifest" <<'PYEOF'
import sys
try:
    import tomllib
except ModuleNotFoundError:
    print("python3.11+ with tomllib is required", file=sys.stderr)
    raise SystemExit(1)
try:
    with open(sys.argv[1], "rb") as fh:
        data = tomllib.load(fh)
except Exception as exc:
    msg = f"cannot parse {sys.argv[1]}: {exc}"
    print("".join(c if c.isprintable() else "?" for c in msg),
          file=sys.stderr)
    raise SystemExit(1)
package_table = data.get("package", {})
workspace_table = data.get("workspace", {})
if not isinstance(package_table, dict) or not isinstance(workspace_table, dict):
    print("manifest package/workspace is not a table", file=sys.stderr)
    raise SystemExit(1)
workspace_package = workspace_table.get("package", {})
if not isinstance(workspace_package, dict):
    print("manifest workspace.package is not a table", file=sys.stderr)
    raise SystemExit(1)
package_version = package_table.get("version")
workspace_version = workspace_package.get("version")
if workspace_version is not None and (
        not isinstance(workspace_version, str) or not workspace_version):
    print("workspace.package version is malformed", file=sys.stderr)
    raise SystemExit(1)
if isinstance(package_version, dict):
    # Inheritance is exactly workspace = true, nothing else.
    if package_version != {"workspace": True} or workspace_version is None:
        print("package version does not inherit the workspace version",
              file=sys.stderr)
        raise SystemExit(1)
    version = workspace_version
elif isinstance(package_version, str) and package_version:
    # Both versions present must agree: inheriting members carry
    # the workspace version, not the root package version.
    if workspace_version is not None and workspace_version != package_version:
        print("package and workspace.package versions differ", file=sys.stderr)
        raise SystemExit(1)
    version = package_version
elif package_version is None and workspace_version is not None:
    version = workspace_version
else:
    print("no package or workspace.package version found", file=sys.stderr)
    raise SystemExit(1)
print(version)
PYEOF
) || fail "cannot read version from $manifest"
# A prerelease tag names the manifest base version or the full
# prerelease version; the output carries the full version.
if [ "$manifest_version" != "$version" ] &&
   [ "$manifest_version" != "${version%%-*}" ]; then
  fail "version $version != manifest version $manifest_version in $manifest"
fi
# Inheriting members need a workspace version to inherit.
if [ -n "${INHERIT_MEMBERS:-}" ]; then
  python3 - "$manifest" <<'PYEOF' || fail "inherit-members set but $manifest carries no workspace.package version"
import sys
try:
    import tomllib
except ModuleNotFoundError:
    print("python3.11+ with tomllib is required", file=sys.stderr)
    raise SystemExit(1)
try:
    with open(sys.argv[1], "rb") as fh:
        data = tomllib.load(fh)
    version = data["workspace"]["package"]["version"]
except Exception:
    raise SystemExit(1)
raise SystemExit(0 if isinstance(version, str) and version else 1)
PYEOF
fi
while IFS= read -r member; do
  member=${member#"${member%%[![:space:]]*}"}; member=${member%"${member##*[![:space:]]}"}
  [ -n "$member" ] || continue
  case "$member" in
    /*|..|../*|*/..|*/../*|*[[:cntrl:]]*)
      fail "invalid member manifest input: $member" ;;
  esac
  [ -f "$member" ] || fail "member manifest $member not found"
  python3 - "$member" "$manifest" <<'PYEOF' || fail "$member does not inherit the workspace version (expected version.workspace = true, no literal version)"
import os, sys
try:
    import tomllib
except ModuleNotFoundError:
    print("python3.11+ with tomllib is required", file=sys.stderr)
    raise SystemExit(1)
try:
    with open(sys.argv[1], "rb") as fh:
        data = tomllib.load(fh)
    # A member carrying its own workspace table is a nested
    # workspace root, not an inheriting member. The root
    # manifest itself carries the workspace table.
    if "workspace" in data and \
            os.path.realpath(sys.argv[1]) != os.path.realpath(sys.argv[2]):
        raise SystemExit(1)
    version = data["package"]["version"]
except SystemExit:
    raise
except Exception:
    raise SystemExit(1)
ok = isinstance(version, dict) and len(version) == 1 and version.get("workspace") is True
raise SystemExit(0 if ok else 1)
PYEOF
done <<<"${INHERIT_MEMBERS:-}"
# Main-tip inputs validate in shape whenever set, gate on or
# off: garbage inputs never pass silently.
validate_main_tip_inputs() {
  case "${GH_TOKEN:-}" in
    *[![:graph:]]*) fail "invalid token input" ;;
  esac
  if [ -n "${REPOSITORY:-}" ]; then
    case "$REPOSITORY" in
      *[!A-Za-z0-9_./-]*|*..*|/*|*/|*//*|*/*/*) fail "invalid repository input: $REPOSITORY" ;;
      */*) ;;
      *) fail "invalid repository input: $REPOSITORY" ;;
    esac
    case "${REPOSITORY%%/*}" in
      ""|.*|-*|*-|*.*) fail "invalid repository input: $REPOSITORY" ;;
    esac
    case "${REPOSITORY#*/}" in
      ""|.|..|-*|*.) fail "invalid repository input: $REPOSITORY" ;;
    esac
  fi
  if [ -n "${TAG_SHA:-}" ]; then
    case "$TAG_SHA" in
      *[!0-9a-f]*) fail "invalid sha input: $TAG_SHA" ;;
    esac
    [ "${#TAG_SHA}" = "40" ] || fail "sha input is not a full commit SHA"
  fi
  base="${BASE_BRANCH-main}"
  case "$base" in
    ""|*[!A-Za-z0-9_./-]*|*..*|/*|*/|*//*|-*|.*|*.|*@\{*|@)
      fail "invalid base-branch input: $base" ;;
  esac
  # Git ref format per component: no dot-leading component, no
  # .lock suffix, no empty component.
  base_rest="$base"
  while [ -n "$base_rest" ]; do
    case "$base_rest" in
      */*) base_part="${base_rest%%/*}"; base_rest="${base_rest#*/}" ;;
      *) base_part="$base_rest"; base_rest="" ;;
    esac
    case "$base_part" in
      ""|.*|*.|*.lock|-*)
        fail "invalid base-branch input: $base" ;;
    esac
  done
  base_encoded=$(python3 -c \
    'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$base")
}
case "${REQUIRE_MAIN_TIP-true}" in
  true)
    # A matching-version tag on a stale commit never publishes:
    # ahead_by alone is one-sided, so behind_by is checked too.
    # Only 0/0 is the branch tip.
    [ -n "${GH_TOKEN:-}" ] || fail "token input is empty; the main-tip check needs it"
    [ -n "${REPOSITORY:-}" ] || fail "repository input is empty"
    [ -n "${TAG_SHA:-}" ] || fail "sha input is empty"
    validate_main_tip_inputs
    # One compare call: ahead and behind from the same snapshot,
    # never two reads a branch move can split.
    compare=$(gh api "repos/${REPOSITORY}/compare/${base_encoded}...${TAG_SHA}" \
      --jq '[.ahead_by, .behind_by] | @tsv')
    case "$compare" in
      *$'\t'*) ;;
      *) fail "compare returned no ahead/behind pair" ;;
    esac
    ahead="${compare%%$'\t'*}"
    behind="${compare#*$'\t'}"
    case "$ahead" in
      ""|*[!0-9]*) fail "compare returned no ahead count" ;;
    esac
    case "$behind" in
      ""|*[!0-9]*) fail "compare returned no behind count" ;;
    esac
    if [ "$ahead" != "0" ] || [ "$behind" != "0" ]; then
      fail "tag commit $TAG_SHA is $ahead ahead / $behind behind $base; refusing to release"
    fi ;;
  false) validate_main_tip_inputs ;;
  *) fail "invalid require-main-tip input: ${REQUIRE_MAIN_TIP:-} (want true or false)" ;;
esac
if [ -n "${GITHUB_OUTPUT:-}" ]; then printf 'version=%s\n' "$version" >>"$GITHUB_OUTPUT"; fi
echo "version $(safe "$version") matches $(safe "$manifest")"
