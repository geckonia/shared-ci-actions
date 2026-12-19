#!/usr/bin/env bash
# Package one release leg: optional build command, then the named
# binaries and files into <name>-<version>-<target>.tar.gz with a
# per-asset .sha256. A missing binary or file fails the step; a
# partial tarball never ships.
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
find() { run_sanitized command find "$@"; }
tar() { run_sanitized command tar "$@"; }
cp() { run_sanitized command cp "$@"; }
mv() { run_sanitized command mv "$@"; }
mkdir() { run_sanitized command mkdir "$@"; }
chmod() { run_sanitized command chmod "$@"; }
sha256sum() { run_sanitized command sha256sum "$@"; }
shasum() { run_sanitized command shasum "$@"; }
python3() { run_sanitized command python3 "$@"; }
# Log lines never carry control characters: a crafted name
# cannot inject a workflow command into the log.
safe() { printf '%s' "$1" | tr '\000-\037\177' '?'; }

case "${WORKING_DIRECTORY-.}" in
  -|*[[:cntrl:]]*) echo "invalid working-directory input" >&2; exit 2 ;;
esac
cd -- "${WORKING_DIRECTORY-.}"

name="${INPUT_NAME:-}"
version="${INPUT_VERSION:-}"
target="${INPUT_TARGET:-}"
layout="${INPUT_LAYOUT-flat}"
version_prefix="${INPUT_VERSION_PREFIX:-}"
case "$version_prefix" in
  *[!A-Za-z0-9._+-]*|-*|.*|*.)
    echo "invalid version-prefix input: $(safe "$version_prefix")" >&2; exit 2 ;;
esac
case "$name" in
  ""|*[!A-Za-z0-9._+-]*)
    echo "invalid name input: $(safe "$name")" >&2; exit 2 ;;
esac
case "$target" in
  *[!a-z0-9._-]*|-*|.*|*.) echo "invalid target input: $(safe "$target") (a lowercase target triple)" >&2; exit 2 ;;
esac
case "$name" in
  -*|.*|*.) echo "invalid name input: $(safe "$name")" >&2; exit 2 ;;
esac
if ! [[ "$version" =~ ^(0|[1-9][0-9]*)[.](0|[1-9][0-9]*)[.](0|[1-9][0-9]*)(-(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)([.](0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*)?$ ]]; then
  echo "version $(safe "$version") is not a bare X.Y.Z version" >&2; exit 2
fi
case "${INPUT_BINARY_DIR:-}" in
  /*|..|../*|*/..|*/../*) echo "invalid binary-dir input: $(safe "${INPUT_BINARY_DIR:-}")" >&2; exit 2 ;;
esac
case "$layout" in
  flat|nested) ;;
  *) echo "invalid layout input: $(safe "$layout") (want flat or nested)" >&2; exit 2 ;;
esac

fold_case() {
  python3 -c 'import sys, unicodedata; print(unicodedata.normalize("NFC", sys.argv[1].casefold()))' "$1"
}
# Tar entries extract on Windows too: no colon, comma, or
# reserved device name in any component, and no trailing dot
# or space a Windows extractor would strip into a collision.
validate_tar_path() {
  tar_rest="$1"
  while :; do
    case "$tar_rest" in
      */*) tar_part="${tar_rest%%/*}"; tar_rest="${tar_rest#*/}" ;;
      *) tar_part="$tar_rest"; tar_rest="" ;;
    esac
    case "$tar_part" in
      ""|.|..|*:*|*','*|*'<'*|*'>'*|*'"'*|*'|'*|*'?'*|*'*'*|*\\*|' '*|*' '|*.)
        echo "invalid tar entry name: $(safe "$1")" >&2; exit 1 ;;
    esac
    tar_stem="${tar_part%%.*}"
    while [ "$tar_stem" != "${tar_stem% }" ]; do
      tar_stem="${tar_stem% }"
    done
    tar_upper=$(printf '%s' "$tar_stem" | tr '[:lower:]' '[:upper:]')
    tar_upper="${tar_upper//¹/1}"
    tar_upper="${tar_upper//²/2}"
    tar_upper="${tar_upper//³/3}"
    case "$tar_upper" in
      CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9]|CONIN\$|CONOUT\$|CLOCK\$)
        echo "invalid tar entry name: $(safe "$1") (reserved Windows device name)" >&2; exit 1 ;;
    esac
    [ -n "$tar_rest" ] || break
  done
}
# Every component counts: a symlinked parent packages binaries
# from outside the checkout exactly like a symlinked final
# directory. Trailing /. and / name the same directory.
check_no_symlink_components() {
  check_path="$1"
  while :; do
    case "$check_path" in
      */.) check_path="${check_path%/.}" ;;
      */) check_path="${check_path%/}" ;;
      *) break ;;
    esac
  done
  case "$check_path" in
    ""|".") return 0 ;;
  esac
  check_prefix=""
  check_rest="$check_path"
  while :; do
    case "$check_rest" in
      */*) check_part="${check_rest%%/*}"; check_rest="${check_rest#*/}" ;;
      *) check_part="$check_rest"; check_rest="" ;;
    esac
    if [ -z "$check_prefix" ]; then
      check_prefix="$check_part"
    else
      check_prefix="$check_prefix/$check_part"
    fi
    test ! -L "$check_prefix" || {
      echo "$(safe "$2") $(safe "$1") crosses a symlinked directory" >&2; exit 1; }
    [ -n "$check_rest" ] || break
  done
}

binary_dir="${INPUT_BINARY_DIR:-}"
if [ -z "$binary_dir" ]; then
  if [ -n "$target" ]; then
    binary_dir="target/$target/release"
  else
    binary_dir="target/release"
  fi
fi
case "$binary_dir" in
  ""|*[[:cntrl:]]*) echo "invalid binary-dir input: $(safe "$binary_dir")" >&2; exit 2 ;;
esac
check_no_symlink_components "$binary_dir" "binary-dir"
if [ -n "${INPUT_BUILD_COMMAND:-}" ]; then
  TARGET="$target" VERSION="$version" bash -c "$INPUT_BUILD_COMMAND"
fi
# The build runs arbitrary commands; the path is checked again
# before anything is copied out of it.
check_no_symlink_components "$binary_dir" "binary-dir"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
root="$stage"
asset="${name}-${version_prefix}${version}"
if [ -n "$target" ]; then
  asset="${asset}-${target}"
fi
# The generated name is a tar entry and an asset basename: a
# dotted name with a reserved stem (aux.txt-1.2.3) fails here,
# not at publish.
validate_tar_path "$asset"
validate_tar_path "$asset.tar.gz"
python3 -c 'import os, sys; sys.exit(0 if len(os.fsencode(sys.argv[1])) <= 237 else 1)' "$asset" || {
  echo "generated asset name too long: $(safe "$asset")" >&2; exit 1; }
if [ "$layout" = "nested" ]; then
  root="$stage/$asset"
  mkdir -p "$root"
fi

binaries=()
folded_binaries=()
while IFS= read -r bin; do
  bin=${bin#"${bin%%[![:space:]]*}"}; bin=${bin%"${bin##*[![:space:]]}"}
  [ -n "$bin" ] || continue
  case "$bin" in
    */*|*[[:space:]]*|*[[:cntrl:]]*|-*|.*|*'*'*|*'?'*|*'['*|*']'*|*'{'*|*'}'*|*\\*)
      echo "invalid binaries entry: $(safe "$bin")" >&2; exit 2 ;;
  esac
  file="$bin"
  case "$target" in
    *windows*) file="${bin}.exe" ;;
  esac
  validate_tar_path "$file"
  test ! -L "$binary_dir/$file" || { echo "binary $(safe "$binary_dir")/$(safe "$file") is a symlink" >&2; exit 1; }
  test -f "$binary_dir/$file" || { echo "binary $(safe "$binary_dir")/$(safe "$file") does not exist" >&2; exit 1; }
  test -s "$binary_dir/$file" || { echo "binary $(safe "$binary_dir")/$(safe "$file") is empty" >&2; exit 1; }
  case "$target" in
    *windows*) ;;
    *) test -x "$binary_dir/$file" || {
         echo "binary $(safe "$binary_dir")/$(safe "$file") is not executable" >&2; exit 1; } ;;
  esac
  folded_file=$(fold_case "$file")
  for prior_folded in ${folded_binaries[@]+"${folded_binaries[@]}"}; do
    if [ "$prior_folded" = "$folded_file" ]; then
      echo "duplicate binaries entry: $(safe "$bin")" >&2; exit 1
    fi
  done
  cp -- "$binary_dir/$file" "$root/"
  binaries+=("$file")
  folded_binaries+=("$folded_file")
done <<< "${INPUT_BINARIES:-}"
test "${#binaries[@]}" -gt 0 || { echo "binaries input is empty" >&2; exit 2; }

entries=("${binaries[@]}")
entries_folded=("${folded_binaries[@]}")
tar_folded=("${folded_binaries[@]}")
tar_folded_is_dir=()
for entry in "${binaries[@]}"; do
  tar_folded_is_dir+=(0)
done
# Folded collision, ancestor-aware: a file entry and a path
# under its folded name extract-collide file-versus-directory
# on case-folding filesystems; a directory and its children do
# not.
check_folded_collision() {
  collision_folded="$1"; collision_is_dir="$2"; collision_name="$3"
  collision_index=0
  while [ "$collision_index" -lt "${#tar_folded[@]}" ]; do
    prior_folded="${tar_folded[$collision_index]}"
    if [ "$prior_folded" = "$collision_folded" ]; then
      echo "files entry $(safe "$collision_name") collides case-folded with an earlier entry" >&2; exit 1
    fi
    case "$collision_folded" in
      "$prior_folded"/*)
        if [ "${tar_folded_is_dir[$collision_index]}" = "0" ]; then
          echo "files entry $(safe "$collision_name") collides case-folded with an earlier entry" >&2; exit 1
        fi ;;
    esac
    case "$prior_folded" in
      "$collision_folded"/*)
        if [ "$collision_is_dir" = "0" ]; then
          echo "files entry $(safe "$collision_name") collides case-folded with an earlier entry" >&2; exit 1
        fi ;;
    esac
    collision_index=$((collision_index + 1))
  done
}
while IFS= read -r path; do
  path=${path#"${path%%[![:space:]]*}"}; path=${path%"${path##*[![:space:]]}"}
  [ -n "$path" ] || continue
  case "$path" in
    /*|..|../*|*/..|*/../*|.|./|./*|*//*|*[[:cntrl:]]*|.*|*/.*|*'*'*|*'?'*|*'['*|*']'*|*'{'*|*'}'*|*\\*|*','*)
      echo "invalid files entry: $(safe "$path")" >&2; exit 2 ;;
  esac
  case "$path" in
    -*) echo "invalid files entry: $(safe "$path")" >&2; exit 2 ;;
    */./*|*/.|*/|' '*|*' '|*' /'*|*'/ '*) echo "invalid files entry: $(safe "$path")" >&2; exit 2 ;;
  esac
  validate_tar_path "$path"
  test -e "$path" || { echo "files entry $(safe "$path") does not exist" >&2; exit 1; }
  if [ ! -f "$path" ] && [ ! -d "$path" ]; then
    echo "files entry $(safe "$path") is not a regular file or directory" >&2; exit 1
  fi
  if [ -f "$path" ]; then
    test -s "$path" || { echo "files entry $(safe "$path") is empty" >&2; exit 1; }
  fi
  if [ -d "$path" ] && [ -z "$(find "$path" -mindepth 1 -print -quit)" ]; then
    echo "files entry $(safe "$path") is an empty directory" >&2; exit 1
  fi
  check_no_symlink_components "$path" "files entry"
  if [ -d "$path" ] && [ -n "$(find "$path" ! -type f ! -type d ! -type l -print -quit)" ]; then
    echo "files entry $(safe "$path") contains a non-regular file" >&2; exit 1
  fi
  # Case-folded, ancestor-aware collision check: macOS and
  # Windows runners fold case, and a directory plus a file under
  # it would duplicate tar entries.
  folded=$(fold_case "$path")
  prior_index=0
  while [ "$prior_index" -lt "${#entries[@]}" ]; do
    prior="${entries[$prior_index]}"
    prior_folded="${entries_folded[$prior_index]}"
    case "$folded" in
      "$prior_folded"|"$prior_folded"/*)
        echo "files entry $(safe "$path") collides with $(safe "$prior")" >&2; exit 1 ;;
    esac
    case "$prior_folded" in
      "$folded"/*)
        echo "files entry $(safe "$path") collides with $(safe "$prior")" >&2; exit 1 ;;
    esac
    prior_index=$((prior_index + 1))
  done
  if [ -d "$path" ] && [ -n "$(find "$path" -type l -print -quit)" ]; then
    echo "files entry $(safe "$path") contains a symlink" >&2; exit 1
  fi
  # Directory contents fold too: man/Tool.1 beside man/tool.1
  # extract-collides on case-folding filesystems.
  if [ -d "$path" ]; then
    entries_file=$(mktemp)
    find "$path" -print0 > "$entries_file" || {
      echo "cannot list files entry $(safe "$path")" >&2; exit 1; }
    while IFS= read -r -d '' tar_entry; do
      case "$tar_entry" in
        *[[:cntrl:]]*|' '*|*' '|*' /'*|*'/ '*|*/.*|*'*'*|*'?'*|*'['*|*']'*|*'{'*|*'}'*|*\\*|*','*)
          echo "files entry $(safe "$path") contains an invalid name: $(safe "$tar_entry")" >&2; exit 1 ;;
      esac
      validate_tar_path "$tar_entry"
      stored="$tar_entry"
      if [ "$layout" = "nested" ]; then stored="$asset/$tar_entry"; fi
      # Tar stores directory entries with a trailing slash;
      # the stored name is what length-validates.
      if [ -d "$tar_entry" ]; then stored="$stored/"; fi
      python3 -c 'import os, sys; p = os.fsencode(sys.argv[1]); ok = len(p) <= 100 or any(len(p[:i]) <= 155 and 1 <= len(p[i + 1:]) <= 100 for i, c in enumerate(p) if c == 47); sys.exit(0 if ok else 1)' "$stored" || {
        echo "tar entry path too long for ustar: $(safe "$stored")" >&2; exit 1; }
      if [ -d "$tar_entry" ] && [ -z "$(find "$tar_entry" -mindepth 1 -print -quit)" ]; then
        echo "files entry $(safe "$path") contains an empty directory: $(safe "$tar_entry")" >&2; exit 1
      fi
      if [ -f "$tar_entry" ]; then
        test -s "$tar_entry" || {
          echo "files entry $(safe "$path") contains an empty file: $(safe "$tar_entry")" >&2; exit 1; }
      fi
      entry_folded=$(fold_case "$tar_entry")
      entry_is_dir=0
      if [ -d "$tar_entry" ]; then entry_is_dir=1; fi
      check_folded_collision "$entry_folded" "$entry_is_dir" "$tar_entry"
      tar_folded+=("$entry_folded")
      tar_folded_is_dir+=("$entry_is_dir")
    done < "$entries_file"
    rm -f "$entries_file"
  else
    entry_folded="$folded"
    check_folded_collision "$entry_folded" 0 "$path"
    tar_folded+=("$entry_folded")
    tar_folded_is_dir+=(0)
  fi
  mkdir -p -- "$root/$(dirname -- "$path")"
  cp -R -- "$path" "$root/$path"
  entries+=("$path")
  entries_folded+=("$folded")
done <<< "${INPUT_FILES:-}"

# Ustar entry paths fit the format: BSD tar silently omits a
# long entry and still exits zero, so length validates first.
validate_ustar_entry() {
  python3 -c 'import os, sys; p = os.fsencode(sys.argv[1]); ok = len(p) <= 100 or any(len(p[:i]) <= 155 and 1 <= len(p[i + 1:]) <= 100 for i, c in enumerate(p) if c == 47); sys.exit(0 if ok else 1)' "$1" || {
    echo "tar entry path too long for ustar: $(safe "$1")" >&2; exit 1; }
}
for entry in "${entries[@]}"; do
  stored="$entry"
  if [ "$layout" = "nested" ]; then
    stored="$asset/$entry"
    # Nested tar recurses from the asset root, so implicit
    # ancestor directories store as entries too.
    ancestor="$entry"
    while case "$ancestor" in */*) true ;; *) false ;; esac; do
      ancestor="${ancestor%/*}"
      validate_ustar_entry "$asset/$ancestor/"
    done
  fi
  # The staged entry decides the trailing slash: a binary name
  # can match a checkout directory that is not in the tarball.
  if [ -L "$root/$entry" ]; then
    echo "staged entry $(safe "$entry") is a symlink" >&2; exit 1
  elif [ -d "$root/$entry" ]; then
    stored="$stored/"
  elif [ ! -f "$root/$entry" ]; then
    echo "staged entry $(safe "$entry") is not a regular file or directory" >&2; exit 1
  fi
  validate_ustar_entry "$stored"
done
if [ "$layout" = "nested" ]; then validate_ustar_entry "$asset/"; fi
# Tar modes do not follow the caller umask.
chmod -R a+rX,go-w,a-st "$stage"
out="${asset}.tar.gz"
for output in "$out" "$out.sha256"; do
  if [ -e "$output" ] || [ -L "$output" ]; then
    test ! -L "$output" && test -f "$output" || {
      echo "output $(safe "$output") is not a regular file" >&2; exit 1; }
    python3 -c 'import os,sys; sys.exit(0 if os.lstat(sys.argv[1]).st_nlink == 1 else 1)' "$output" || {
      echo "output $(safe "$output") is hardlinked" >&2; exit 1; }
  fi
done
# Entries ride a -T list, never tar arguments: BSD tar reads
# an @-leading argument as an mtree specification. The tarball
# writes to a temp name first, so a failed tar leaves no
# partial asset behind.
tmp_out=$(mktemp .release-package.XXXXXX)
entry_list=""
trap 'rm -rf "$stage"; rm -f "$tmp_out"; [ -z "$entry_list" ] || rm -f "$entry_list"' EXIT
if [ "$layout" = "nested" ]; then
  COPYFILE_DISABLE=1 tar --format ustar --owner=0 --group=0 --numeric-owner -czf "$tmp_out" -C "$stage" "$asset"
else
  entry_list=$(mktemp)
  printf '%s\n' "${entries[@]}" > "$entry_list"
  COPYFILE_DISABLE=1 tar --format ustar --owner=0 --group=0 --numeric-owner -czf "$tmp_out" -C "$stage" -T "$entry_list"
  rm -f "$entry_list"
fi
# The stored entry set is the validated set: a tar that
# omits an entry and still exits zero fails here, before
# the asset name exists.
expected_list=$(mktemp)
actual_list=$(mktemp)
trap 'rm -rf "$stage"; rm -f "$tmp_out" "$expected_list" "$actual_list"; [ -z "$entry_list" ] || rm -f "$entry_list"' EXIT
if [ "$layout" = "nested" ]; then
  find "$stage/$asset" -print0 > "$actual_list" || {
    echo "cannot list staged tree" >&2; exit 1; }
  while IFS= read -r -d '' staged; do
    rel="${staged#"$stage"/}"
    if [ -d "$staged" ]; then rel="$rel/"; fi
    printf '%s\n' "$rel" >> "$expected_list"
  done < "$actual_list"
else
  for entry in "${entries[@]}"; do
    if [ -d "$root/$entry" ]; then
      find "$root/$entry" -print0 > "$actual_list" || {
        echo "cannot list staged tree" >&2; exit 1; }
      while IFS= read -r -d '' staged; do
        rel="${staged#"$root"/}"
        if [ -d "$staged" ]; then rel="$rel/"; fi
        printf '%s\n' "$rel" >> "$expected_list"
      done < "$actual_list"
    else
      printf '%s\n' "$entry" >> "$expected_list"
    fi
  done
fi
# Member names read as stored bytes: tar listings escape
# non-ASCII names under LC_ALL=C and would never compare
# equal to the expected set.
python3 -c '
import os, sys, tarfile
with tarfile.open(sys.argv[1], "r:gz") as tar:
    for member in tar.getmembers():
        name = member.name
        if member.isdir() and not name.endswith("/"):
            name += "/"
        os.write(1, os.fsencode(name) + b"\n")
' "$tmp_out" > "$actual_list" || {
  echo "cannot list the written tarball" >&2; exit 1; }
sort -o "$expected_list" "$expected_list"
sort -o "$actual_list" "$actual_list"
cmp -s "$expected_list" "$actual_list" || {
  echo "tarball entry set differs from the validated set" >&2
  python3 -c '
import sys
expected = open(sys.argv[1], "rb").read().splitlines()
actual = open(sys.argv[2], "rb").read().splitlines()
from collections import Counter
for name in sorted((Counter(expected) - Counter(actual)).elements())[:10]:
    print("missing:", repr(name), file=sys.stderr)
for name in sorted((Counter(actual) - Counter(expected)).elements())[:10]:
    print("extra:", repr(name), file=sys.stderr)
' "$expected_list" "$actual_list"
  exit 1; }
rm -f "$expected_list" "$actual_list"
chmod 644 "$tmp_out"
# Both outputs move only after both exist: a checksum
# failure leaves no tarball without its .sha256.
tmp_sum=$(mktemp .release-package.XXXXXX)
trap 'rm -rf "$stage"; rm -f "$tmp_out" "$tmp_sum"; [ -z "$entry_list" ] || rm -f "$entry_list"' EXIT
if type -P sha256sum > /dev/null 2>&1; then
  digest=$(sha256sum -- "$tmp_out" | awk '{print $1}') || {
    echo "cannot checksum the tarball" >&2; exit 1; }
else
  digest=$(shasum -a 256 -- "$tmp_out" | awk '{print $1}') || {
    echo "cannot checksum the tarball" >&2; exit 1; }
fi
case "$digest" in
  *[!0-9a-f]*|"") echo "cannot checksum the tarball" >&2; exit 1 ;;
esac
[ "${#digest}" -eq 64 ] || { echo "cannot checksum the tarball" >&2; exit 1; }
printf '%s  %s\n' "$digest" "$out" > "$tmp_sum"
chmod 644 "$tmp_sum"
mv -- "$tmp_out" "$out"
mv -- "$tmp_sum" "$out.sha256"
echo "asset=$out" >> "${GITHUB_OUTPUT:-/dev/stdout}"
