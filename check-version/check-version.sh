#!/usr/bin/env bash
# Derive the release version and assert the manifest carries it.
# Manifests parse with tomllib, the way cargo reads them; a
# member manifest with a literal version beside the workspace
# version fails instead of diverging silently.
set -euo pipefail
fail() { echo "::error::$*" >&2; exit 1; }
cd "${WORKING_DIRECTORY:-.}"
version=${VERSION_INPUT:-}
if [ -z "$version" ]; then
  case ${GITHUB_REF:-} in
    refs/tags/*) version=${GITHUB_REF#refs/tags/} ;;
    *) fail "version input is empty and the ref is not a tag" ;;
  esac
fi
version=${version#v}
[[ $version =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] \
  || fail "version '$version' is not a bare X.Y.Z"
manifest=${MANIFEST:-Cargo.toml}
[ -f "$manifest" ] || fail "manifest $manifest not found"
manifest_version=$(python3 - "$manifest" <<'PYEOF'
import sys, tomllib
try:
    with open(sys.argv[1], "rb") as fh:
        data = tomllib.load(fh)
except Exception as exc:
    print(f"cannot parse {sys.argv[1]}: {exc}", file=sys.stderr); raise SystemExit(1)
version = data.get("package", {}).get("version")
if isinstance(version, dict) or not isinstance(version, str) or not version:
    version = data.get("workspace", {}).get("package", {}).get("version")
if not isinstance(version, str) or not version:
    print("no package or workspace.package version found", file=sys.stderr); raise SystemExit(1)
print(version)
PYEOF
) || fail "cannot read version from $manifest"
[ "$manifest_version" = "$version" ] \
  || fail "version $version != manifest version $manifest_version in $manifest"
while IFS= read -r member; do
  member=${member#"${member%%[![:space:]]*}"}; member=${member%"${member##*[![:space:]]}"}
  [ -n "$member" ] || continue
  [ -f "$member" ] || fail "member manifest $member not found"
  python3 - "$member" <<'PYEOF' || fail "$member does not inherit the workspace version (expected version.workspace = true, no literal version)"
import sys, tomllib
try:
    with open(sys.argv[1], "rb") as fh:
        version = tomllib.load(fh)["package"]["version"]
except Exception:
    raise SystemExit(1)
ok = isinstance(version, dict) and len(version) == 1 and version.get("workspace") is True
raise SystemExit(0 if ok else 1)
PYEOF
done <<<"${INHERIT_MEMBERS:-}"
if [ -n "${GITHUB_OUTPUT:-}" ]; then printf 'version=%s\n' "$version" >>"$GITHUB_OUTPUT"; fi
echo "version $version matches $manifest"
