#!/usr/bin/env bash
# Tests for release-package.sh against a fixture binary tree.
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/work/target/x86_64-unknown-linux-gnu/release" \
  "$tmp/work/target/x86_64-pc-windows-msvc/release" "$tmp/work/man"
printf 'bin\n' > "$tmp/work/target/x86_64-unknown-linux-gnu/release/tool"
printf 'bin\n' > "$tmp/work/target/x86_64-pc-windows-msvc/release/tool.exe"
chmod +x "$tmp/work/target/x86_64-unknown-linux-gnu/release/tool"
printf 'license\n' > "$tmp/work/LICENSE"
printf 'readme\n' > "$tmp/work/README.md"
printf 'page\n' > "$tmp/work/man/tool.1"
export GITHUB_OUTPUT="$tmp/output"

fail() { echo "FAIL: $1" >&2; exit 1; }
run() {
  : > "$GITHUB_OUTPUT"
  env -i PATH="$PATH" GITHUB_OUTPUT="$GITHUB_OUTPUT" \
    WORKING_DIRECTORY="$tmp/work" "$@" bash "$script_dir/release-package.sh"
}

run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
  INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
  INPUT_FILES="$(printf 'LICENSE\nREADME.md\nman')"
grep -qx 'asset=tool-1.2.3-x86_64-unknown-linux-gnu.tar.gz' "$GITHUB_OUTPUT" \
  || fail "asset name"
tar -tzf "$tmp/work/tool-1.2.3-x86_64-unknown-linux-gnu.tar.gz" > "$tmp/list"
grep -qx 'tool' "$tmp/list" || fail "binary in tarball"
grep -qx 'man/tool.1' "$tmp/list" || fail "man page in tarball"
test -f "$tmp/work/tool-1.2.3-x86_64-unknown-linux-gnu.tar.gz.sha256" \
  || fail "checksum written"
(cd "$tmp/work" && if command -v sha256sum > /dev/null 2>&1; then
  sha256sum -c tool-1.2.3-x86_64-unknown-linux-gnu.tar.gz.sha256
else
  shasum -a 256 -c tool-1.2.3-x86_64-unknown-linux-gnu.tar.gz.sha256
fi) > /dev/null || fail "checksum content"

run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
  INPUT_TARGET=x86_64-pc-windows-msvc INPUT_BINARIES=tool INPUT_LAYOUT=nested
tar -tzf "$tmp/work/tool-1.2.3-x86_64-pc-windows-msvc.tar.gz" > "$tmp/list"
grep -qx 'tool-1.2.3-x86_64-pc-windows-msvc/tool.exe' "$tmp/list" \
  || fail "nested windows binary"

(umask 077; run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
  INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
  INPUT_FILES="$(printf 'LICENSE\nREADME.md')")
tar -tvzf "$tmp/work/tool-1.2.3-x86_64-unknown-linux-gnu.tar.gz" > "$tmp/list"
grep -q '^-rwxr-xr-x .* tool$' "$tmp/list" || fail "tar binary mode follows umask"
grep -q '^-rw-r--r-- .* LICENSE$' "$tmp/list" || fail "tar file mode follows umask"
(umask 000; run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
  INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
  INPUT_FILES="$(printf 'LICENSE\nREADME.md')")
tar -tvzf "$tmp/work/tool-1.2.3-x86_64-unknown-linux-gnu.tar.gz" > "$tmp/list"
grep -q '^-rw-r--r-- .* LICENSE$' "$tmp/list" || fail "tar write bits follow umask"
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 INPUT_LAYOUT= \
    INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool 2>/dev/null; then
  fail "empty layout accepted"
fi
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
    INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=missing 2>/dev/null; then
  fail "missing binary accepted"
fi
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
    INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
    INPUT_FILES=missing.txt 2>/dev/null; then
  fail "missing file accepted"
fi
mkdir -p "$tmp/outside/release"
printf 'outside\n' > "$tmp/outside/release/tool"
ln -s "$tmp/outside" "$tmp/work/link"
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 INPUT_BINARIES=tool \
    INPUT_BINARY_DIR=link/release 2>/dev/null; then
  fail "symlinked binary-dir parent accepted"
fi
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 INPUT_BINARIES=tool \
    INPUT_BINARY_DIR=link/. 2>/dev/null; then
  fail "binary-dir link/. accepted"
fi
mkdir -p "$tmp/work-symlink"
ln -s "$tmp/work/target" "$tmp/work-symlink/target"
if run WORKING_DIRECTORY="$tmp/work-symlink" INPUT_NAME=tool INPUT_VERSION=1.2.3 \
    INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool 2>/dev/null; then
  fail "derived binary-dir through symlinked target accepted"
fi
printf 'fake\n' > "$tmp/work/tool"
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
    INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
    INPUT_FILES=tool 2>/dev/null; then
  fail "file colliding with binary accepted"
fi
mkfifo "$tmp/work/myfifo"
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
    INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
    INPUT_FILES=myfifo 2>/dev/null; then
  fail "fifo files entry packaged"
fi
mkdir -p "$tmp/work/docs/sub"
printf 'doc\n' > "$tmp/work/docs/sub/nested.txt"
printf 'doc\n' > "$tmp/work/docs/ok.txt"
printf 'doc\n' > "$tmp/work/docs/CON"
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
    INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
    INPUT_FILES=docs 2>/dev/null; then
  fail "reserved Windows device name packaged"
fi
rm "$tmp/work/docs/CON"
printf 'doc\n' > "$tmp/work/docs/tool:1"
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
    INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
    INPUT_FILES=docs 2>/dev/null; then
  fail "colon tar entry packaged"
fi
rm "$tmp/work/docs/tool:1"
mkdir "$tmp/work/docs/empty"
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
    INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
    INPUT_FILES=docs 2>/dev/null; then
  fail "empty nested directory packaged"
fi
printf 'doc\n' > "$tmp/work/aux.txt"
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
    INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
    INPUT_FILES=aux.txt 2>/dev/null; then
  fail "reserved Windows file entry packaged"
fi
if run INPUT_NAME=tool INPUT_VERSION=01.02.3 INPUT_BINARIES=tool 2>/dev/null; then
  fail "leading-zero version accepted"
fi
if run INPUT_NAME=tool INPUT_VERSION=1.2.3-01 INPUT_BINARIES=tool 2>/dev/null; then
  fail "leading-zero prerelease accepted"
fi
run INPUT_NAME='tool+plus' INPUT_VERSION=1.2.3 \
  INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool INPUT_FILES=LICENSE
grep -qx 'asset=tool+plus-1.2.3-x86_64-unknown-linux-gnu.tar.gz' "$GITHUB_OUTPUT" \
  || fail "plus in name"
printf 'doc\n' > "$tmp/work/COM0"
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
    INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
    INPUT_FILES=COM0 2>/dev/null; then
  fail "COM0 packaged"
fi
printf 'doc\n' > "$tmp/work/CONIN\$"
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
    INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
    INPUT_FILES='CONIN$' 2>/dev/null; then
  fail "CONIN dollar packaged"
fi
# shellcheck disable=SC2016
run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
  INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool2 \
  INPUT_FILES=build-env.txt \
  INPUT_BUILD_COMMAND='printf "%s %s\n" "$TARGET" "$VERSION" > build-env.txt; printf "bin\n" > target/x86_64-unknown-linux-gnu/release/tool2; chmod +x target/x86_64-unknown-linux-gnu/release/tool2'
tar -xzf "$tmp/work/tool-1.2.3-x86_64-unknown-linux-gnu.tar.gz" -C "$tmp" build-env.txt
grep -qx 'x86_64-unknown-linux-gnu 1.2.3' "$tmp/build-env.txt" \
  || fail "build-command TARGET and VERSION"
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
    INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
    INPUT_BUILD_COMMAND='mv target/x86_64-unknown-linux-gnu target/real-leg && ln -s real-leg target/x86_64-unknown-linux-gnu' \
    2>/dev/null; then
  fail "symlinked binary-dir after build accepted"
fi
rm "$tmp/work/target/x86_64-unknown-linux-gnu"
mv "$tmp/work/target/real-leg" "$tmp/work/target/x86_64-unknown-linux-gnu"
rm -rf "$tmp/work/docs/empty"
printf 'doc\n' > "$tmp/work/docs/aux .txt"
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
    INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
    INPUT_FILES=docs 2>/dev/null; then
  fail "space-stem reserved tar entry packaged"
fi
rm "$tmp/work/docs/aux .txt"
printf 'doc\n' > "$tmp/work/docs/COM¹.txt"
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
    INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
    INPUT_FILES=docs 2>/dev/null; then
  fail "superscript reserved tar entry packaged"
fi
rm "$tmp/work/docs/COM¹.txt"
printf 'doc\n' > "$tmp/work/a..b.txt"
run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
  INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
  INPUT_FILES=a..b.txt
run INPUT_NAME=tool INPUT_VERSION=1.2.3 INPUT_VERSION_PREFIX=v \
  INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool INPUT_FILES=LICENSE
grep -qx 'asset=tool-v1.2.3-x86_64-unknown-linux-gnu.tar.gz' "$GITHUB_OUTPUT" \
  || fail "version-prefix asset name"
mkdir -p "$tmp/caseprobe"
printf 'doc\n' > "$tmp/caseprobe/Man"
printf 'doc\n' > "$tmp/caseprobe/man"
if [ "$(find "$tmp/caseprobe" -mindepth 1 | wc -l | tr -d ' ')" = "2" ]; then
  mkdir -p "$tmp/work/casecheck/man"
  printf 'doc\n' > "$tmp/work/casecheck/man/y.txt"
  printf 'doc\n' > "$tmp/work/casecheck/Man"
  if run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
      INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
      INPUT_FILES=casecheck 2>/dev/null; then
    fail "folded ancestor collision packaged"
  fi
fi
if run INPUT_NAME=aux.txt INPUT_VERSION=1.2.3 INPUT_LAYOUT=nested \
    INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
    INPUT_FILES=LICENSE 2>/dev/null; then
  fail "reserved generated asset name packaged"
fi
printf 'bin\n' > "$tmp/work/target/x86_64-unknown-linux-gnu/release/tool3"
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
    INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool3 \
    INPUT_FILES=LICENSE 2>/dev/null; then
  fail "non-executable binary packaged"
fi
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
    INPUT_TARGET=x86_64-pc-WINDOWS-msvc INPUT_BINARIES=tool \
    INPUT_FILES=LICENSE 2>/dev/null; then
  fail "uppercase target accepted"
fi
printf 'bin\n' > "$tmp/work/target/x86_64-unknown-linux-gnu/release/@tool"
chmod +x "$tmp/work/target/x86_64-unknown-linux-gnu/release/@tool"
run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
  INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=@tool \
  INPUT_FILES=LICENSE
tar -tzf "$tmp/work/tool-1.2.3-x86_64-unknown-linux-gnu.tar.gz" > "$tmp/list"
grep -qx '@tool' "$tmp/list" || fail "at-leading binary in tarball"
mkdir -p "$tmp/work/longdocs"
printf 'doc\n' > "$tmp/work/longdocs/$(printf 'a%.0s' $(seq 1 120)).txt"
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
    INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
    INPUT_FILES=longdocs 2>/dev/null; then
  fail "overlong tar entry packaged"
fi
# Unicode entries measure in bytes: 60 multibyte characters
# exceed the ustar fields although the character count fits,
# and BSD tar would omit the entry silently.
mkdir -p "$tmp/work/uni"
printf 'x\n' > "$tmp/work/uni/$(printf '\303\251%.0s' $(seq 1 60)).txt"
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
    INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
    INPUT_FILES=uni 2>/dev/null; then
  fail "unicode overlong flat entry packaged"
fi
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 INPUT_LAYOUT=nested \
    INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
    INPUT_FILES=uni 2>/dev/null; then
  fail "unicode overlong nested entry packaged"
fi
# Directory entries store a trailing slash: a 100-byte
# directory name fits without it and overflows with it.
mkdir -p "$tmp/work/$(printf 'd%.0s' $(seq 1 100))"
printf 'x\n' > "$tmp/work/$(printf 'd%.0s' $(seq 1 100))/f.txt"
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 INPUT_BINARIES=tool \
    INPUT_TARGET=x86_64-unknown-linux-gnu \
    INPUT_FILES="$(printf 'd%.0s' $(seq 1 100))" 2>/dev/null; then
  fail "100-byte flat directory packaged"
fi
mkdir -p "$tmp/work/sub"
mkdir -p "$tmp/work/sub/$(printf 'd%.0s' $(seq 1 100))"
printf 'x\n' > "$tmp/work/sub/$(printf 'd%.0s' $(seq 1 100))/f.txt"
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 INPUT_LAYOUT=nested \
    INPUT_TARGET=x86_64-unknown-linux-gnu \
    INPUT_BINARIES=tool INPUT_FILES=sub 2>/dev/null; then
  fail "suffix-100 nested directory packaged"
fi
# A boundary-length binary is a file entry even when a checkout
# directory carries the same name: no trailing slash stores.
boundary_bin=$(printf 'b%.0s' $(seq 1 100))
mkdir -p "$tmp/work/target/release" "$tmp/work/$boundary_bin"
printf 'bin\n' > "$tmp/work/target/release/$boundary_bin"
chmod +x "$tmp/work/target/release/$boundary_bin"
run INPUT_NAME=tool INPUT_VERSION=1.2.3 INPUT_BINARIES="$boundary_bin"
tar -tzf "$tmp/work/tool-1.2.3.tar.gz" > "$tmp/list"
grep -qx "$boundary_bin" "$tmp/list" || fail "boundary binary in tarball"
run INPUT_NAME=tool INPUT_VERSION=1.2.3 INPUT_LAYOUT=nested \
  INPUT_BINARIES="$boundary_bin"
tar -tzf "$tmp/work/tool-1.2.3.tar.gz" > "$tmp/list"
grep -qx "tool-1.2.3/$boundary_bin" "$tmp/list" \
  || fail "nested boundary binary in tarball"
if run INPUT_NAME="$(printf 'n%.0s' $(seq 1 69))" INPUT_VERSION=1.2.3 \
    INPUT_TARGET=x86_64-unknown-linux-gnu \
    INPUT_LAYOUT=nested INPUT_BINARIES=tool INPUT_FILES=LICENSE 2>/dev/null; then
  fail "100-byte nested asset packaged"
fi
mkdir -p "$tmp/work/$(printf '\303\251%.0s' $(seq 1 50))"
printf 'x\n' > "$tmp/work/$(printf '\303\251%.0s' $(seq 1 50))/f.txt"
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 INPUT_BINARIES=tool \
    INPUT_TARGET=x86_64-unknown-linux-gnu \
    INPUT_FILES="$(printf '\303\251%.0s' $(seq 1 50))" 2>/dev/null; then
  fail "100-byte unicode directory packaged"
fi
printf 'x\n' > "$tmp/work/$(printf '\303\251%.0s' $(seq 1 60)).txt"
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 INPUT_BINARIES=tool \
    INPUT_TARGET=x86_64-unknown-linux-gnu \
    INPUT_FILES="$(printf '\303\251%.0s' $(seq 1 60)).txt" 2>/dev/null; then
  fail "unicode overlong top-level file packaged"
fi
# Implicit ancestors store as entries in nested layout and
# validate like explicit directories; flat layout stores no
# ancestor entry and accepts the same paths.
mkdir -p "$tmp/work/$(printf 'a%.0s' $(seq 1 100))/sub"
printf 'x\n' > "$tmp/work/$(printf 'a%.0s' $(seq 1 100))/f"
printf 'x\n' > "$tmp/work/$(printf 'a%.0s' $(seq 1 100))/sub/f"
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 INPUT_LAYOUT=nested \
    INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
    INPUT_FILES="$(printf 'a%.0s' $(seq 1 100))/f" 2>/dev/null; then
  fail "nested implicit ancestor packaged"
fi
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 INPUT_LAYOUT=nested \
    INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
    INPUT_FILES="$(printf 'a%.0s' $(seq 1 100))/sub/f" 2>/dev/null; then
  fail "nested deeper implicit ancestor packaged"
fi
if run INPUT_NAME=tool INPUT_VERSION=1.2.3 INPUT_LAYOUT=nested \
    INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
    INPUT_FILES="$(printf 'a%.0s' $(seq 1 100))/sub" 2>/dev/null; then
  fail "nested directory implicit ancestor packaged"
fi
run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
  INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
  INPUT_FILES="$(printf 'a%.0s' $(seq 1 100))/f"
# Short unicode names package in both layouts.
mkdir -p "$tmp/work/unishort"
printf 'x\n' > "$tmp/work/unishort/$(printf 'na\303\257ve.txt')"
run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
  INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
  INPUT_FILES=unishort
run INPUT_NAME=tool INPUT_VERSION=1.2.3 INPUT_LAYOUT=nested \
  INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
  INPUT_FILES=unishort
printf 'bin\n' > "$tmp/work/target/x86_64-unknown-linux-gnu/release/$(printf 't\303\266\303\266l')"
chmod +x "$tmp/work/target/x86_64-unknown-linux-gnu/release/$(printf 't\303\266\303\266l')"
run INPUT_NAME=tool INPUT_VERSION=1.2.3 \
  INPUT_TARGET=x86_64-unknown-linux-gnu \
  INPUT_BINARIES="$(printf 't\303\266\303\266l')" INPUT_FILES=LICENSE
# The asset bound covers the .tar.gz.sha256.asc suffix
# chain: 237 bytes packages, 238 fails before any write.
run INPUT_NAME="$(printf 'n%.0s' $(seq 1 206))" INPUT_VERSION=1.2.3 \
  INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
  INPUT_FILES=LICENSE
if run INPUT_NAME="$(printf 'n%.0s' $(seq 1 207))" INPUT_VERSION=1.2.3 \
    INPUT_TARGET=x86_64-unknown-linux-gnu INPUT_BINARIES=tool \
    INPUT_FILES=LICENSE 2>/dev/null; then
  fail "238-byte asset packaged"
fi
test ! -e "$tmp/work/$(printf 'n%.0s' $(seq 1 207))-1.2.3-x86_64-unknown-linux-gnu.tar.gz" \
  || fail "238-byte asset left a tarball"
# Stored ownership is normalized, not the runner's.
python3 -c '
import sys, tarfile
with tarfile.open(sys.argv[1], "r:gz") as tar:
    for member in tar.getmembers():
        assert member.uid == 0 and member.gid == 0, member.name
        assert member.uname == "" and member.gname == "", member.name
' "$tmp/work/tool-1.2.3-x86_64-unknown-linux-gnu.tar.gz" \
  || fail "tarball ownership not normalized"
# Folded paths compute once per entry, not per comparison:
# a python3 shim counts case-folding interpreter launches.
mkdir -p "$tmp/shim"
real_python3=$(command -v python3)
cat >"$tmp/shim/python3" <<EOF
#!/usr/bin/env bash
case "\$*" in *casefold*) echo fold >>"\$FOLD_LOG" ;; esac
exec $real_python3 "\$@"
EOF
chmod +x "$tmp/shim/python3"
many_bins=""; many_files=""
for i in 1 2 3 4 5 6; do
  printf 'bin\n' >"$tmp/work/target/x86_64-unknown-linux-gnu/release/tool$i"
  chmod +x "$tmp/work/target/x86_64-unknown-linux-gnu/release/tool$i"
  printf 'doc\n' >"$tmp/work/file$i.txt"
  many_bins="${many_bins}tool$i
"
  many_files="${many_files}file$i.txt
"
done
: >"$tmp/folds"
: >"$GITHUB_OUTPUT"
env -i PATH="$tmp/shim:$PATH" FOLD_LOG="$tmp/folds" \
  GITHUB_OUTPUT="$GITHUB_OUTPUT" WORKING_DIRECTORY="$tmp/work" \
  INPUT_NAME=tool INPUT_VERSION=1.2.3 \
  INPUT_TARGET=x86_64-unknown-linux-gnu \
  INPUT_BINARIES="$many_bins" INPUT_FILES="$many_files" \
  bash "$script_dir/release-package.sh" \
  || fail "many entries not packaged"
fold_count=$(awk 'END { print NR }' "$tmp/folds")
[ "$fold_count" -le 12 ] \
  || fail "folding launched $fold_count interpreters for 12 entries"
echo "release-package tests pass"
