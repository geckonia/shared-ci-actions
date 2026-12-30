#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$tmp/bin"
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
case "$*" in
  "auth setup-git"*) ;;
  "api repos/up/stream/tags"*) printf 'v1.0.0\nv1.2.0\nv1.10.0\n' ;;
  "api repos/up/stream/git/refs/tags/"*) printf '{"object":{"sha":"0123456789abcdef0123456789abcdef01234567","type":"commit"}}' ;;
  "pr list"*) printf '%s' "${FAKE_PR:-}" ;;
  "pr create"*) echo "https://example.invalid/pr/7" ;;
  "pr edit"*) ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
EOF
cat >"$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
out=""; prev=""
for a in "$@"; do [ "$prev" = "-o" ] && out=$a; prev=$a; done
case "$*" in
  *"/pulls"*) printf '422' ;;
  *) printf '{"permissions":{"push":true}}' >"$out"; printf '200' ;;
esac
EOF
chmod +x "$tmp/bin/gh" "$tmp/bin/curl"
setup() {
  rm -rf "$tmp/repo" "$tmp/remote.git" "$tmp/gh.log" "$tmp/out"
  git init -q --bare "$tmp/remote.git"
  git init -q -b main "$tmp/repo"
  git -C "$tmp/repo" config user.name Test
  git -C "$tmp/repo" config user.email test@example.invalid
  printf 'ARG TAG=v1.0.0\n' >"$tmp/repo/Dockerfile"
  git -C "$tmp/repo" add -A; git -C "$tmp/repo" commit -qm base
  git -C "$tmp/repo" remote add origin "$tmp/remote.git"
  git -C "$tmp/repo" push -q origin main
}
run() {
  (cd "$tmp/repo" && PATH="$tmp/bin:$PATH" GH_LOG="$tmp/gh.log" GITHUB_OUTPUT="$tmp/out" \
    GITHUB_REPOSITORY=owner/repo PIN_TOKEN=github_pat_test TOKEN_NAME=BUMP_PAT \
    UPSTREAM=up/stream TAG_PATTERN='^v[0-9]+\.[0-9]+\.[0-9]+$' \
    CURRENT_COMMAND="grep -o 'v[0-9.]*' Dockerfile" \
    UPDATE_COMMAND="${UPDATE_COMMAND:-sed -i.bak \"s/\$CURRENT/\$LATEST/\" Dockerfile && rm -f Dockerfile.bak}" \
    PIN_PATHS="${PIN_PATHS:-Dockerfile}" BRANCH=pin-bump BASE_INPUT='' DEFAULT_BRANCH=main \
    TITLE='chore(deps): bump pin to {latest}' BODY='' AUTO_MERGE=false \
    WORKING_DIRECTORY=. PIN_BUMP_RETRY_SLEEP=0 PAT_CHECK_RETRY_SLEEP=0 \
    bash "$here/pin-bump.sh")
}
setup; run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "happy"; }
grep -qx 'latest=v1.10.0' "$tmp/out" || fail "latest by version sort"
grep -qx 'changed=true' "$tmp/out" || fail "changed"
grep -qx 'ARG TAG=v1.10.0' <<<"$(git -C "$tmp/remote.git" show pin-bump:Dockerfile)" || fail "pin updated"
grep -q 'pr create --base main --head pin-bump' "$tmp/gh.log" || fail "pr create"
setup
printf 'ARG TAG=v1.10.0\n' >"$tmp/repo/Dockerfile"
git -C "$tmp/repo" commit -qam current; git -C "$tmp/repo" push -q origin main
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "current"; }
grep -qx 'changed=false' "$tmp/out" || fail "current noop"
# A paths entry naming a directory with a trailing slash
# stages and allows the files under it, as post-release-bump
# paths do.
setup
mkdir -p "$tmp/repo/sub"
printf 'ARG TAG=v1.0.0\n' >"$tmp/repo/sub/Dockerfile"
git -C "$tmp/repo" add -A; git -C "$tmp/repo" commit -qm sub
git -C "$tmp/repo" push -q origin main
# shellcheck disable=SC2016 # $CURRENT/$LATEST expand in the update command
PIN_PATHS='sub/' \
  UPDATE_COMMAND='sed -i.bak "s/$CURRENT/$LATEST/" sub/Dockerfile && rm -f sub/Dockerfile.bak' \
  run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "trailing slash paths"; }
grep -qx 'changed=true' "$tmp/out" || fail "trailing slash changed"
grep -qx 'ARG TAG=v1.10.0' <<<"$(git -C "$tmp/remote.git" show pin-bump:sub/Dockerfile)" \
  || fail "trailing slash pin updated"

# The action pins the retry-sleep test hook empty against an
# inherited job environment hanging or killing the retry path.
grep -qF 'PIN_BUMP_RETRY_SLEEP: ""' "$here/action.yml" \
  || fail "action does not pin the retry-sleep hook against inherited job env"


# The pin-bump workflow tracks the actionlint pin: its matrix
# entry commands read the pinned version and rewrite version
# and digest together in both copies and the README.
workflow="$here/../.github/workflows/pin-bump.yml"
mkdir -p "$tmp/entry"
python3 - "$workflow" "$tmp/entry" <<'PYEOF'
import pathlib
import sys

import yaml

doc = yaml.safe_load(pathlib.Path(sys.argv[1]).read_text())
triggers = doc.get(True) or doc.get("on")
assert "schedule" in triggers and "workflow_dispatch" in triggers
assert doc["permissions"] == {"contents": "read"}
job = doc["jobs"]["bump"]
entries = job["strategy"]["matrix"]["include"]
assert len(entries) == 1, entries
entry = entries[0]
assert entry["name"] == "actionlint"
assert entry["upstream"] == "rhysd/actionlint"
assert entry["branch"] == "pin-bump-actionlint"
assert entry["paths"].split() == [
    "actionlint/action.yml",
    "lint/action.yml",
    "README.md",
]
steps = job["steps"]
assert steps[1]["uses"] == "./pin-bump"
assert steps[1]["with"]["token-name"] == "PIN_BUMP_PAT"
out = pathlib.Path(sys.argv[2])
for key in ("current-command", "update-command"):
    (out / key).write_text(entry[key])
PYEOF
mkdir -p "$tmp/fixture/actionlint" "$tmp/fixture/lint" "$tmp/upbin"
cp "$here/../actionlint/action.yml" "$tmp/fixture/actionlint/action.yml"
cp "$here/../lint/action.yml" "$tmp/fixture/lint/action.yml"
cp "$here/../README.md" "$tmp/fixture/README.md"
current=$(cd "$tmp/fixture" && bash "$tmp/entry/current-command")
case $current in
  v[0-9]*.[0-9]*.[0-9]*) ;;
  *) fail "actionlint current-command printed '$current'" ;;
esac
cat >"$tmp/upbin/curl" <<'EOF'
#!/usr/bin/env bash
out=""; prev=""; url=""
for a in "$@"; do
  [ "$prev" = "-o" ] && out=$a
  prev=$a; url=$a
done
case $url in
  *_checksums.txt) cp "$FAKE_CHECKSUMS" "$out" ;;
  *_linux_amd64.tar.gz) printf 'fake actionlint tarball\n' >"$out" ;;
  *) echo "unexpected curl url: $url" >&2; exit 1 ;;
esac
EOF
chmod +x "$tmp/upbin/curl"
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1" | sha256sum | awk '{ print $1 }'
  else
    printf '%s' "$1" | shasum -a 256 | awk '{ print $1 }'
  fi
}
fake_digest=$(sha256_of 'fake actionlint tarball
')
printf '%s  %s\n%s  %s\n' \
  "$fake_digest" "actionlint_9.9.9_linux_amd64.tar.gz" \
  "$fake_digest" "actionlint_9.9.9_darwin_arm64.tar.gz" \
  >"$tmp/checksums.txt"
run_update() { # latest checksums
  (cd "$tmp/fixture" && PATH="$tmp/upbin:$PATH" \
    FAKE_CHECKSUMS="$2" LATEST="$1" CURRENT="$current" \
    UPSTREAM=rhysd/actionlint bash "$tmp/entry/update-command")
}
run_update v9.9.9 "$tmp/checksums.txt" >"$tmp/update.log" 2>&1 \
  || { cat "$tmp/update.log"; fail "actionlint update-command"; }
for file in actionlint/action.yml lint/action.yml; do
  grep -qxF '        ACTIONLINT_VERSION: 9.9.9' "$tmp/fixture/$file" \
    || fail "update left $file version behind"
  grep -qxF "        ACTIONLINT_SHA256: $fake_digest # linux_amd64" \
    "$tmp/fixture/$file" || fail "update left $file digest behind"
done
grep -qF 'Installs actionlint 9.9.9 by sha256 digest,' \
  "$tmp/fixture/README.md" || fail "update left README version behind"
[ -z "$(find "$tmp/fixture" -name '*.bak' -print)" ] \
  || fail "update left backup files behind"
current=$(cd "$tmp/fixture" && bash "$tmp/entry/current-command")
[ "$current" = "v9.9.9" ] || fail "current-command after update: $current"
# Checksums without the linux_amd64 entry fail before any file
# changes.
printf '%s  %s\n' "$fake_digest" "actionlint_9.9.10_darwin_arm64.tar.gz" \
  >"$tmp/checksums-missing.txt"
if run_update v9.9.10 "$tmp/checksums-missing.txt" >"$tmp/update.log" 2>&1; then
  fail "update accepted checksums without linux_amd64"
fi
grep -qxF '        ACTIONLINT_VERSION: 9.9.9' \
  "$tmp/fixture/actionlint/action.yml" \
  || fail "failed update changed the pin"
# A tarball digest disagreeing with the checksums fails the
# same way.
printf '%s  %s\n' \
  "0000000000000000000000000000000000000000000000000000000000000000" \
  "actionlint_9.9.10_linux_amd64.tar.gz" >"$tmp/checksums-wrong.txt"
if run_update v9.9.10 "$tmp/checksums-wrong.txt" >"$tmp/update.log" 2>&1; then
  fail "update accepted a tarball digest mismatch"
fi
grep -qxF '        ACTIONLINT_VERSION: 9.9.9' \
  "$tmp/fixture/actionlint/action.yml" \
  || fail "mismatched update changed the pin"

# The maintenance reusable workflow validates each pin
# entry before checkout, so a malformed branch, upstream,
# or paths value exits there instead of inside pin-bump
# after the update command has run. The step is extracted
# from the parsed YAML: its position ahead of every
# checkout and its env mappings are asserted, and the
# cases below run against its run value, so moving
# validation after checkout or miswiring an env value
# fails here instead of staying green.
python3 - "$here/../.github/workflows/maintenance.yml" \
  "$tmp/validate-pin.sh" <<'PYEOF'
import pathlib
import sys

import yaml

doc = yaml.safe_load(pathlib.Path(sys.argv[1]).read_text())
steps = doc["jobs"]["pin-bump"]["steps"]
step = steps[0]
assert step.get("name") == "Validate the pin entry", steps
assert "uses" not in step, step
for later in steps[1:]:
    assert later.get("name") != "Validate the pin entry", steps
assert any(
    str(later.get("uses", "")).startswith("actions/checkout@")
    for later in steps[1:]
), steps
assert step.get("env") == {
    "PIN_NAME": "${{ matrix.name }}",
    "PIN_UPSTREAM": "${{ matrix.upstream }}",
    "PIN_CURRENT_COMMAND": "${{ matrix.current-command }}",
    "PIN_UPDATE_COMMAND": "${{ matrix.update-command }}",
    "PIN_PATHS": "${{ matrix.paths }}",
    "PIN_BRANCH": "${{ matrix.branch }}",
    "PIN_AUTO_MERGE": "${{ matrix.auto-merge }}",
    "DEFAULT_BRANCH": "${{ github.event.repository.default_branch }}",
}, step.get("env")
pathlib.Path(sys.argv[2]).write_text(step["run"])
PYEOF
[ -s "$tmp/validate-pin.sh" ] \
  || fail "maintenance pin validation script not found"
run_validate() {
  PIN_NAME=${PIN_NAME-obs-build} \
  PIN_UPSTREAM=${PIN_UPSTREAM-openSUSE/obs-build} \
  PIN_CURRENT_COMMAND=${PIN_CURRENT_COMMAND-true} \
  PIN_UPDATE_COMMAND=${PIN_UPDATE_COMMAND-true} \
  PIN_PATHS=${PIN_PATHS-pin.sh} \
  PIN_BRANCH=${PIN_BRANCH-pin-bump-obs-build} \
  PIN_AUTO_MERGE=${PIN_AUTO_MERGE-} \
  DEFAULT_BRANCH=${DEFAULT_BRANCH-main} \
    bash "$tmp/validate-pin.sh"
}
expect_validate() { # rc label
  local want=$1 label=$2 rc=0
  run_validate >"$tmp/validate.log" 2>&1 || rc=$?
  [ "$rc" = "$want" ] || {
    cat "$tmp/validate.log"
    fail "pin validation $label: rc $rc, want $want"
  }
}
expect_validate 0 valid
(PIN_PATHS=$'pin.sh\n\n  \n' PIN_AUTO_MERGE=true \
  expect_validate 0 paths-blank-lines)
(PIN_NAME='' expect_validate 1 missing-name)
(PIN_NAME='  ' expect_validate 1 blank-name)
(PIN_UPSTREAM='' expect_validate 1 missing-upstream)
(PIN_UPSTREAM='a b' expect_validate 1 upstream-space)
(PIN_UPSTREAM=owner expect_validate 1 upstream-no-name)
(PIN_UPSTREAM=owner/name/extra \
  expect_validate 1 upstream-extra-segment)
(PIN_CURRENT_COMMAND=' ' expect_validate 1 blank-current)
(PIN_UPDATE_COMMAND='' expect_validate 1 missing-update)
(PIN_PATHS='' expect_validate 1 missing-paths)
(PIN_PATHS=$'  \n\t' expect_validate 1 blank-paths)
(PIN_BRANCH='' expect_validate 1 missing-branch)
(PIN_BRANCH='a b' expect_validate 1 branch-space)
(PIN_BRANCH='*' expect_validate 1 branch-glob)
(PIN_BRANCH=-x expect_validate 1 branch-option)
(PIN_BRANCH=a..b expect_validate 1 branch-dotdot)
(PIN_BRANCH=main expect_validate 1 branch-default)
grep -q 'is the default branch' "$tmp/validate.log" \
  || fail "pin validation branch-default message"
(PIN_BRANCH=lockfile-refresh \
  expect_validate 1 branch-lockfile-refresh)
(PIN_AUTO_MERGE=yes expect_validate 1 auto-merge-shape)

echo "pin-bump tests passed"
