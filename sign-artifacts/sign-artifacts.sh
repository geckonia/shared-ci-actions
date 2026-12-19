#!/usr/bin/env bash
# Detached-sign release artifacts with the pinned signing subkey.
# The key secret holds only the subkey; primary secret material in
# the import fails the run.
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
gpg() { run_sanitized command gpg "$@"; }
mv() { run_sanitized command mv "$@"; }
chmod() { run_sanitized command chmod "$@"; }
mktemp() { run_sanitized command mktemp "$@"; }
python3() { run_sanitized command python3 "$@"; }
# Log lines never carry control characters: a crafted name
# cannot inject a workflow command into the log.
safe() { printf '%s' "$1" | tr '\000-\037\177' '?'; }
fail() {
  printf '::error::%s' "$*" | tr '\000-\037\177' '?' >&2
  printf '\n' >&2
  exit 1
}
# Signing is standard with no opt-out: a missing key fails.
[ -n "${GPG_PRIVATE_KEY:-}" ] \
  || fail "GPG_PRIVATE_KEY is not set; refusing to publish unsigned artifacts"
[ -n "${GPG_SIGNING_FINGERPRINT:-}" ] || fail "GPG_SIGNING_FINGERPRINT is not set; refusing to sign with an unpinned identity"
[ -n "${GPG_PASSPHRASE:-}" ] || fail "GPG_PASSPHRASE is not set; the signing subkey is passphrase-protected"
# Space-grouped and lowercase fingerprints name the same key.
GPG_SIGNING_FINGERPRINT=$(printf '%s' "$GPG_SIGNING_FINGERPRINT" | tr -d ' \t' | tr 'a-f' 'A-F')
[[ $GPG_SIGNING_FINGERPRINT =~ ^[0-9A-F]{40}$ ]] \
  || fail "GPG_SIGNING_FINGERPRINT is not a 40-hex-digit fingerprint"
[ -n "${SIGN_FILES:-}" ] || fail "files is empty"
fold_case() {
  python3 -c 'import sys, unicodedata; print(unicodedata.normalize("NFC", sys.argv[1].casefold()))' "$1"
}

case "${WORKING_DIRECTORY-.}" in
  -|*[[:cntrl:]]*) echo "invalid working-directory input" >&2; exit 2 ;;
esac
cd -- "${WORKING_DIRECTORY-.}"
shopt -s dotglob nullglob
files=()
while IFS= read -r pattern; do
  pattern=${pattern#"${pattern%%[![:space:]]*}"}; pattern=${pattern%"${pattern##*[![:space:]]}"}
  [ -n "$pattern" ] || continue
  case "$pattern" in
    /*|..|../*|*/..|*/../*) fail "files entry escapes the working directory: $pattern" ;;
    '**'|'**/'*|*/'**'|*/'**/'*)
      fail "files entry holds a recursive ** component, which matches narrower than it reads: $pattern" ;;
  esac
  matched=0
  if [ -f "$pattern" ]; then
    # A literal path names itself.
    files+=("$pattern"); matched=1
  elif case "$pattern" in *[[:space:]]*|*'$'*|*'`'*|*';'*|*'&'*|*'<'*|*'>'*) true ;; *) false ;; esac; then
    fail "files entry is a glob with whitespace or shell metacharacters: $pattern"
  else
    # Globs expand here by design.
    # shellcheck disable=SC2206
    for f in $pattern; do
      case "$f" in
        /*|..|../*|*/..|*/../*)
          fail "files entry matched a path outside the working directory: $f" ;;
      esac
      [ -f "$f" ] || fail "files entry matched a non-regular file: $f"
      files+=("$f"); matched=1
    done
  fi
  [ "$matched" = 1 ] || fail "files entry matched no file: $pattern"
done <<<"$SIGN_FILES"
[ "${#files[@]}" -gt 0 ] || fail "files names no file"
# Matched paths normalize before any comparison: ./foo and foo
# are one file, and a ./ spelling never bypasses the duplicate
# or output-collision guards.
normalize_relative_path() {
  normalized_path="$1"
  while :; do
    case "$normalized_path" in
      *//*) normalized_path="${normalized_path//\/\///}" ;;
      ./*) normalized_path="${normalized_path#./}" ;;
      */./*) normalized_path="${normalized_path//\/.\///}" ;;
      *) break ;;
    esac
  done
  printf '%s' "$normalized_path"
}
normalized_files=()
for f in "${files[@]}"; do
  normalized="$(normalize_relative_path "$f")"
  case "$normalized" in
    /*) fail "files entry escapes the working directory: $f" ;;
  esac
  normalized_files+=("$normalized")
done
files=("${normalized_files[@]}")
# Signed names follow the release naming rule, and a symlink is
# never signed in place of its target. Duplicates sign once.
unique_files=()
unique_folded_files=()
for f in "${files[@]}"; do
  case "$f" in
    *[[:space:]]*|*[[:cntrl:]]*|*'#'*|*','*)
      fail "artifact path holds whitespace, control characters, #, or comma: $f" ;;
  esac
  base_name=$(basename -- "$f")
  # The signature appends .asc to this name; an .asc input
  # is skipped, so it only fits its own name.
  case "$base_name" in
    *.asc)
      if [ "${#base_name}" -gt 255 ]; then
        fail "invalid artifact name: $f (too long)"
      fi ;;
    *)
      if [ "${#base_name}" -gt 251 ]; then
        fail "invalid artifact name: $f (too long for a .asc suffix)"
      fi ;;
  esac
  case "$base_name" in
    ""|-*|.*|*.|*[!A-Za-z0-9._+-]*)
      fail "invalid artifact name: $f" ;;
  esac
  stem_upper=$(printf '%s' "${base_name%%.*}" | tr '[:lower:]' '[:upper:]')
  case "$stem_upper" in
    CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])
      fail "invalid artifact name: $f (reserved Windows device name)" ;;
  esac
  folded_base=$(fold_case "$base_name")
  case "$folded_base" in
    *.asc|*.sha256)
      case "$base_name" in
        *.asc|*.sha256) ;;
        *) fail "invalid artifact name: $f (signature and checksum suffixes are lowercase)" ;;
      esac ;;
  esac
  case "$folded_base" in
    sha256sums|sha256sums.asc)
      case "$base_name" in
        SHA256SUMS|SHA256SUMS.asc) ;;
        *) fail "invalid artifact name: $f (the checksum file is named SHA256SUMS)" ;;
      esac ;;
  esac
  [ ! -L "$f" ] || fail "artifact is a symlink: $f"
  [ -s "$f" ] || fail "artifact is empty: $f"
  # Every parent component counts: signing through a symlinked
  # directory writes the signature outside the workspace.
  check_prefix=""
  check_rest="$f"
  case "$check_rest" in
    /*) check_prefix="/"; check_rest="${check_rest#/}" ;;
  esac
  while [ -n "$check_rest" ]; do
    case "$check_rest" in
      */*) check_part="${check_rest%%/*}"; check_rest="${check_rest#*/}" ;;
      *) check_part="$check_rest"; check_rest="" ;;
    esac
    if [ -z "$check_prefix" ] || [ "$check_prefix" = "/" ]; then
      check_prefix="$check_prefix$check_part"
    else
      check_prefix="$check_prefix/$check_part"
    fi
    [ ! -L "$check_prefix" ] || fail "artifact crosses a symlinked directory: $f"
  done
  # Fold once per path; both pairwise loops reuse the cache.
  folded_f=$(fold_case "$f")
  duplicate=0
  prior_index=0
  while [ "$prior_index" -lt "${#unique_files[@]}" ]; do
    if [ "${unique_files[$prior_index]}" = "$f" ]; then
      duplicate=1
    elif [ "${unique_folded_files[$prior_index]}" = "$folded_f" ]; then
      fail "case-folded duplicate artifact: $f"
    fi
    prior_index=$((prior_index + 1))
  done
  if [ "$duplicate" != 1 ]; then
    unique_files+=("$f")
    unique_folded_files+=("$folded_f")
  fi
done
files=("${unique_files[@]}")
folded_files=("${unique_folded_files[@]}")

GNUPGHOME=$(mktemp -d); export GNUPGHOME
current_tmp=""
trap 'gpgconf --homedir "$GNUPGHOME" --kill agent 2>/dev/null || true; rm -rf "$GNUPGHOME"; [ -z "$current_tmp" ] || rm -f -- "$current_tmp"' EXIT
chmod 700 "$GNUPGHOME"
printf '%s' "$GPG_PRIVATE_KEY" | gpg --batch --import
unset GPG_PRIVATE_KEY
# The fingerprint must be the one usable signing subkey, and no
# usable primary secret may be present: field 15 of the
# --with-colons record is `#` for a stub, field 12 carries
# capabilities. Exactly one key: an unfiltered secret keyring
# export is a misprovisioned secret, never a wider trust set.
if ! gpg --batch --list-secret-keys --with-colons | awk -F: -v now="$(date +%s)" -v fpr="$GPG_SIGNING_FINGERPRINT" '
  /^sec:/ { secs++; if ($15 != "#") primary_secret=1; subkey=0; primary_usable=($2 != "r" && $2 != "e" && ($7 == "" || $7 + 0 > now + 0)); next }
  /^ssb:/ { subkey=1; caps=$12; strong=($4 == 22 || (($4 == 1 || $4 == 2 || $4 == 3) && $3 + 0 >= 3072) || ($4 == 19 && $3 + 0 >= 256)); if ($15 != "#") secret_subkeys++; usable=(primary_usable && strong && $15 != "#" && $2 != "r" && $2 != "e" && ($7 == "" || $7 + 0 > now + 0)); next }
  /^fpr:/ && subkey && usable && index(caps, "s") && $10 == fpr { found=1 }
  END { exit(!(found && !primary_secret && secs == 1 && secret_subkeys == 1)) }'; then
  fail "GPG_SIGNING_FINGERPRINT $GPG_SIGNING_FINGERPRINT is not the one signing subkey in the imported key, or the imported key holds primary secret material or extra keys"
fi
# Exactly one public key too: an appended unrelated public key
# is a misprovisioned secret, matching publish.
if ! gpg --batch --list-keys --with-colons |
    awk -F: '/^pub:/ { pubs++ } END { exit(!(pubs == 1)) }'; then
  fail "GPG_PRIVATE_KEY holds more than one key"
fi
# The subkey is passphrase-protected: a probe signature with
# an empty passphrase must fail, or the provisioned passphrase
# masks an unprotected secret.
if printf '' | gpg --batch --yes --pinentry-mode loopback \
    --passphrase-fd 0 --detach-sign --armor \
    --local-user "$GPG_SIGNING_FINGERPRINT" \
    -o "$GNUPGHOME/probe.asc" /dev/null 2>/dev/null; then
  fail "signing subkey is not passphrase-protected"
fi
echo "signing with the pinned subkey"
# Every output is validated before anything is signed: a bad
# output on the last file never leaves earlier files re-signed,
# and a generated .asc never overwrites an input file through
# a case-folded name.
seen_outputs=()
file_index=0
while [ "$file_index" -lt "${#files[@]}" ]; do
  f="${files[$file_index]}"
  folded_f="${folded_files[$file_index]}"
  file_index=$((file_index + 1))
  case "$folded_f" in
    *.asc)
      case "$f" in
        *.asc) continue ;;
        *) fail "signature name is not lowercase .asc: $f" ;;
      esac ;;
  esac
  folded_output=$(fold_case "$f.asc")
  for prior_output in ${seen_outputs[@]+"${seen_outputs[@]}"}; do
    [ "$prior_output" != "$folded_output" ] \
      || fail "signature outputs collide case-folded: $f.asc"
  done
  seen_outputs+=("$folded_output")
  other_index=0
  while [ "$other_index" -lt "${#files[@]}" ]; do
    other="${files[$other_index]}"
    if [ "$other" != "$f.asc" ] &&
       [ "${folded_files[$other_index]}" = "$folded_output" ]; then
      fail "signature output $f.asc collides case-folded with input $other"
    fi
    other_index=$((other_index + 1))
  done
  if [ -e "$f.asc" ] || [ -L "$f.asc" ]; then
    [ ! -L "$f.asc" ] && [ -f "$f.asc" ] || fail "signature output is not a regular file: $f.asc"
    python3 -c 'import os,sys; sys.exit(0 if os.lstat(sys.argv[1]).st_nlink == 1 else 1)' "$f.asc" \
      || fail "signature output is hardlinked: $f.asc"
  fi
done
# The digest algorithm is pinned to what publish accepts: a
# key preference never mints a signature verification refuses.
sign_args=(--batch --yes --pinentry-mode loopback --detach-sign --armor --digest-algo SHA256 --local-user "$GPG_SIGNING_FINGERPRINT")
signed=0
for f in "${files[@]}"; do
  case "$f" in
    *.asc) echo "skipping signature file $(safe "$f")"; continue ;;
  esac
  # Sign beside the file under a fresh temp name, then move: a
  # failed sign leaves a pre-existing signature untouched, and
  # no planted path can redirect the signature write. The
  # passphrase is fed fresh per file: a pipe delivers its bytes
  # exactly once.
  if [ -e "$f.asc" ] || [ -L "$f.asc" ]; then
    [ ! -L "$f.asc" ] && [ -f "$f.asc" ] || fail "signature output is not a regular file: $f.asc"
    python3 -c 'import os,sys; sys.exit(0 if os.lstat(sys.argv[1]).st_nlink == 1 else 1)' "$f.asc" \
      || fail "signature output is hardlinked: $f.asc"
  fi
  tmp_dir=$(dirname -- "$f")
  case "$tmp_dir" in
    -*) tmp_dir="./$tmp_dir" ;;
  esac
  tmp_sig=$(mktemp "$tmp_dir/.sign-artifacts.XXXXXX")
  current_tmp="$tmp_sig"
  printf '%s' "$GPG_PASSPHRASE" | gpg "${sign_args[@]}" --passphrase-fd 0 -o "$tmp_sig" -- "$f"
  chmod 644 "$tmp_sig"
  mv -- "$tmp_sig" "$f.asc"
  current_tmp=""
  [ -f "$f.asc" ] && [ ! -L "$f.asc" ] || fail "signature was not produced: $f.asc"
  signed=$((signed + 1))
  echo "signed $(safe "$f")"
done
[ "$signed" -gt 0 ] || fail "files named only signature files; nothing was signed"
