#!/usr/bin/env bash
# Detached-sign release artifacts with the pinned signing subkey.
# The key secret holds only the subkey; primary secret material in
# the import fails the run.
set -euo pipefail
fail() { echo "::error::$*" >&2; exit 1; }
case ${SIGN_REQUIRED:-true} in true|false) ;; *) fail "required must be true or false" ;; esac
if [ -z "${GPG_PRIVATE_KEY:-}" ]; then
  if [ "${SIGN_REQUIRED:-true}" = false ]; then
    echo "no signing key configured; skipping artifact signing"
    exit 0
  fi
  fail "GPG_PRIVATE_KEY is not set; refusing to publish unsigned artifacts"
fi
[ -n "${GPG_SIGNING_FINGERPRINT:-}" ] || fail "GPG_SIGNING_FINGERPRINT is not set; refusing to sign with an unpinned identity"
[ -n "${SIGN_FILES:-}" ] || fail "files is empty"

cd "${WORKING_DIRECTORY:-.}"
files=()
while IFS= read -r pattern; do
  pattern=${pattern#"${pattern%%[![:space:]]*}"}; pattern=${pattern%"${pattern##*[![:space:]]}"}
  [ -n "$pattern" ] || continue
  matched=0
  # Globs expand here by design; an unmatched glob stays literal
  # and fails instead of signing nothing.
  # shellcheck disable=SC2206
  for f in $pattern; do
    [ -f "$f" ] || continue
    files+=("$f"); matched=1
  done
  [ "$matched" = 1 ] || fail "files entry matched no file: $pattern"
done <<<"$SIGN_FILES"
[ "${#files[@]}" -gt 0 ] || fail "files names no file"

GNUPGHOME=$(mktemp -d); export GNUPGHOME
trap 'rm -rf "$GNUPGHOME"' EXIT
chmod 700 "$GNUPGHOME"
printf '%s' "$GPG_PRIVATE_KEY" | gpg --batch --import
unset GPG_PRIVATE_KEY
# The fingerprint must be a usable signing subkey, and no usable
# primary secret may be present: field 15 of the --with-colons
# record is `#` for a stub, field 12 carries capabilities.
if ! gpg --batch --list-secret-keys --with-colons | awk -F: -v fpr="$GPG_SIGNING_FINGERPRINT" '
  /^sec:/ { if ($15 != "#") primary_secret=1; subkey=0; next }
  /^ssb:/ { subkey=1; caps=$12; usable=($15 != "#"); next }
  /^fpr:/ && subkey && usable && index(caps, "s") && $10 == fpr { found=1 }
  END { exit(!(found && !primary_secret)) }'; then
  fail "GPG_SIGNING_FINGERPRINT $GPG_SIGNING_FINGERPRINT is not a signing subkey in the imported key, or the imported key holds primary secret material"
fi
echo "signing with subkey: $GPG_SIGNING_FINGERPRINT"
sign_args=(--batch --yes --pinentry-mode loopback --detach-sign --armor --local-user "$GPG_SIGNING_FINGERPRINT")
for f in "${files[@]}"; do
  # The passphrase is fed fresh per file: a pipe delivers its
  # bytes exactly once.
  if [ -n "${GPG_PASSPHRASE:-}" ]; then
    printf '%s' "$GPG_PASSPHRASE" | gpg "${sign_args[@]}" --passphrase-fd 0 -o "$f.asc" "$f"
  else
    gpg "${sign_args[@]}" -o "$f.asc" "$f"
  fi
  echo "signed $f"
done
