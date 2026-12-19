#!/usr/bin/env bash
# Combined SHA256SUMS with a completeness gate: a skipped or
# cancelled build leg must never publish a partial release, so the
# asset count and checksum coverage are asserted before anything
# is signed, attested, or published.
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
mv() { run_sanitized command mv "$@"; }
sha256sum() { run_sanitized command sha256sum "$@"; }
shasum() { run_sanitized command shasum "$@"; }
grep() { run_sanitized command grep "$@"; }
chmod() { run_sanitized command chmod "$@"; }
python3() { run_sanitized command python3 "$@"; }
# Log lines never carry control characters: a crafted name
# cannot inject a workflow command into the log.
safe() { printf '%s' "$1" | tr '\000-\037\177' '?'; }

case "${WORKING_DIRECTORY-.}" in
  -|*[[:cntrl:]]*) echo "invalid working-directory input" >&2; exit 2 ;;
esac
cd -- "${WORKING_DIRECTORY-.}"
dir="${INPUT_DIRECTORY-dist}"
case "$dir" in
  ""|/*|..|../*|*/..|*/../*|-*|*/-*|*[[:space:]]*|*'#'*|*','*)
    echo "invalid directory input: $(safe "$dir")" >&2; exit 2 ;;
esac
contains_exact() {
  needle="$1"; shift
  for item in "$@"; do
    [ "$item" = "$needle" ] && return 0
  done
  return 1
}
fold_case() {
  python3 -c 'import sys, unicodedata; print(unicodedata.normalize("NFC", sys.argv[1].casefold()))' "$1"
}
# Asset names match the release naming rule: no leading dot or
# dash, no control characters, no glob characters.
validate_asset_basename() {
  # Signing appends .asc to the per-asset .sha256 name.
  if [ "${#1}" -gt 244 ]; then
    echo "invalid asset name: $(safe "$1") (too long for a .sha256.asc suffix chain)" >&2; exit 2
  fi
  case "$1" in
    ""|-*|.*|*.|*[!A-Za-z0-9._+-]*)
      echo "invalid asset name: $(safe "$1")" >&2; exit 2 ;;
  esac
  stem_upper=$(printf '%s' "${1%%.*}" | tr '[:lower:]' '[:upper:]')
  case "$stem_upper" in
    CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])
      echo "invalid asset name: $(safe "$1") (reserved Windows device name)" >&2; exit 2 ;;
  esac
  # Signature and checksum suffixes are lowercase: a .ASC or
  # .SHA256 name classifies folded but never validates.
  validate_folded=$(fold_case "$1")
  case "$validate_folded" in
    *.asc|*.sha256)
      case "$1" in
        *.asc|*.sha256) ;;
        *) echo "invalid asset name: $(safe "$1") (signature and checksum suffixes are lowercase)" >&2; exit 2 ;;
      esac ;;
  esac
  # The checksum file name is exact: a lowercase sha256sums
  # satisfies a case-insensitive filesystem test but is not
  # the canonical asset consumers fetch.
  case "$validate_folded" in
    sha256sums|sha256sums.asc)
      case "$1" in
        SHA256SUMS|SHA256SUMS.asc) ;;
        *) echo "invalid asset name: $(safe "$1") (the checksum file is named SHA256SUMS)" >&2; exit 2 ;;
      esac ;;
  esac
}
test -d "$dir" || { echo "directory $(safe "$dir") does not exist" >&2; exit 1; }
check_path="$dir"
while :; do
  case "$check_path" in
    */.) check_path="${check_path%/.}" ;;
    */) check_path="${check_path%/}" ;;
    *) break ;;
  esac
done
check_prefix=""
check_rest="$check_path"
while [ -n "$check_rest" ]; do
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
    echo "directory $(safe "$dir") crosses a symlinked directory" >&2; exit 1; }
done
cd -- "$dir"
# Outputs are regular files or absent, never a fifo, directory,
# symlink, or hardlink another file shares.
validate_output_file() {
  if [ -e "$1" ] || [ -L "$1" ]; then
    test ! -L "$1" && test -f "$1" || {
      echo "output $(safe "$1") is not a regular file" >&2; exit 1; }
    python3 -c 'import os,sys; sys.exit(0 if os.lstat(sys.argv[1]).st_nlink == 1 else 1)' "$1" || {
      echo "output $(safe "$1") is hardlinked" >&2; exit 1; }
  fi
}
validate_output_file SHA256SUMS
# Hidden entries never vanish silently: the asset directory
# holds exactly the release set.
shopt -s dotglob nullglob
for hidden_entry in .*; do
  case "$hidden_entry" in
    .|..) ;;
    *) echo "hidden entry $(safe "$hidden_entry") in $(safe "$dir"); refusing to checksum a partial set" >&2; exit 1 ;;
  esac
done
shopt -u dotglob
# No vanishing entries: a subdirectory or fifo in the asset
# directory is a set difference, not a skip.
non_regular=$(find . -mindepth 1 -maxdepth 1 ! -type f -print -quit)
test -z "$non_regular" || {
  echo "non-regular entry $(safe "$non_regular") in $(safe "$dir"); refusing to checksum a partial set" >&2; exit 1; }

case "${INPUT_ASSET_GLOB-*.tar.gz}" in
  '**')
    echo "invalid asset-glob input: $(safe "${INPUT_ASSET_GLOB-}") (a recursive ** component matches narrower than it reads)" >&2; exit 2 ;;
  ""|*/*|*[[:space:]]*|*[[:cntrl:]]*|*'$'*|*'`'*|*';'*|*'&'*|*'<'*|*'>'*)
    echo "invalid asset-glob input: $(safe "${INPUT_ASSET_GLOB-}") (a bare glob inside directory, no whitespace or shell metacharacters)" >&2; exit 2 ;;
esac
shopt -s nullglob
# The glob is the caller's asset pattern, expanded here on purpose.
# shellcheck disable=SC2206
assets=( ${INPUT_ASSET_GLOB-*.tar.gz} )
test "${#assets[@]}" -gt 0 || {
  echo "asset-glob $(safe "${INPUT_ASSET_GLOB-*.tar.gz}") matches no file" >&2; exit 1; }
while IFS= read -r extra; do
  extra=${extra#"${extra%%[![:space:]]*}"}; extra=${extra%"${extra##*[![:space:]]}"}
  [ -n "$extra" ] || continue
  case "$extra" in
    '**')
      echo "invalid extra-assets entry: $(safe "$extra") (a recursive ** component matches narrower than it reads)" >&2; exit 2 ;;
    */*) echo "invalid extra-assets entry: $(safe "$extra")" >&2; exit 2 ;;
  esac
  if [ -f "$extra" ]; then
    # A literal name names itself.
    extra_matched=("$extra")
  else
    case "$extra" in
      *[[:space:]]*|*[[:cntrl:]]*|*'$'*|*'`'*|*';'*|*'&'*|*'<'*|*'>'*)
        echo "invalid extra-assets entry: $(safe "$extra") (a glob entry holds no whitespace or shell metacharacters)" >&2; exit 2 ;;
    esac
    # Extra assets may be generated names (deb, rpm): a glob
    # entry expands here on purpose.
    # shellcheck disable=SC2206
    extra_matched=( $extra )
  fi
  test "${#extra_matched[@]}" -gt 0 || {
    echo "extra-assets entry $(safe "$extra") matches no file" >&2; exit 1; }
  for extra_file in "${extra_matched[@]}"; do
    validate_asset_basename "$extra_file"
    test -f "$extra_file" || {
      echo "extra asset $(safe "$extra_file") is not a regular file" >&2; exit 1; }
    if contains_exact "$extra_file" ${assets[@]+"${assets[@]}"}; then
      echo "duplicate asset entry: $(safe "$extra_file")" >&2; exit 1
    fi
    assets+=("$extra_file")
  done
done <<< "${INPUT_EXTRA_ASSETS:-}"
seen_folded=()
for asset in ${assets[@]+"${assets[@]}"}; do
  validate_asset_basename "$asset"
  test ! -L "$asset" || { echo "asset $(safe "$asset") is a symlink" >&2; exit 1; }
  test -f "$asset" || { echo "asset $(safe "$asset") is not a regular file" >&2; exit 1; }
  test -s "$asset" || { echo "asset $(safe "$asset") is empty" >&2; exit 1; }
  folded=$(fold_case "$asset")
  # Folded: a sha256sums primary would be overwritten by the
  # generated SHA256SUMS on a case-insensitive filesystem.
  case "$folded" in
    *.asc|*.sha256|sha256sums)
      echo "asset $(safe "$asset") is a signature or checksum, not a primary asset" >&2; exit 1 ;;
  esac
  if contains_exact "$folded" ${seen_folded[@]+"${seen_folded[@]}"}; then
    echo "duplicate asset entry: $(safe "$asset")" >&2; exit 1
  fi
  seen_folded+=("$folded")
done
test "${#assets[@]}" -gt 0 || {
  echo "no assets match $(safe "${INPUT_ASSET_GLOB-*.tar.gz}") in $(safe "$dir")" >&2; exit 1; }
test -n "${INPUT_EXPECTED_COUNT:-}" || {
  echo "expected-count input is empty; the exact asset count is required" >&2; exit 2; }
case "${INPUT_EXPECTED_COUNT}" in
  *[!0-9]*) echo "invalid expected-count input: $(safe "${INPUT_EXPECTED_COUNT}")" >&2; exit 2 ;;
esac
test "${#INPUT_EXPECTED_COUNT}" -le 9 || {
  echo "invalid expected-count input: $(safe "${INPUT_EXPECTED_COUNT}")" >&2; exit 2; }
test "${#assets[@]}" = "$((10#${INPUT_EXPECTED_COUNT}))" || {
  echo "expected $(safe "${INPUT_EXPECTED_COUNT}") assets, found ${#assets[@]}" >&2; exit 1; }
# Every regular entry classifies: a primary, its checksum or
# signature, SHA256SUMS, or its signature. Anything else is a
# vanishing entry and fails.
entries_file=$(mktemp)
find . -mindepth 1 -maxdepth 1 -type f -print0 > "$entries_file" || {
  echo "cannot list $dir; refusing to checksum a partial set" >&2; exit 1; }
while IFS= read -r -d '' entry; do
  entry_name="$(basename -- "$entry")"
  classified=0
  case "$entry_name" in
    SHA256SUMS|SHA256SUMS.asc) classified=1 ;;
  esac
  for asset in "${assets[@]}"; do
    case "$entry_name" in
      "$asset"|"$asset.sha256"|"$asset.asc"|"$asset.sha256.asc") classified=1 ;;
    esac
  done
  test "$classified" = "1" || {
    echo "entry $(safe "$entry_name") in $(safe "$dir") is not part of the release set" >&2; exit 1; }
done < "$entries_file"
rm -f "$entries_file"

checksum() {
  if type -P sha256sum > /dev/null 2>&1; then
    line=$(sha256sum -- "$1")
  else
    line=$(shasum -a 256 -- "$1")
  fi || { echo "cannot checksum $(safe "$1")" >&2; exit 1; }
  hash="${line%% *}"
  case "$hash" in
    *[!0-9a-f]*|"") echo "cannot checksum $(safe "$1")" >&2; exit 1 ;;
  esac
  if [ "${#hash}" -ne 64 ] || [ "$line" != "$hash  $1" ]; then
    echo "cannot checksum $(safe "$1")" >&2; exit 1
  fi
  printf '%s\n' "$line"
}

# Every existing checksum is validated, and every output path
# checked, before anything is written: a bad set leaves the
# directory exactly as found.
checksum_lines=()
rewrite_checksums=()
for asset in "${assets[@]}"; do
  validate_output_file "$asset.sha256"
  if [ -f "$asset.sha256" ]; then
    # Exactly one line naming exactly this asset: a copied line
    # for another file, or garbage beside a valid line, must not
    # satisfy coverage for an unverified asset.
    lines=$(grep -c '' -- "$asset.sha256" || true)
    test "$lines" = "1" || { echo "$(safe "$asset").sha256 must hold exactly one line" >&2; exit 1; }
    line=$(cat -- "$asset.sha256")
    parsed_line=$(printf '%s' "$line" | tr '\t' ' ')
    parsed_line="${parsed_line%$'\r'}"
    hash="${parsed_line%% *}"
    named="${parsed_line#"$hash"}"
    named="${named# }"
    named="${named# }"
    named="${named#\*}"
    case "$hash" in
      *[!0-9a-f]*|"") echo "$(safe "$asset").sha256 hash is not lowercase hex" >&2; exit 1 ;;
    esac
    test "${#hash}" = "64" || { echo "$(safe "$asset").sha256 hash is not 64 hex digits" >&2; exit 1; }
    test "$named" = "$asset" || { echo "$(safe "$asset").sha256 names $(safe "$named"), not $(safe "$asset")" >&2; exit 1; }
    actual_line=$(checksum "$asset")
    test "${actual_line%% *}" = "$hash" || {
      echo "$(safe "$asset").sha256 digest does not match $(safe "$asset")" >&2; exit 1; }
    # Canonical two-space form: a single-space or tab separator
    # is skipped as improperly formatted by shasum -c on macOS.
    # A non-canonical per-asset file is rewritten canonical, so
    # the set this step accepts is the set publish accepts.
    checksum_lines+=("$hash  $asset")
    # Canonical bytes exactly: a missing trailing newline or a
    # stray NUL rewrites like any non-canonical separator.
    printf '%s\n' "$hash  $asset" | cmp -s - "$asset.sha256" ||
      rewrite_checksums+=("$asset")
  else
    checksum_lines+=("$(checksum "$asset")")
    rewrite_checksums+=("$asset")
  fi
done
current_tmp=""
trap '[ -z "$current_tmp" ] || rm -f -- "$current_tmp"' EXIT
for asset in ${rewrite_checksums[@]+"${rewrite_checksums[@]}"}; do
  tmp_checksum=$(mktemp .sha256.XXXXXX)
  current_tmp="$tmp_checksum"
  checksum "$asset" > "$tmp_checksum"
  chmod 644 "$tmp_checksum"
  mv -- "$tmp_checksum" "$asset.sha256"
  current_tmp=""
done
tmp_sums=$(mktemp .SHA256SUMS.XXXXXX)
current_tmp="$tmp_sums"
printf '%s\n' "${checksum_lines[@]}" > "$tmp_sums"
chmod 644 "$tmp_sums"
mv -- "$tmp_sums" SHA256SUMS
current_tmp=""
if type -P sha256sum > /dev/null 2>&1; then
  sha256sum -c SHA256SUMS
else
  shasum -a 256 -c SHA256SUMS
fi
grep -Eq "^[0-9a-f]{64}  " SHA256SUMS || { echo "SHA256SUMS is malformed" >&2; exit 1; }
for asset in "${assets[@]}"; do
  found=0
  while IFS= read -r line; do
    line_hash="${line%% *}"
    [ "$line" = "$line_hash  $asset" ] && found=1
  done < SHA256SUMS
  test "$found" = "1" || { echo "$(safe "$asset") has no checksum entry" >&2; exit 1; }
done
