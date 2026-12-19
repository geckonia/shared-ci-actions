#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$tmp/crates/api"
printf '[workspace.package]\nversion = "1.2.3"\n[package]\nname = "x"\nversion.workspace = true\n' >"$tmp/Cargo.toml"
printf '[package]\nname = "api"\nversion.workspace = true\n' >"$tmp/crates/api/Cargo.toml"
run() {
  (cd "$tmp" && VERSION_INPUT="${VERSION_INPUT-}" GITHUB_REF="${FAKE_REF-refs/tags/v1.2.3}" \
    REQUIRE_MAIN_TIP="${REQUIRE_MAIN_TIP-false}" GH_TOKEN="${GH_TOKEN-}" REPOSITORY="${REPOSITORY-}" TAG_SHA="${TAG_SHA-}" BASE_BRANCH="${BASE_BRANCH-main}" MANIFEST=Cargo.toml INHERIT_MEMBERS="${INHERIT_MEMBERS-Cargo.toml
crates/api/Cargo.toml}" WORKING_DIRECTORY=. GITHUB_OUTPUT="$tmp/out" \
    bash "$here/check-version.sh")
}
: >"$tmp/out"; run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "happy"; }
grep -qx 'version=1.2.3' "$tmp/out" || fail "output"
VERSION_INPUT=v1.2.4 run >"$tmp/log" 2>&1 && fail "mismatch accepted"
printf '[package]\nname = "api"\nversion = "1.2.3"\n' >"$tmp/crates/api/Cargo.toml"
run >"$tmp/log" 2>&1 && fail "literal member version accepted"
grep -q 'does not inherit' "$tmp/log" || fail "inherit message"
printf '[package]\nname = "api"\nversion.workspace = true\n[workspace.package]\nversion = "9.9.9"\n' >"$tmp/crates/api/Cargo.toml"
run >"$tmp/log" 2>&1 && fail "member with own workspace version accepted"
printf '[package]\nname = "api"\nversion.workspace = true\n' >"$tmp/crates/api/Cargo.toml"
printf '[package]\nname = "x"\nversion = "1.2.3"\n' >"$tmp/Cargo.toml"
run >"$tmp/log" 2>&1 && fail "inherit-members without workspace version accepted"
printf '[workspace.package]\nversion = "1.2.3"\n[package]\nname = "x"\nversion.workspace = true\n' >"$tmp/Cargo.toml"
FAKE_REF=refs/heads/main run >"$tmp/log" 2>&1 && fail "non-tag ref accepted"
# Main-tip inputs validate in shape even with the gate off.
REPOSITORY=garbage run >"$tmp/log" 2>&1 && fail "garbage repository accepted with gate off"
TAG_SHA=xyz run >"$tmp/log" 2>&1 && fail "garbage sha accepted with gate off"
BASE_BRANCH=.hidden run >"$tmp/log" 2>&1 && fail "garbage base-branch accepted with gate off"
# Main-tip gate with a stub gh.
mkdir -p "$tmp/bin"
export GH_LOG="$tmp/gh.log"
cat > "$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
case "$*" in
  *compare*) printf '%s\t%s\n' "${GH_AHEAD:-0}" "${GH_BEHIND:-0}" ;;
esac
STUB
chmod +x "$tmp/bin/gh"
printf '[package]\nname = "api"\nversion.workspace = true\n' >"$tmp/crates/api/Cargo.toml"
PATH="$tmp/bin:$PATH" REQUIRE_MAIN_TIP=true GH_TOKEN=fixture \
  REPOSITORY=owner/repo TAG_SHA=0123456789abcdef0123456789abcdef01234567 \
  run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "main-tip happy"; }
[ "$(grep -c compare "$GH_LOG")" = "1" ] || fail "main-tip compare call count"
PATH="$tmp/bin:$PATH" GH_AHEAD=1 REQUIRE_MAIN_TIP=true GH_TOKEN=fixture \
  REPOSITORY=owner/repo TAG_SHA=0123456789abcdef0123456789abcdef01234567 \
  run >"$tmp/log" 2>&1 && fail "ahead-of-main tag accepted"
PATH="$tmp/bin:$PATH" GH_BEHIND=2 REQUIRE_MAIN_TIP=true GH_TOKEN=fixture \
  REPOSITORY=owner/repo TAG_SHA=0123456789abcdef0123456789abcdef01234567 \
  run >"$tmp/log" 2>&1 && fail "stale tag accepted"
PATH="$tmp/bin:$PATH" BASE_BRANCH=feat/x REQUIRE_MAIN_TIP=true GH_TOKEN=test-token \
  REPOSITORY=owner/repo TAG_SHA=0123456789abcdef0123456789abcdef01234567 \
  run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "slash base branch"; }
grep -q 'compare/feat%2Fx' "$GH_LOG" || fail "base branch URL-encoded"
PATH="$tmp/bin:$PATH" BASE_BRANCH=.hidden REQUIRE_MAIN_TIP=true GH_TOKEN=test-token \
  REPOSITORY=owner/repo TAG_SHA=0123456789abcdef0123456789abcdef01234567 \
  run >"$tmp/log" 2>&1 && fail "dot-leading base branch accepted"
REQUIRE_MAIN_TIP=true run >"$tmp/log" 2>&1 && fail "main-tip without token accepted"
: >"$tmp/out"
FAKE_REF=refs/tags/v1.2.3-rc.1 run >"$tmp/log" 2>&1 \
  || { cat "$tmp/log"; fail "prerelease tag"; }
grep -qx 'version=1.2.3-rc.1' "$tmp/out" || fail "prerelease output"
VERSION_INPUT=1.2.3 FAKE_REF=refs/tags/v1.2.3-rc.1 run >"$tmp/log" 2>&1 \
  && fail "base version input over prerelease tag accepted"
FAKE_REF=refs/tags/v1.2.4-rc.1 run >"$tmp/log" 2>&1 \
  && fail "prerelease of another base accepted"
printf '[workspace.package]\nversion = "9.9.9"\n[package]\nname = "x"\nversion = "1.2.3"\n' >"$tmp/Cargo.toml"
run >"$tmp/log" 2>&1 && fail "differing package and workspace versions accepted"
printf '[workspace.package]\nversion = "1.2.3"\n[package]\nname = "x"\nversion = { workspace = false }\n' >"$tmp/Cargo.toml"
run >"$tmp/log" 2>&1 && fail "workspace = false accepted"
printf '[workspace.package]\nversion = "1.2.3"\n[package]\nname = "x"\nversion = { workspace = true, extra = 1 }\n' >"$tmp/Cargo.toml"
run >"$tmp/log" 2>&1 && fail "workspace inheritance with extra key accepted"
printf 'package = "x"\n' >"$tmp/Cargo.toml"
run >"$tmp/log" 2>&1 && fail "non-table package accepted"
grep -q '::error::' "$tmp/log" || fail "non-table package error shape"
if grep -q 'Traceback' "$tmp/log"; then
  fail "non-table package traceback"
fi
echo "check-version tests passed"
