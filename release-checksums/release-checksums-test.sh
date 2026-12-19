#!/usr/bin/env bash
# Tests for release-checksums.sh against a fixture asset set.
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sha256_of() {
  if command -v sha256sum > /dev/null 2>&1; then
    sha256sum -- "$1"
  else
    shasum -a 256 -- "$1"
  fi
}
mkdir -p "$tmp/work/dist"
printf 'a\n' > "$tmp/work/dist/tool-a.tar.gz"
printf 'b\n' > "$tmp/work/dist/tool-b.tar.gz"
printf 'pkg\n' > "$tmp/work/dist/tool.deb"
(cd "$tmp/work/dist" && sha256_of tool-a.tar.gz > tool-a.tar.gz.sha256)

fail() { echo "FAIL: $1" >&2; exit 1; }
run() {
  env -i PATH="$PATH" WORKING_DIRECTORY="$tmp/work" \
    INPUT_EXPECTED_COUNT=2 "$@" bash "$script_dir/release-checksums.sh"
}

run INPUT_EXPECTED_COUNT=3 INPUT_EXTRA_ASSETS=tool.deb
grep -q 'tool-a.tar.gz' "$tmp/work/dist/SHA256SUMS" || fail "a listed"
grep -q 'tool-b.tar.gz' "$tmp/work/dist/SHA256SUMS" || fail "b listed"
grep -q 'tool.deb' "$tmp/work/dist/SHA256SUMS" || fail "deb listed"
test -f "$tmp/work/dist/tool-b.tar.gz.sha256" || fail "per-asset checksum"
rm "$tmp/work/dist/tool.deb" "$tmp/work/dist/tool.deb.sha256"

if run INPUT_EXPECTED_COUNT=4 2>/dev/null; then
  fail "wrong count accepted"
fi
if run INPUT_ASSET_GLOB='*.zip' 2>/dev/null; then
  fail "empty glob accepted"
fi
printf 'spaced\n' > "$tmp/work/dist/tool c.deb"
if run INPUT_EXPECTED_COUNT=3 INPUT_EXTRA_ASSETS='tool c.deb' 2>/dev/null; then
  fail "space asset name accepted"
fi
rm "$tmp/work/dist/tool c.deb"
printf 'dash\n' > "$tmp/work/dist/-tool.tar.gz"
printf 'deadbeef  -tool.tar.gz\n' > "$tmp/work/dist/-tool.tar.gz.sha256"
if run INPUT_ASSET_GLOB='-tool.tar.gz' 2>/dev/null; then
  fail "dash asset accepted"
fi
rm "$tmp/work/dist/-tool.tar.gz" "$tmp/work/dist/-tool.tar.gz.sha256"
printf 'hidden\n' > "$tmp/work/dist/.hidden.tar.gz"
if run INPUT_EXTRA_ASSETS=.hidden.tar.gz 2>/dev/null; then
  fail "hidden extra asset accepted"
fi
rm "$tmp/work/dist/.hidden.tar.gz"
if run INPUT_ASSET_GLOB='my *.tar.gz' 2>/dev/null; then
  fail "whitespace asset glob accepted"
fi
printf 'tampered\n' > "$tmp/work/dist/tool-a.tar.gz"
if run 2>/dev/null; then
  fail "tampered asset accepted"
fi
printf 'a\n' > "$tmp/work/dist/tool-a.tar.gz"
printf 'deadbeef  tool-b.tar.gz\n' > "$tmp/work/dist/tool-a.tar.gz.sha256"
if run 2>/dev/null; then
  fail "checksum naming another asset accepted"
fi
if run INPUT_EXPECTED_COUNT=3 INPUT_EXTRA_ASSETS=tool-a.tar.gz 2>/dev/null; then
  fail "duplicate extra inflated the count"
fi
mkdir -p "$tmp/work/dist/sub"
printf 'extra\n' > "$tmp/work/dist/sub/extra.tar.gz"
if run 2>/dev/null; then
  fail "subdirectory entry silently ignored"
fi
rm -rf "$tmp/work/dist/sub"
printf 'hidden\n' > "$tmp/work/dist/.hidden.tar.gz"
if run 2>/dev/null; then
  fail "hidden asset silently dropped"
fi
rm "$tmp/work/dist/.hidden.tar.gz"
printf 'evil\n' > "$tmp/work/dist/evil.zip"
if run 2>/dev/null; then
  fail "unclassified regular entry silently ignored"
fi
rm "$tmp/work/dist/evil.zip"
printf 'sig\n' > "$tmp/work/dist/tool.tar.gz.asc"
if run INPUT_EXPECTED_COUNT=3 INPUT_EXTRA_ASSETS=tool.tar.gz.asc 2>/dev/null; then
  fail "signature checksummed as primary"
fi
rm "$tmp/work/dist/tool.tar.gz.asc"
rm "$tmp/work/dist/SHA256SUMS"
mkfifo "$tmp/work/dist/SHA256SUMS"
if run 2>/dev/null; then
  fail "fifo SHA256SUMS accepted"
fi
rm "$tmp/work/dist/SHA256SUMS"
printf 'pkg\n' > "$tmp/work/dist/aux.deb"
if run INPUT_EXPECTED_COUNT=3 INPUT_EXTRA_ASSETS=aux.deb 2>/dev/null; then
  fail "reserved Windows asset name accepted"
fi
rm "$tmp/work/dist/aux.deb"
printf '%s\ttool-a.tar.gz\n' \
  "$(sha256_of "$tmp/work/dist/tool-a.tar.gz" | awk '{print $1}')" \
  > "$tmp/work/dist/tool-a.tar.gz.sha256"
run
grep -Eq '^[0-9a-f]{64}  tool-a\.tar\.gz$' "$tmp/work/dist/tool-a.tar.gz.sha256" \
  || fail "tab checksum not rewritten canonical"
printf '%s  tool-a.tar.gz' \
  "$(sha256_of "$tmp/work/dist/tool-a.tar.gz" | awk '{print $1}')" \
  > "$tmp/work/dist/tool-a.tar.gz.sha256"
run
test "$(tail -c 1 "$tmp/work/dist/tool-a.tar.gz.sha256" | wc -l | tr -d ' ')" = "1" \
  || fail "checksum without trailing newline not rewritten canonical"
printf 'pkg\n' > "$tmp/work/dist/a..b.deb"
run INPUT_EXPECTED_COUNT=3 INPUT_EXTRA_ASSETS=a..b.deb
grep -q 'a..b.deb' "$tmp/work/dist/SHA256SUMS" || fail "dotdot extra asset listed"
rm "$tmp/work/dist/a..b.deb" "$tmp/work/dist/a..b.deb.sha256"
printf 'pkg\n' > "$tmp/work/dist/tool_1.2.3_amd64.deb"
printf 'pkg\n' > "$tmp/work/dist/tool-1.2.3.x86_64.rpm"
run INPUT_EXPECTED_COUNT=4 INPUT_EXTRA_ASSETS="$(printf '*.deb\n*.rpm')"
grep -q 'tool_1.2.3_amd64.deb' "$tmp/work/dist/SHA256SUMS" || fail "deb glob listed"
grep -q 'tool-1.2.3.x86_64.rpm' "$tmp/work/dist/SHA256SUMS" || fail "rpm glob listed"
rm "$tmp/work/dist/tool_1.2.3_amd64.deb" "$tmp/work/dist/tool_1.2.3_amd64.deb.sha256" \
  "$tmp/work/dist/tool-1.2.3.x86_64.rpm" "$tmp/work/dist/tool-1.2.3.x86_64.rpm.sha256"
if run INPUT_EXPECTED_COUNT=3 INPUT_EXTRA_ASSETS='*.zip' 2>/dev/null; then
  fail "empty extra-assets glob accepted"
fi
printf 'pkg\n' > "$tmp/work/dist/tool-é.tar.gz"
if run LC_ALL=en_US.UTF-8 INPUT_EXPECTED_COUNT=3 2>/dev/null; then
  fail "non-ASCII asset name accepted under a UTF-8 locale"
fi
rm "$tmp/work/dist/tool-é.tar.gz"
printf 'primary\n' > "$tmp/work/dist/sha256sums"
if run INPUT_EXPECTED_COUNT=3 INPUT_EXTRA_ASSETS=sha256sums 2>/dev/null; then
  fail "folded SHA256SUMS primary accepted"
fi
grep -qx 'primary' "$tmp/work/dist/sha256sums" \
  || fail "folded SHA256SUMS primary overwritten"
rm "$tmp/work/dist/sha256sums"
if run INPUT_DIRECTORY='my dist' 2>/dev/null; then
  fail "spaced directory accepted"
fi
if run INPUT_DIRECTORY='di#st' 2>/dev/null; then
  fail "hash directory accepted"
fi
if run WORKING_DIRECTORY=- 2>/dev/null; then
  fail "dash working-directory accepted"
fi
if run INPUT_ASSET_GLOB='*.zip' INPUT_EXPECTED_COUNT=1 \
    INPUT_EXTRA_ASSETS=tool-a.tar.gz 2>/dev/null; then
  fail "asset-glob matching nothing accepted"
fi
printf 'evil\n' > "$tmp/work/dist/"$'evil\n::add-mask::pwned.tar.gz'
run INPUT_EXPECTED_COUNT=3 >"$tmp/log" 2>&1 \
  && fail "newline asset name checksummed"
if grep -q '^::add-mask' "$tmp/log"; then
  fail "workflow command injected through asset name"
fi
rm "$tmp/work/dist/"$'evil\n::add-mask::pwned.tar.gz'
run WORKING_DIRECTORY="$(printf 'nope\n::add-mask::x')" >"$tmp/log" 2>&1 \
  && fail "control working-directory accepted"
if grep -q '^::add-mask' "$tmp/log"; then
  fail "workflow command injected through working-directory"
fi
# Without a sha256sum binary the shasum fallback runs: the
# wrapper function must not satisfy the probe.
run PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin
printf 'x\n' > "$tmp/work/dist/$(printf 'a%.0s' $(seq 1 237)).tar.gz"
run INPUT_EXPECTED_COUNT=3
rm "$tmp/work/dist/$(printf 'a%.0s' $(seq 1 237)).tar.gz" \
  "$tmp/work/dist/$(printf 'a%.0s' $(seq 1 237)).tar.gz.sha256"
printf 'x\n' > "$tmp/work/dist/$(printf 'a%.0s' $(seq 1 238)).tar.gz"
if run INPUT_EXPECTED_COUNT=3 2>/dev/null; then
  fail "245-byte asset checksummed"
fi
rm "$tmp/work/dist/$(printf 'a%.0s' $(seq 1 238)).tar.gz"
# A checksum tool printing a malformed digest for one asset
# fails, even when the other asset checksums cleanly.
mkdir -p "$tmp/shim"
cat > "$tmp/shim/sha256sum" <<'SHIM'
#!/bin/bash
case "$*" in
  *tool-a.tar.gz*) echo "zzz  tool-a.tar.gz" ;;
  "-c SHA256SUMS") exit 0 ;;
  *) exec /usr/bin/shasum -a 256 "$@" ;;
esac
SHIM
chmod +x "$tmp/shim/sha256sum"
rm -f "$tmp/work/dist/tool-a.tar.gz.sha256" "$tmp/work/dist/SHA256SUMS"
if run PATH="$tmp/shim:$PATH" 2>/dev/null; then
  fail "malformed digest accepted"
fi
test ! -e "$tmp/work/dist/SHA256SUMS" || fail "malformed SHA256SUMS written"
echo "release-checksums tests pass"
