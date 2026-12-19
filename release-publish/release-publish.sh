#!/usr/bin/env bash
# Create or recover the GitHub release for a tag. Assets ride the
# create call, not a later upload: gh creates as a draft, uploads,
# then publishes, which is the only sequence an immutable release
# accepts. Recovery: a published release with the exact intended
# set and digests is left alone; any other published set fails;
# a draft is updated in place in draft mode and recreated in
# publish mode; a mutable asset-less leftover is recreated.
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
gpg() { run_sanitized command gpg "$@"; }
cp() { run_sanitized command cp "$@"; }
find() { run_sanitized command find "$@"; }
jq() { run_sanitized command jq "$@"; }
awk() { run_sanitized command awk "$@"; }
python3() { run_sanitized command python3 "$@"; }
sha256sum() { run_sanitized command sha256sum "$@"; }
shasum() { run_sanitized command shasum "$@"; }
# Log lines never carry control characters: a crafted name
# cannot inject a workflow command into the log.
safe() { printf '%s' "$1" | tr '\000-\037\177' '?'; }

working_directory="${WORKING_DIRECTORY-.}"
case "$working_directory" in
  ""|*[[:cntrl:]]*|*'*'*|*'?'*|*'['*|*']'*|*'{'*|*'}'*|*\\*|*'+('*|*'@('*|*'!('*|*'#'*|'!'*|*'/!'*|' '*|*' '|*' /'*|*'/ '*|'~'*|*','*)
    echo "invalid working-directory input: $(safe "$working_directory")" >&2; exit 2 ;;
esac
case "$working_directory" in
  ..|../*|*/..|*/../*)
    echo "invalid working-directory input: $(safe "$working_directory")" >&2; exit 2 ;;
esac
case "$working_directory" in
  -*)
    echo "invalid working-directory input: $(safe "$working_directory")" >&2; exit 2 ;;
esac
while :; do
  case "$working_directory" in
    /) break ;;
    /.) working_directory="/" ;;
    ./*) working_directory="${working_directory#./}" ;;
    *//*) working_directory="${working_directory//\/\///}" ;;
    */./*) working_directory="${working_directory//\/.\///}" ;;
    */.) working_directory="${working_directory%/.}" ;;
    */) working_directory="${working_directory%/}" ;;
    *) break ;;
  esac
done
test -n "$working_directory" || working_directory="."
cd -- "$working_directory"

tag="${INPUT_TAG:-}"
repo="${INPUT_REPOSITORY:-}"
mode="${INPUT_MODE-publish}"
test -n "$tag" || { echo "tag input is empty" >&2; exit 2; }
# The tag names a release version, validated before any work:
# a malformed tag never reaches attestation or gh.
[[ $tag =~ ^v?(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)(\.(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*)?$ ]] || {
  echo "invalid tag input: $(safe "$tag") (want vX.Y.Z or X.Y.Z, prerelease allowed)" >&2; exit 2; }
test -n "$repo" || { echo "repository input is empty" >&2; exit 2; }
if [ "${VALIDATE_ONLY:-false}" = "true" ] &&
   [ "${INPUT_TOKEN_PRESENT:-true}" != "true" ]; then
  echo "token input is empty" >&2; exit 2
fi
if [ "${VALIDATE_ONLY:-false}" != "true" ] || [ "$mode" = "undraft" ]; then
  test -n "${GH_TOKEN:-}" || { echo "token input is empty" >&2; exit 1; }
fi
case "$mode" in
  publish|draft|undraft) ;;
  *) echo "invalid mode input: $(safe "$mode") (want publish, draft, or undraft)" >&2; exit 2 ;;
esac
case "${VALIDATE_ONLY:-false}" in
  true|false) ;;
  *) echo "invalid VALIDATE_ONLY value: $(safe "${VALIDATE_ONLY:-}")" >&2; exit 2 ;;
esac
case "$repo" in
  *[!A-Za-z0-9_./-]*|*..*|/*|*/|*//*) echo "invalid repository input: $(safe "$repo")" >&2; exit 2 ;;
esac
case "$repo" in
  */*/*) echo "invalid repository input: $(safe "$repo") (want owner/name)" >&2; exit 2 ;;
  */*) ;;
  *) echo "invalid repository input: $(safe "$repo") (want owner/name)" >&2; exit 2 ;;
esac
repo_owner="${repo%%/*}"
repo_name="${repo#*/}"
case "$repo_owner" in
  ""|.*|-*|*-|*.*) echo "invalid repository input: $(safe "$repo")" >&2; exit 2 ;;
esac
case "$repo_name" in
  ""|.|..|-*|*.) echo "invalid repository input: $(safe "$repo")" >&2; exit 2 ;;
esac
case "$tag" in
  *[!A-Za-z0-9_.-]*|*..*|-*|.*|HEAD|FETCH_HEAD|ORIG_HEAD|MERGE_HEAD)
    echo "invalid tag input: $(safe "$tag")" >&2; exit 2 ;;
esac
case "${INPUT_TITLE:-}" in
  *[[:cntrl:]]*|-*|[[:space:]]*|*[[:space:]])
    echo "invalid title input" >&2; exit 2 ;;
esac
case "${INPUT_SIGNER_WORKFLOW:-}" in
  "") ;;
  *[!A-Za-z0-9_./-]*|*..*|/*|*/|*//*|-*|*/-*)
    echo "invalid signer-workflow input: $(safe "${INPUT_SIGNER_WORKFLOW:-}")" >&2; exit 2 ;;
  */*/*) ;;
  *)
    echo "invalid signer-workflow input: $(safe "${INPUT_SIGNER_WORKFLOW:-}") (want owner/repo/path)" >&2; exit 2 ;;
esac
if [ "$mode" != "undraft" ] && [ -n "${INPUT_SIGNER_WORKFLOW:-}" ]; then
  echo "signer-workflow applies to undraft mode only" >&2; exit 2
fi
# Attestation is standard: subject-path is required outside
# undraft, where each primary asset's attestation is verified
# against the repository before the draft publishes.
if [ "$mode" != "undraft" ]; then
  test -n "${INPUT_SUBJECT_PATH:-}" || {
    echo "subject-path input is empty; attestation is required" >&2; exit 2; }
fi
case "${INPUT_PRERELEASE-auto}" in
  auto|true|false) ;;
  *) echo "invalid prerelease input: $(safe "${INPUT_PRERELEASE:-}") (want auto, true, or false)" >&2; exit 2 ;;
esac

test -n "${INPUT_GPG_PUBLIC_KEY:-}" || {
  echo "::error::gpg-public-key input is empty; signatures cannot be verified" >&2; exit 1; }
test -n "${INPUT_GPG_SIGNING_FINGERPRINT:-}" || {
  echo "::error::gpg-signing-fingerprint input is empty" >&2; exit 1; }
# Space-grouped and lowercase fingerprints name the same key.
INPUT_GPG_SIGNING_FINGERPRINT=$(printf '%s' "$INPUT_GPG_SIGNING_FINGERPRINT" |
  tr -d ' \t' | tr 'a-f' 'A-F')
case "$INPUT_GPG_SIGNING_FINGERPRINT" in
  *[!0-9A-F]*)
    echo "::error::gpg-signing-fingerprint is not a 40-hex-digit fingerprint" >&2; exit 1 ;;
esac
test "${#INPUT_GPG_SIGNING_FINGERPRINT}" = "40" || {
  echo "::error::gpg-signing-fingerprint is not a 40-hex-digit fingerprint" >&2; exit 1; }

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
# Signature and checksum suffixes classify case-folded: a
# .ASC or .SHA256 name is never a primary asset.
is_signature_or_checksum() {
  case "$(fold_case "$1")" in
    *.asc|*.sha256|sha256sums|*/sha256sums) return 0 ;;
    *) return 1 ;;
  esac
}
# Asset names are plain file names: no leading dot or dash, no
# control characters, and no glob characters, so a name can never
# expand to a different file in attestation or a later glob.
validate_asset_basename() {
  if [ "${#1}" -gt 255 ]; then
    echo "invalid asset name: $(safe "$1") (too long)" >&2; exit 2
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
validate_asset_path() {
  # A # anywhere reaches gh as its filename#label syntax. A ..
  # component escapes the working directory, including one a
  # .* glob component matched.
  case "$1" in
    ..|../*|*/..|*/../*)
      echo "invalid asset path: $(safe "$1")" >&2; exit 2 ;;
  esac
  case "$1" in
    ""|/*|-*|'~'*|*[[:cntrl:]]*|*'*'*|*'?'*|*'['*|*']'*|*'{'*|*'}'*|*\\*|*'+('*|*'@('*|*'!('*|*'#'*|'!'*|*'/!'*|' '*|*' '|*' /'*|*'/ '*|*','*)
      echo "invalid asset path: $(safe "$1")" >&2; exit 2 ;;
  esac
  validate_asset_basename "$(basename -- "$1")"
}
file_digest() {
  if type -P sha256sum > /dev/null 2>&1; then
    digest=$(sha256sum -- "$1" | awk '{print $1}')
  else
    digest=$(shasum -a 256 -- "$1" | awk '{print $1}')
  fi || { echo "::error::cannot checksum $(safe "$1")" >&2; exit 1; }
  case "$digest" in
    *[!0-9a-f]*|"") echo "::error::cannot checksum $(safe "$1")" >&2; exit 1 ;;
  esac
  [ "${#digest}" -eq 64 ] || {
    echo "::error::cannot checksum $(safe "$1")" >&2; exit 1; }
  printf '%s' "$digest"
}
# Checksums are standard: SHA256SUMS is present, canonical, and
# covers exactly the primary assets with matching digests, and
# every per-asset .sha256 names its primary with a matching
# digest. Signed garbage checksums never publish.
# Canonical checksum text ends with a newline and holds no
# NUL or CR byte: the signed bytes are the parsed bytes.
assert_canonical_checksum_file() {
  python3 -c 'import sys; data = open(sys.argv[1], "rb").read(); sys.exit(0 if data.endswith(b"\n") and b"\0" not in data and b"\r" not in data else 1)' "$1" || {
    echo "::error::$(safe "$2") is not canonical checksum text" >&2; exit 1; }
}
validate_checksums_in() {
  checksum_dir="$1"; shift
  test ! -L "$checksum_dir/SHA256SUMS" && test -f "$checksum_dir/SHA256SUMS" || {
    echo "::error::asset set holds no SHA256SUMS; refusing to publish without checksum coverage" >&2; exit 1; }
  assert_canonical_checksum_file "$checksum_dir/SHA256SUMS" SHA256SUMS
  covered=()
  while IFS= read -r checksum_line || [ -n "$checksum_line" ]; do
    checksum_hash="${checksum_line%% *}"
    case "$checksum_hash" in
      *[!0-9a-f]*|"")
        echo "::error::SHA256SUMS holds a malformed line" >&2; exit 1 ;;
    esac
    test "${#checksum_hash}" = "64" || {
      echo "::error::SHA256SUMS holds a malformed line" >&2; exit 1; }
    checksum_name="${checksum_line#"$checksum_hash  "}"
    test "$checksum_line" = "$checksum_hash  $checksum_name" || {
      echo "::error::SHA256SUMS line for $(safe "$checksum_name") is not canonical" >&2; exit 1; }
    validate_asset_basename "$checksum_name"
    contains_exact "$checksum_name" "$@" || {
      echo "::error::SHA256SUMS names $(safe "$checksum_name"), not a primary asset" >&2; exit 1; }
    if contains_exact "$checksum_name" ${covered[@]+"${covered[@]}"}; then
      echo "::error::SHA256SUMS lists $(safe "$checksum_name") twice" >&2; exit 1
    fi
    test "$(file_digest "$checksum_dir/$checksum_name")" = "$checksum_hash" || {
      echo "::error::SHA256SUMS digest for $(safe "$checksum_name") does not match the asset" >&2; exit 1; }
    covered+=("$checksum_name")
  done < "$checksum_dir/SHA256SUMS"
  for primary_name in "$@"; do
    contains_exact "$primary_name" ${covered[@]+"${covered[@]}"} || {
      echo "::error::SHA256SUMS does not cover $(safe "$primary_name")" >&2; exit 1; }
  done
  shopt -s dotglob nullglob
  for per_asset in "$checksum_dir"/*.sha256; do
    per_base="$(basename -- "$per_asset")"
    per_primary="${per_base%.sha256}"
    contains_exact "$per_primary" "$@" || {
      echo "::error::$(safe "$per_base") is an orphan checksum" >&2; exit 1; }
    test ! -L "$per_asset" && test -f "$per_asset" || {
      echo "::error::$(safe "$per_base") is not a regular file" >&2; exit 1; }
    assert_canonical_checksum_file "$per_asset" "$per_base"
    test "$(grep -c '' -- "$per_asset" || true)" = "1" || {
      echo "::error::$(safe "$per_base") must hold exactly one line" >&2; exit 1; }
    per_line="$(cat -- "$per_asset")"
    per_hash="${per_line%% *}"
    test "$per_line" = "$per_hash  $per_primary" || {
      echo "::error::$(safe "$per_base") does not canonically name $(safe "$per_primary")" >&2; exit 1; }
    test "$(file_digest "$checksum_dir/$per_primary")" = "$per_hash" || {
      echo "::error::$(safe "$per_base") digest does not match $(safe "$per_primary")" >&2; exit 1; }
  done
}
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
# Release asset names from the API: duplicates, empty names,
# slashes, and control characters always fail. Strict mode also
# applies the asset naming rule, for a set about to publish.
validate_release_names() {
  jq -e '(.assets | type) == "array" and
    (.isDraft | type) == "boolean" and
    (.isImmutable | type) == "boolean" and
    (.isPrerelease | type) == "boolean" and
    (.name == null or (.name | type) == "string") and
    all(.assets[]; (.name | type) == "string")' <<<"$1" > /dev/null || {
    echo "::error::release asset metadata is malformed" >&2; exit 1; }
  if jq -e '.assets[] | select((.name | type) != "string" or
      (.name | length) == 0 or
      (.name | test("^[-]|[\u0000-\u001f\u007f/]")))' <<<"$1" > /dev/null; then
    echo "::error::release holds an asset with an invalid name" >&2; exit 1
  fi
  if jq -e '(.assets | map(.name) | length) !=
      (.assets | map(.name) | unique | length)' <<<"$1" > /dev/null; then
    echo "::error::release holds duplicate asset names" >&2; exit 1
  fi
  if [ "$2" = "strict" ] && jq -e '.assets[] | select(
      (.name | test("^[-.]|\\.$|[^A-Za-z0-9._+-]|(?i)^(con|prn|aux|nul|com[0-9]|lpt[0-9])(\\.|$)")) or
      ((.name | test("(?i)\\.(asc|sha256)$")) and
       (.name | test("\\.(asc|sha256)$") | not)) or
      ((.name | ascii_downcase | test("^sha256sums(\\.asc)?$")) and
       (.name | test("^SHA256SUMS(\\.asc)?$") | not)))' <<<"$1" > /dev/null; then
    echo "::error::release holds an asset name outside the naming rule" >&2; exit 1
  fi
  if [ "$2" = "strict" ] && jq -e '(.assets | map(.name | ascii_downcase) | length) !=
      (.assets | map(.name | ascii_downcase) | unique | length)' <<<"$1" > /dev/null; then
    echo "::error::release holds case-folded duplicate asset names" >&2; exit 1
  fi
}
verify_signatures_in() {
  verify_dir="$1"
  GNUPGHOME="$(mktemp -d)"
  export GNUPGHOME
  if ! printf '%s' "$INPUT_GPG_PUBLIC_KEY" | gpg --batch --import 2>/dev/null; then
    echo "::error::gpg-public-key does not import" >&2
    gpgconf --homedir "$GNUPGHOME" --kill agent 2>/dev/null || true; rm -rf "$GNUPGHOME"; exit 1
  fi
  # The public-key input holds no secret material: a
  # misprovisioned private key is caught, never imported into
  # the release runner as a signing identity.
  if gpg --batch --list-secret-keys --with-colons 2>/dev/null |
      awk -F: '/^(sec|ssb):/ && $15 != "#" { found=1 } END { exit(!found) }'; then
    echo "::error::gpg-public-key holds secret key material" >&2
    gpgconf --homedir "$GNUPGHOME" --kill agent 2>/dev/null || true; rm -rf "$GNUPGHOME"; exit 1
  fi
  primary_fpr=$(gpg --batch --list-keys --with-colons |
    awk -F: '/^fpr:/ { print $10; exit }')
  # Exactly one key: an unfiltered keyring export is a
  # misprovisioned secret, never a wider trust set.
  if ! gpg --batch --list-keys --with-colons | awk -F: -v now="$(date +%s)" -v fpr="$INPUT_GPG_SIGNING_FINGERPRINT" '
    /^pub:/ { pubs++; subkey=0; primary_usable=($2 != "r" && $2 != "e" && ($7 == "" || $7 + 0 > now + 0)); next }
    /^sub:/ { subkey=1; caps=$12; strong=($4 == 22 || (($4 == 1 || $4 == 2 || $4 == 3) && $3 + 0 >= 3072) || ($4 == 19 && $3 + 0 >= 256)); usable=(primary_usable && strong && $2 != "r" && $2 != "e" && ($7 == "" || $7 + 0 > now + 0)); next }
    /^fpr:/ && subkey && usable && index(caps, "s") && $10 == fpr { found=1 }
    END { exit(!(found && pubs == 1)) }'; then
    echo "::error::gpg-public-key must hold exactly one key with the pinned signing subkey" >&2
    gpgconf --homedir "$GNUPGHOME" --kill agent 2>/dev/null || true; rm -rf "$GNUPGHOME"; exit 1
  fi
  subkey_created=$(gpg --batch --list-keys --with-colons |
    awk -F: -v fpr="$INPUT_GPG_SIGNING_FINGERPRINT" \
      '/^sub:/ { created = $6 } /^fpr:/ && $10 == fpr { print created; exit }')
  case "$subkey_created" in
    ""|*[!0-9]*)
      echo "::error::pinned signing subkey carries no creation time" >&2
      gpgconf --homedir "$GNUPGHOME" --kill agent 2>/dev/null || true; rm -rf "$GNUPGHOME"; exit 1 ;;
  esac
  shopt -s dotglob nullglob
  signature_count=0
  for signed in "$verify_dir"/*.asc; do
    signature_count=$((signature_count + 1))
    test ! -L "$signed" && test -f "$signed" || {
      echo "::error::signature $(safe "$signed") is not a regular file" >&2
      gpgconf --homedir "$GNUPGHOME" --kill agent 2>/dev/null || true; rm -rf "$GNUPGHOME"; exit 1; }
    test ! -L "${signed%.asc}" && test -f "${signed%.asc}" || {
      echo "::error::signed file $(safe "${signed%.asc}") is not a regular file" >&2
      gpgconf --homedir "$GNUPGHOME" --kill agent 2>/dev/null || true; rm -rf "$GNUPGHOME"; exit 1; }
    awk '
      !seen && NF { seen=1; if ($0 != "-----BEGIN PGP SIGNATURE-----") bad=1 }
      /^-----BEGIN PGP SIGNATURE-----$/ { begins++ }
      /^-----END PGP SIGNATURE-----$/ { ends++; ended=1; next }
      ended && NF { trailing=1 }
      END { exit(!(!bad && begins == 1 && ends == 1 && !trailing)) }' "$signed" || {
      echo "::error::signature $(safe "$signed") is not exactly one armored signature block" >&2
      gpgconf --homedir "$GNUPGHOME" --kill agent 2>/dev/null || true; rm -rf "$GNUPGHOME"; exit 1; }
    status=$(gpg --batch --status-fd 1 --verify "$signed" "${signed%.asc}" 2>/dev/null) || status=""
    # Status fields parse anchored: UID text on GOODSIG lines is
    # key-controlled and can spell a VALIDSIG line. Only a
    # binary signature (class 00) with a SHA-2 hash binds the
    # exact bytes.
    if ! printf '%s\n' "$status" | awk -v fpr="$INPUT_GPG_SIGNING_FINGERPRINT" -v primary="$primary_fpr" -v now="$(date +%s)" -v created="$subkey_created" '
      $1 == "[GNUPG:]" && $2 == "VALIDSIG" {
        valid++
        if ($3 != fpr || $12 != primary || $11 != "00" ||
            $5 + 0 > now + 300 || $5 + 0 < created - 300 ||
            ($10 + 0 != 8 && $10 + 0 != 9 && $10 + 0 != 10)) bad=1
        next }
      $1 == "[GNUPG:]" && ($2 == "BADSIG" || $2 == "ERRSIG" ||
        $2 == "EXPSIG" || $2 == "EXPKEYSIG" || $2 == "REVKEYSIG" ||
        $2 == "KEYEXPIRED" || $2 == "KEYREVOKED") { bad=1 }
      END { exit(!(valid == 1 && !bad)) }'; then
      echo "::error::signature $(safe "$signed") does not verify against the pinned subkey" >&2
      gpgconf --homedir "$GNUPGHOME" --kill agent 2>/dev/null || true; rm -rf "$GNUPGHOME"; exit 1
    fi
  done
  test "$signature_count" -gt 0 || {
    echo "::error::no signatures to verify in $(safe "$verify_dir")" >&2
    gpgconf --homedir "$GNUPGHOME" --kill agent 2>/dev/null || true; rm -rf "$GNUPGHOME"; exit 1; }
  gpgconf --homedir "$GNUPGHOME" --kill agent 2>/dev/null || true; rm -rf "$GNUPGHOME"
  unset GNUPGHOME
}
if [ "$mode" != "undraft" ] && [ -n "${INPUT_EXPECTED_COUNT:-}" ]; then
  echo "expected-count applies to undraft mode only" >&2; exit 2
fi
if { [ "$mode" = "undraft" ] || [ "${VALIDATE_ONLY:-false}" = "true" ]; } &&
   { [ -n "${INPUT_EXPECTED_DIGESTS:-}" ] ||
     [ -n "${INPUT_ATTESTATION_BUNDLE:-}" ] ||
     [ -n "${INPUT_SOURCE_DIGEST:-}" ]; }; then
  echo "expected digests and the attestation bundle apply to the publish run only" >&2; exit 2
fi
# The tag resolves to a commit, peeling annotated tags however
# deeply nested; anything else fails.
resolve_tag_commit() {
  tag_object=$(gh api "repos/${repo}/git/ref/tags/${tag}" \
    --jq '[.object.type, .object.sha] | @tsv')
  peel=0
  while :; do
    case "$tag_object" in
      *$'\t'*) ;;
      *) echo "::error::tag $(safe "$tag") ref carries no object" >&2; exit 1 ;;
    esac
    tag_object_type="${tag_object%%$'\t'*}"
    tag_object_sha="${tag_object#*$'\t'}"
    case "$tag_object_sha" in
      *[!0-9a-f]*|"") echo "::error::tag $(safe "$tag") ref carries no commit SHA" >&2; exit 1 ;;
    esac
    test "${#tag_object_sha}" = "40" || {
      echo "::error::tag $(safe "$tag") ref carries no commit SHA" >&2; exit 1; }
    case "$tag_object_type" in
      commit) printf '%s' "$tag_object_sha"; return ;;
      tag)
        peel=$((peel + 1))
        test "$peel" -le 10 || {
          echo "::error::tag $(safe "$tag") does not peel to a commit" >&2; exit 1; }
        tag_object=$(gh api "repos/${repo}/git/tags/${tag_object_sha}" \
          --jq '[.object.type, .object.sha] | @tsv') ;;
      *) echo "::error::tag $(safe "$tag") names a $(safe "$tag_object_type"), not a commit" >&2; exit 1 ;;
    esac
  done
}
# The tag still names the verified commit immediately before a
# mutation: a force-move during verification never publishes.
assert_tag_at() {
  resolved_tag=$(resolve_tag_commit)
  test "$resolved_tag" = "$1" || {
    echo "::error::tag $(safe "$tag") moved during verification; refusing to mutate the release" >&2; exit 1; }
}
if [ "$mode" = "undraft" ]; then
  # Title and prerelease are asserted against the draft: what
  # publishes is what the caller named, never draft metadata
  # nobody checked.
  test -z "${INPUT_SUBJECT_PATH:-}" || {
    echo "subject-path does not apply to undraft mode; attestation is verified per primary asset" >&2; exit 2; }
  case "${INPUT_ASSETS:-}" in
    ""|"dist/*") ;;
    *) echo "assets does not apply to undraft mode; the draft asset set is verified as published" >&2; exit 2 ;;
  esac
  info="$(gh release view "$tag" --repo "$repo" --json isDraft,isImmutable,isPrerelease,name,assets,databaseId)" || {
    echo "::error::release $(safe "$tag") could not be read; undraft publishes an existing draft" >&2; exit 1; }
  # An exact published release verifies the same way and is
  # left alone: a rerun after a successful undraft succeeds.
  was_draft=$(jq -r .isDraft <<<"$info")
  test "$(jq -r '.assets | length' <<<"$info")" != "0" || {
    echo "::error::release $(safe "$tag") draft has no assets; refusing to publish it empty" >&2; exit 1; }
  validate_release_names "$info" strict
  jq -e --arg title "${INPUT_TITLE:-}" '(.name // "") == $title' <<<"$info" > /dev/null || {
    echo "::error::draft title differs from the title input; refusing to publish" >&2; exit 1; }
  want_prerelease=false
  if [ "${INPUT_PRERELEASE-auto}" = "true" ] ||
     { [ "${INPUT_PRERELEASE-auto}" = "auto" ] &&
       ! [[ "${tag#v}" =~ ^[0-9]+[.][0-9]+[.][0-9]+$ ]]; }; then
    want_prerelease=true
  fi
  test "$(jq -r .isPrerelease <<<"$info")" = "$want_prerelease" || {
    echo "::error::draft prerelease flag differs; refusing to publish" >&2; exit 1; }
  # The signing standard applies to the draft set too: every
  # non-signature asset carries its .asc, or nothing publishes.
  test -n "${INPUT_EXPECTED_COUNT:-}" || {
    echo "expected-count input is empty; undraft requires the exact draft asset count" >&2; exit 2; }
  case "${INPUT_EXPECTED_COUNT}" in
    *[!0-9]*) echo "invalid expected-count input: $(safe "${INPUT_EXPECTED_COUNT}")" >&2; exit 2 ;;
  esac
  test "${#INPUT_EXPECTED_COUNT}" -le 9 || {
    echo "invalid expected-count input: $(safe "${INPUT_EXPECTED_COUNT}")" >&2; exit 2; }
  test "$(jq -r '.assets | length' <<<"$info")" = "$((10#${INPUT_EXPECTED_COUNT}))" || {
    echo "::error::draft holds $(jq -r '.assets | length' <<<"$info") assets, expected ${INPUT_EXPECTED_COUNT}" >&2; exit 1; }
  if jq -e '.assets[] | select((.size | type) != "number" or .size <= 0)' <<<"$info" > /dev/null; then
    echo "::error::draft holds an empty or unsized asset; refusing to publish" >&2; exit 1
  fi
  draft_asset_list=()
  draft_folded=()
  while IFS= read -r draft_asset; do
    folded_name="$(fold_case "$draft_asset")"
    if contains_exact "$folded_name" ${draft_folded[@]+"${draft_folded[@]}"}; then
      echo "::error::draft holds case-folded duplicate asset names" >&2; exit 1
    fi
    draft_folded+=("$folded_name")
    draft_asset_list+=("$draft_asset")
  done <<< "$(jq -r '.assets[].name' <<<"$info")"
  unsigned=0
  for draft_asset in "${draft_asset_list[@]}"; do
    case "$draft_asset" in
      *.asc)
        contains_exact "${draft_asset%.asc}" "${draft_asset_list[@]}" || {
          echo "::error::draft signature $(safe "$draft_asset") is an orphan" >&2; exit 1; } ;;
      *)
        unsigned=1
        contains_exact "$draft_asset.asc" "${draft_asset_list[@]}" || {
          echo "::error::draft asset $(safe "$draft_asset") has no $(safe "$draft_asset").asc signature; refusing to publish unsigned" >&2; exit 1; } ;;
    esac
  done
  test "$unsigned" = "1" || {
    echo "::error::release $(safe "$tag") draft holds only signatures; refusing to publish" >&2; exit 1; }
  # Verify the draft signatures over the downloaded bytes, not
  # their presence in the asset list. Every downloaded entry
  # counts: a directory, fifo, or symlink is a set difference.
  download_dir=$(mktemp -d)
  trap 'rm -rf "$download_dir"' EXIT
  gh release download "$tag" --repo "$repo" --dir "$download_dir"
  downloaded_list=()
  entries_file=$(mktemp)
  find "$download_dir" -mindepth 1 -maxdepth 1 -print0 > "$entries_file" || {
    echo "::error::cannot list downloaded draft assets" >&2; exit 1; }
  while IFS= read -r -d '' downloaded_entry; do
    downloaded_name="$(basename -- "$downloaded_entry")"
    validate_asset_basename "$downloaded_name"
    test ! -L "$downloaded_entry" && test -f "$downloaded_entry" || {
      echo "::error::downloaded draft entry $(safe "$downloaded_name") is not a regular file" >&2; exit 1; }
    downloaded_list+=("$downloaded_name")
  done < "$entries_file"
  rm -f "$entries_file"
  test "${#downloaded_list[@]}" = "${#draft_asset_list[@]}" || {
    echo "::error::downloaded draft assets differ from the viewed set" >&2; exit 1; }
  for draft_asset in "${draft_asset_list[@]}"; do
    contains_exact "$draft_asset" ${downloaded_list[@]+"${downloaded_list[@]}"} || {
      echo "::error::downloaded draft assets differ from the viewed set" >&2; exit 1; }
    # Downloaded bytes bind to the viewed metadata: size and
    # digest both match, or the verified set is not the set the
    # metadata checks described.
    viewed_size=$(jq -r --arg n "$draft_asset" \
      '.assets[] | select(.name == $n) | .size' <<<"$info")
    viewed_digest=$(jq -r --arg n "$draft_asset" \
      '.assets[] | select(.name == $n) | .digest // empty' <<<"$info")
    test -n "$viewed_digest" || {
      echo "::error::draft asset $(safe "$draft_asset") carries no digest; refusing name-only verification" >&2; exit 1; }
    downloaded_size=$(python3 -c 'import os,sys; print(os.path.getsize(sys.argv[1]))' \
      "$download_dir/$draft_asset")
    test "$downloaded_size" = "$viewed_size" || {
      echo "::error::downloaded draft asset $(safe "$draft_asset") size differs from the viewed set" >&2; exit 1; }
    test "sha256:$(file_digest "$download_dir/$draft_asset")" = "$viewed_digest" || {
      echo "::error::downloaded draft asset $(safe "$draft_asset") digest differs from the viewed set" >&2; exit 1; }
  done
  verify_signatures_in "$download_dir"
  draft_primaries=()
  for draft_asset in "${draft_asset_list[@]}"; do
    is_signature_or_checksum "$draft_asset" ||
      draft_primaries+=("$draft_asset")
  done
  test "${#draft_primaries[@]}" -gt 0 || {
    echo "::error::draft holds no primary asset; refusing to publish" >&2; exit 1; }
  validate_checksums_in "$download_dir" "${draft_primaries[@]}"
  # Attestation is verified, never assumed from draft creation:
  # every primary asset carries provenance for this repository
  # at the tag ref and the commit the tag names now, and for
  # the signer workflow when pinned. A force-moved tag fails.
  source_digest=$(resolve_tag_commit)
  for draft_primary in "${draft_primaries[@]}"; do
    if [ -n "${INPUT_SIGNER_WORKFLOW:-}" ]; then
      gh attestation verify "$download_dir/$draft_primary" --repo "$repo" \
        --source-ref "refs/tags/$tag" --source-digest "$source_digest" \
        --signer-workflow "$INPUT_SIGNER_WORKFLOW" > /dev/null || {
        echo "::error::draft asset $(safe "$draft_primary") carries no attestation for $(safe "$repo") from $(safe "$INPUT_SIGNER_WORKFLOW"); refusing to publish unattested" >&2; exit 1; }
    else
      gh attestation verify "$download_dir/$draft_primary" --repo "$repo" \
        --source-ref "refs/tags/$tag" --source-digest "$source_digest" \
        > /dev/null || {
        echo "::error::draft asset $(safe "$draft_primary") carries no attestation for $(safe "$repo"); refusing to publish unattested" >&2; exit 1; }
    fi
  done
  if [ "${VALIDATE_ONLY:-false}" = "true" ]; then
    exit 0
  fi
  # Re-view immediately before publishing: the set verified is
  # the set that publishes, metadata included.
  final_info="$(gh release view "$tag" --repo "$repo" --json isDraft,isImmutable,isPrerelease,name,assets,databaseId)"
  viewed_subset=$(jq -S -c '{isDraft,isPrerelease,name,assets:[.assets[]|{name,size,digest}]|sort_by(.name)}' <<<"$info")
  final_subset=$(jq -S -c '{isDraft,isPrerelease,name,assets:[.assets[]|{name,size,digest}]|sort_by(.name)}' <<<"$final_info")
  test "$final_subset" = "$viewed_subset" || {
    echo "::error::draft changed during verification; refusing to publish" >&2; exit 1; }
  if [ "$was_draft" = "true" ]; then
    assert_tag_at "$source_digest"
    gh release edit "$tag" --draft=false --verify-tag --repo "$repo"
  fi
  # Final state is verified like every other mutating path. The
  # body is not asserted: generated notes evolve between draft
  # creation and undraft.
  assert_tag_at "$source_digest"
  final_info="$(gh release view "$tag" --repo "$repo" --json isDraft,isImmutable,isPrerelease,name,assets,databaseId)"
  validate_release_names "$final_info" strict
  test "$(jq -r .isDraft <<<"$final_info")" = "false" || {
    echo "::error::release $(safe "$tag") is still a draft after undraft" >&2; exit 1; }
  jq -e --arg title "${INPUT_TITLE:-}" '(.name // "") == $title' <<<"$final_info" > /dev/null || {
    echo "::error::release $(safe "$tag") title differs after undraft" >&2; exit 1; }
  test "$(jq -r .isPrerelease <<<"$final_info")" = "$want_prerelease" || {
    echo "::error::release $(safe "$tag") prerelease flag differs after undraft" >&2; exit 1; }
  test "$(jq -r '.assets | length' <<<"$final_info")" = "${#draft_asset_list[@]}" || {
    echo "::error::release $(safe "$tag") asset count differs after undraft" >&2; exit 1; }
  for draft_asset in "${draft_asset_list[@]}"; do
    final_digest=$(jq -r --arg n "$draft_asset" \
      '.assets[] | select(.name == $n) | .digest // empty' <<<"$final_info")
    test "$final_digest" = "sha256:$(file_digest "$download_dir/$draft_asset")" || {
      echo "::error::release $(safe "$tag") asset $(safe "$draft_asset") digest differs after undraft" >&2; exit 1; }
  done
  exit 0
fi

assets=()
shopt -s nullglob dotglob
while IFS= read -r pattern; do
  pattern=${pattern#"${pattern%%[![:space:]]*}"}; pattern=${pattern%"${pattern##*[![:space:]]}"}
  [ -n "$pattern" ] || continue
  case "$pattern" in
    '**'|'**/'*|*/'**'|*/'**/'*)
      echo "invalid assets entry: $(safe "$pattern") (a recursive ** component matches narrower than it reads)" >&2; exit 2 ;;
    /*|..|../*|*/..|*/../*|*[[:cntrl:]]*) echo "invalid assets entry: $(safe "$pattern")" >&2; exit 2 ;;
  esac
  if [ -f "$pattern" ]; then
    # A literal path names itself.
    matched=("$pattern")
  else
    case "$pattern" in
      *[[:space:]]*|*'$'*|*'`'*|*';'*|*'&'*|*'<'*|*'>'*)
        echo "invalid assets entry: $(safe "$pattern") (a glob entry holds no whitespace or shell metacharacters)" >&2; exit 2 ;;
    esac
    # Each entry is a caller glob, expanded here on purpose.
    # shellcheck disable=SC2206
    matched=( $pattern )
  fi
  test "${#matched[@]}" -gt 0 || { echo "assets entry $(safe "$pattern") matches no file" >&2; exit 1; }
  for matched_file in "${matched[@]}"; do
    matched_file="$(normalize_relative_path "$matched_file")"
    contains_exact "$matched_file" ${assets[@]+"${assets[@]}"} ||
      assets+=("$matched_file")
  done
done <<< "${INPUT_ASSETS:-}"
test "${#assets[@]}" -gt 0 || { echo "assets input is empty or names no files" >&2; exit 1; }
for asset in "${assets[@]}"; do
  validate_asset_path "$asset"
  test ! -L "$asset" || { echo "asset $(safe "$asset") is a symlink" >&2; exit 1; }
  parent=$(dirname -- "$asset")
  while [ "$parent" != "." ] && [ "$parent" != "/" ]; do
    test ! -L "$parent" || { echo "asset $(safe "$asset") crosses a symlinked directory" >&2; exit 1; }
    parent=$(dirname -- "$parent")
  done
  test -f "$asset" || { echo "asset $(safe "$asset") is not a regular file" >&2; exit 1; }
  test -s "$asset" || { echo "asset $(safe "$asset") is empty" >&2; exit 1; }
done
# Basenames must be unique: the release asset set is keyed by
# basename, so a collision would silently drop a file.
seen_basenames=()
for asset in "${assets[@]}"; do
  base=$(basename -- "$asset")
  folded=$(fold_case "$base")
  if contains_exact "$folded" ${seen_basenames[@]+"${seen_basenames[@]}"}; then
    echo "::error::duplicate asset basename $(safe "$base")" >&2; exit 1
  fi
  seen_basenames+=("$folded")
done
# Signing is standard: every uploaded file carries its detached
# signature in the same set, every signature names an uploaded
# file, and at least one real asset is present, or nothing
# publishes.
non_signature=0
for asset in "${assets[@]}"; do
  case "$asset" in
    *.asc)
      base_asset="${asset%.asc}"
      found=0
      for other in "${assets[@]}"; do
        [ "$other" = "$base_asset" ] && found=1
      done
      test "$found" = "1" || {
        echo "::error::$(safe "$asset") is an orphan signature" >&2; exit 1; } ;;
    *)
      non_signature=1
      found=0
      for other in "${assets[@]}"; do
        [ "$other" = "$asset.asc" ] && found=1
      done
      test "$found" = "1" || {
        echo "::error::$(safe "$asset") has no $(safe "$asset").asc signature in the asset set; refusing to publish unsigned" >&2; exit 1; } ;;
  esac
done
test "$non_signature" = "1" || {
  echo "::error::asset set holds only signatures; refusing to publish" >&2; exit 1; }

verify_dir=$(mktemp -d)
trap 'rm -rf "$verify_dir"' EXIT
case "$verify_dir" in
  *'#'*) echo "::error::temp directory holds #; refusing gh label syntax" >&2; exit 1 ;;
esac
# Uploads use these snapshot copies: the bytes verified and
# attested are the bytes published, even if the workspace
# changes under the publish run.
snapshot_assets=()
for asset in "${assets[@]}"; do
  cp -- "$asset" "$verify_dir/$(basename -- "$asset")"
  snapshot_assets+=("$verify_dir/$(basename -- "$asset")")
done
verify_signatures_in "$verify_dir"
primary_basenames=()
for asset in "${assets[@]}"; do
  is_signature_or_checksum "$(basename -- "$asset")" ||
    primary_basenames+=("$(basename -- "$asset")")
done
test "${#primary_basenames[@]}" -gt 0 || {
  echo "::error::asset set holds no primary asset; refusing to publish" >&2; exit 1; }
validate_checksums_in "$verify_dir" "${primary_basenames[@]}"

# Attestation binds to the primary assets: subject-path must
# expand to exactly the non-signature, non-checksum assets.
subjects=()
while IFS= read -r pattern; do
  pattern=${pattern#"${pattern%%[![:space:]]*}"}; pattern=${pattern%"${pattern##*[![:space:]]}"}
  [ -n "$pattern" ] || continue
  case "$pattern" in
    '**'|'**/'*|*/'**'|*/'**/'*)
      echo "invalid subject-path entry: $(safe "$pattern") (a recursive ** component matches narrower than it reads)" >&2; exit 2 ;;
    /*|..|../*|*/..|*/../*|*[[:cntrl:]]*) echo "invalid subject-path entry: $(safe "$pattern")" >&2; exit 2 ;;
  esac
  if [ -f "$pattern" ]; then
    matched=("$pattern")
  else
    case "$pattern" in
      *[[:space:]]*|*'$'*|*'`'*|*';'*|*'&'*|*'<'*|*'>'*)
        echo "invalid subject-path entry: $(safe "$pattern") (a glob entry holds no whitespace or shell metacharacters)" >&2; exit 2 ;;
    esac
    # shellcheck disable=SC2206
    matched=( $pattern )
  fi
  test "${#matched[@]}" -gt 0 || {
    echo "subject-path entry $(safe "$pattern") matches no file" >&2; exit 1; }
  for subject in "${matched[@]}"; do
    normalized="$(normalize_relative_path "$subject")"
    validate_asset_path "$normalized"
    if is_signature_or_checksum "$normalized"; then
      echo "::error::subject-path $(safe "$normalized") is a signature or checksum, not a primary asset" >&2; exit 1
    fi
    if contains_exact "$normalized" ${subjects[@]+"${subjects[@]}"}; then
      echo "duplicate subject-path entry: $(safe "$subject")" >&2; exit 1
    fi
    subjects+=("$normalized")
  done
done <<< "${INPUT_SUBJECT_PATH:-}"
for asset in "${assets[@]}"; do
  is_signature_or_checksum "$asset" && continue
  found=0
  for subject in ${subjects[@]+"${subjects[@]}"}; do
    [ "$subject" = "$asset" ] && found=1
  done
  test "$found" = "1" || {
    echo "::error::$(safe "$asset") is not in subject-path; refusing to publish unattested" >&2; exit 1; }
done
for subject in ${subjects[@]+"${subjects[@]}"}; do
  found=0
  for asset in "${assets[@]}"; do
    [ "$asset" = "$subject" ] && found=1
  done
  test "$found" = "1" || {
    echo "::error::subject-path $(safe "$subject") is not an uploaded asset" >&2; exit 1; }
done
# Attestation subject-path cannot name a spaced path, in the
# working directory or the asset directories alike.
case "$working_directory" in
  *[[:space:]]*)
    echo "::error::working-directory holds whitespace; attestation cannot name subjects under it" >&2; exit 1 ;;
esac
for subject in ${subjects[@]+"${subjects[@]}"}; do
  case "$subject" in
    *[[:space:]]*)
      echo "::error::subject path holds whitespace; attestation cannot name it: $(safe "$subject")" >&2; exit 1 ;;
  esac
done

if [ "${VALIDATE_ONLY:-false}" = "true" ]; then
  # Attestation resolves from the workspace root; hand it paths
  # prefixed with the working directory validation used, which
  # holds no .. component. Asset and directory names hold no
  # glob characters, so each emitted line names exactly the
  # validated file.
  emitted_subjects=()
  for subject in "${subjects[@]}"; do
    if [ "$working_directory" = "." ]; then
      emitted_subjects+=("$subject")
    else
      emitted_subjects+=("$working_directory/$subject")
    fi
  done
  delimiter="subjects-$$-$RANDOM-$RANDOM"
  while contains_exact "$delimiter" "${emitted_subjects[@]}"; do
    delimiter="subjects-$$-$RANDOM-$RANDOM"
  done
  {
    echo "subjects<<$delimiter"
    printf '%s\n' "${emitted_subjects[@]}"
    echo "$delimiter"
    echo "digests<<$delimiter"
    for primary_name in "${primary_basenames[@]}"; do
      printf '%s sha256:%s\n' "$primary_name" \
        "$(file_digest "$verify_dir/$primary_name")"
    done
    echo "$delimiter"
  } >> "${GITHUB_OUTPUT:-/dev/stdout}"
  exit 0
fi
# The publish run asserts the validated digests: bytes swapped
# between attestation and publication fail here.
if [ -n "${INPUT_EXPECTED_DIGESTS:-}" ]; then
  expected_covered=()
  while IFS= read -r expected_line; do
    [ -n "$expected_line" ] || continue
    expected_name="${expected_line% sha256:*}"
    expected_digest="sha256:${expected_line##* sha256:}"
    contains_exact "$expected_name" "${primary_basenames[@]}" || {
      echo "::error::expected digests name $(safe "$expected_name"), not a primary asset" >&2; exit 1; }
    if contains_exact "$expected_name" ${expected_covered[@]+"${expected_covered[@]}"}; then
      echo "::error::expected digests list $(safe "$expected_name") twice" >&2; exit 1
    fi
    test "sha256:$(file_digest "$verify_dir/$expected_name")" = "$expected_digest" || {
      echo "::error::primary asset $(safe "$expected_name") changed after attestation validation" >&2; exit 1; }
    expected_covered+=("$expected_name")
  done <<< "$INPUT_EXPECTED_DIGESTS"
  test "${#expected_covered[@]}" = "${#primary_basenames[@]}" || {
    echo "::error::expected digests cover ${#expected_covered[@]} of ${#primary_basenames[@]} primary assets" >&2; exit 1; }
else
  echo "::error::expected digests are empty; refusing to publish unbound to attestation validation" >&2; exit 1
fi
# The minted attestation verifies against the snapshot before
# anything mutates: bytes swapped between validation and
# attestation, or provenance from a ref other than the tag,
# never publish.
bundle="${INPUT_ATTESTATION_BUNDLE:-}"
test -n "$bundle" || {
  echo "::error::attestation bundle is empty; refusing to publish unattested" >&2; exit 1; }
case "$bundle" in
  -*|*[[:cntrl:]]*) echo "invalid attestation bundle path" >&2; exit 2 ;;
esac
case "$bundle" in
  /*) ;;
  *) if [ -n "${GITHUB_WORKSPACE:-}" ]; then
       bundle="$GITHUB_WORKSPACE/$bundle"
     fi ;;
esac
test ! -L "$bundle" && test -f "$bundle" && test -s "$bundle" || {
  echo "::error::attestation bundle is not a regular file" >&2; exit 1; }
case "${INPUT_SOURCE_DIGEST:-}" in
  *[!0-9a-f]*|"")
    echo "::error::source digest is empty; refusing to publish unattested" >&2; exit 1 ;;
esac
test "${#INPUT_SOURCE_DIGEST}" = "40" || {
  echo "::error::source digest is not a full commit SHA" >&2; exit 1; }
for primary_name in "${primary_basenames[@]}"; do
  gh attestation verify "$verify_dir/$primary_name" --repo "$repo" \
    --source-ref "refs/tags/$tag" --source-digest "$INPUT_SOURCE_DIGEST" \
    --bundle "$bundle" > /dev/null || {
    echo "::error::primary asset $(safe "$primary_name") carries no attestation for $(safe "$repo") at refs/tags/$(safe "$tag") over the validated bytes; refusing to publish unattested" >&2; exit 1; }
done
prerelease_args=()
bare="${tag#v}"
if [ "${INPUT_PRERELEASE-auto}" = "true" ] ||
   { [ "${INPUT_PRERELEASE-auto}" = "auto" ] &&
     ! [[ "$bare" =~ ^[0-9]+[.][0-9]+[.][0-9]+$ ]]; }; then
  prerelease_args=(--prerelease --latest=false)
fi
title_args=()
if [ -n "${INPUT_TITLE:-}" ]; then
  title_args=(--title "$INPUT_TITLE")
fi
draft_args=()
if [ "$mode" = "draft" ]; then
  draft_args=(--draft)
fi
intended_list=()
for asset in "${assets[@]}"; do
  intended_list+=("$(basename -- "$asset")")
done
# The final state is verified, never assumed from the mutating
# call: exact set, digests, title, prerelease, and draft flag.
verify_final_state() {
  assert_tag_at "$INPUT_SOURCE_DIGEST"
  final_info="$(gh release view "$tag" --repo "$repo" --json isDraft,isImmutable,isPrerelease,name,assets,databaseId)"
  validate_release_names "$final_info" loose
  test "$(jq -r .isDraft <<<"$final_info")" = "$1" || {
    echo "::error::release $(safe "$tag") draft flag is not $(safe "$1") after publication" >&2; exit 1; }
  jq -e --arg title "${INPUT_TITLE:-}" '(.name // "") == $title' <<<"$final_info" > /dev/null || {
    echo "::error::release $(safe "$tag") title differs after publication" >&2; exit 1; }
  final_prerelease=false
  if [ "${#prerelease_args[@]}" -gt 0 ]; then final_prerelease=true; fi
  test "$(jq -r .isPrerelease <<<"$final_info")" = "$final_prerelease" || {
    echo "::error::release $(safe "$tag") prerelease flag differs after publication" >&2; exit 1; }
  test "$(jq -r '.assets | length' <<<"$final_info")" = "${#intended_list[@]}" || {
    echo "::error::release $(safe "$tag") asset count differs after publication" >&2; exit 1; }
  for asset_name in "${intended_list[@]}"; do
    final_digest=$(jq -r --arg n "$asset_name" \
      '.assets[] | select(.name == $n) | .digest // empty' <<<"$final_info")
    test "$final_digest" = "sha256:$(file_digest "$verify_dir/$asset_name")" || {
      echo "::error::release $(safe "$tag") asset $(safe "$asset_name") digest differs after publication" >&2; exit 1; }
  done
}

# Generated notes come from a read-only API call that creates
# nothing. Neither --title nor --generate-notes reaches the create
# call when no title is wanted: either flag alone titles the
# release after the tag.
notes=$(mktemp)
trap 'rm -rf "$verify_dir"; rm -f "$notes"' EXIT
fetch_notes() {
  gh api -X POST "repos/${repo}/releases/generate-notes" \
    -f tag_name="$tag" --jq '.body // ""' > "$notes"
}
# Destructive recovery acts on a fresh view: a release changed
# since the first view is not deleted or unpublished blind.
recheck_release_unchanged() {
  recheck_info="$(gh release view "$tag" --repo "$repo" --json isDraft,isImmutable,isPrerelease,name,assets,databaseId)"
  viewed_subset=$(jq -S -c '{isDraft,isImmutable,isPrerelease,name,assets:[.assets[]|{name,size,digest}]|sort_by(.name)}' <<<"$info")
  recheck_subset=$(jq -S -c '{isDraft,isImmutable,isPrerelease,name,assets:[.assets[]|{name,size,digest}]|sort_by(.name)}' <<<"$recheck_info")
  test "$recheck_subset" = "$viewed_subset" || {
    echo "::error::release $(safe "$tag") changed during recovery; refusing to mutate it" >&2; exit 1; }
}
create_release() {
  assert_tag_at "$INPUT_SOURCE_DIGEST"
  gh release create "$tag" --repo "$repo" --verify-tag --notes-file "$notes" \
    ${title_args[@]+"${title_args[@]}"} \
    ${prerelease_args[@]+"${prerelease_args[@]}"} \
    ${draft_args[@]+"${draft_args[@]}"} \
    "${snapshot_assets[@]}"
}

# Only a 404 reads as "no release yet". Any other failure fails
# loudly instead of attempting create over an existing release.
view_err=$(mktemp)
trap 'rm -rf "$verify_dir"; rm -f "$notes" "$view_err"' EXIT
if info="$(gh release view "$tag" --repo "$repo" --json isDraft,isImmutable,isPrerelease,name,assets,databaseId 2>"$view_err")"; then
  :
elif grep -qiE "HTTP 404|release not found" "$view_err"; then
  fetch_notes
  create_release
  if [ "$mode" = "draft" ]; then verify_final_state true; else verify_final_state false; fi
  exit 0
else
  echo "::error::gh release view failed for $(safe "$tag"):" >&2
  cat "$view_err" >&2
  exit 1
fi

validate_release_names "$info" loose
is_draft=$(jq -r .isDraft <<<"$info")
has_assets=$(jq -r '.assets | length' <<<"$info")
# The intended asset set, by basename, must match the release
# exactly: a partial or stale set never reads as done.
existing_list=()
if [ "$has_assets" != "0" ]; then
  while IFS= read -r existing_name; do
    existing_list+=("$existing_name")
  done <<< "$(jq -r '.assets[].name' <<<"$info")"
fi
intended=$(printf '%s\n' "${intended_list[@]}" | sort)
existing=""
if [ "${#existing_list[@]}" -gt 0 ]; then
  existing=$(printf '%s\n' "${existing_list[@]}" | sort)
fi
if [ "$mode" = "draft" ] && [ "$is_draft" = "true" ]; then
  release_id=$(jq -r '.databaseId // empty' <<<"$info")
  case "$release_id" in
    ""|*[!0-9]*)
      echo "::error::draft release $(safe "$tag") carries no numeric id; refusing to recover it" >&2; exit 1 ;;
  esac
  # Notes are fetched before any destructive recovery step.
  fetch_notes
  recheck_release_unchanged
  assert_tag_at "$INPUT_SOURCE_DIGEST"
  for stale in ${existing_list[@]+"${existing_list[@]}"}; do
    contains_exact "$stale" "${intended_list[@]}" ||
      gh release delete-asset "$tag" "$stale" --repo "$repo" --yes
  done
  assert_tag_at "$INPUT_SOURCE_DIGEST"
  gh release upload "$tag" --repo "$repo" --clobber "${snapshot_assets[@]}"
  # Title, notes, and prerelease are set explicitly, empty title
  # included: a stale draft title or body never survives recovery.
  want_prerelease=false
  if [ "${#prerelease_args[@]}" -gt 0 ]; then want_prerelease=true; fi
  assert_tag_at "$INPUT_SOURCE_DIGEST"
  gh api -X PATCH "repos/${repo}/releases/${release_id}" \
    -f name="${INPUT_TITLE:-}" -F body=@"$notes" \
    -F prerelease="$want_prerelease" -F draft=true > /dev/null
  verify_final_state true
elif [ "$is_draft" = "false" ] && [ "$existing" = "$intended" ]; then
  # Same names, different bytes is a stale set, not done: compare
  # the registry digest when the payload carries one.
  for asset_name in "${intended_list[@]}"; do
    digest=$(jq -r --arg n "$asset_name" \
      '.assets[] | select(.name == $n) | .digest // empty' <<<"$info")
    test -n "$digest" || {
      echo "::error::published asset $(safe "$asset_name") carries no digest; refusing name-only recovery" >&2; exit 1; }
    test "$digest" = "sha256:$(file_digest "$verify_dir/$asset_name")" || {
      echo "::error::published asset $(safe "$asset_name") digest differs from the validated file; refusing to call it done" >&2; exit 1; }
  done
  want_prerelease=false
  if [ "${#prerelease_args[@]}" -gt 0 ]; then want_prerelease=true; fi
  test "$(jq -r .isPrerelease <<<"$info")" = "$want_prerelease" || {
    echo "::error::published release prerelease flag differs" >&2; exit 1; }
  jq -e --arg title "${INPUT_TITLE:-}" '(.name // "") == $title' <<<"$info" > /dev/null || {
    echo "::error::published release title differs" >&2; exit 1; }
  assert_tag_at "$INPUT_SOURCE_DIGEST"
  echo "release $(safe "$tag") already published with the intended assets; leaving it alone"
elif [ "$is_draft" = "false" ] && [ "$(jq -r .isImmutable <<<"$info")" = "true" ]; then
  echo "::error::release $(safe "$tag") is published and immutable with a different asset set; the tag name is retired — bump the version and tag again" >&2
  exit 1
elif [ "$is_draft" = "true" ]; then
  fetch_notes
  recheck_release_unchanged
  assert_tag_at "$INPUT_SOURCE_DIGEST"
  gh release delete "$tag" --repo "$repo" --yes
  create_release
  if [ "$mode" = "draft" ]; then verify_final_state true; else verify_final_state false; fi
elif [ "$has_assets" != "0" ]; then
  echo "::error::release $(safe "$tag") is published with a different asset set; refusing to delete a published release" >&2
  exit 1
else
  fetch_notes
  recheck_release_unchanged
  assert_tag_at "$INPUT_SOURCE_DIGEST"
  gh release delete "$tag" --repo "$repo" --yes
  create_release
  if [ "$mode" = "draft" ]; then verify_final_state true; else verify_final_state false; fi
fi
