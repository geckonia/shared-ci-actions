#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
export GNUPGHOME="$tmp/gnupg"; mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME"
gpg --batch --pinentry-mode loopback --passphrase test-pass \
  --quick-generate-key "Test <test@example.invalid>" ed25519 cert never >/dev/null 2>&1
fpr=$(gpg --batch --list-keys --with-colons | awk -F: '/^fpr:/{print $10; exit}')
gpg --batch --pinentry-mode loopback --passphrase test-pass \
  --quick-add-key "$fpr" ed25519 sign never >/dev/null 2>&1
sub_fpr=$(gpg --batch --list-keys --with-colons | awk -F: '/^fpr:/{n++; if(n==2) print $10}')
subkey=$(printf 'test-pass' | gpg --batch --pinentry-mode loopback --passphrase-fd 0 \
  --armor --export-secret-subkeys "$sub_fpr")
fullkey=$(printf 'test-pass' | gpg --batch --pinentry-mode loopback --passphrase-fd 0 \
  --armor --export-secret-keys "$fpr")
unset GNUPGHOME
mkdir -p "$tmp/dist"; echo artifact >"$tmp/dist/tool.tar.gz"; echo sums >"$tmp/dist/SHA256SUMS"
run() {
  (cd "$tmp" && GPG_PRIVATE_KEY="$1" GPG_PASSPHRASE=test-pass \
    GPG_SIGNING_FINGERPRINT="$2" SIGN_FILES='dist/*.tar.gz
dist/SHA256SUMS' SIGN_REQUIRED="${3:-true}" WORKING_DIRECTORY=. \
    bash "$here/sign-artifacts.sh")
}
run "$subkey" "$sub_fpr" >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "sign"; }
[ -f "$tmp/dist/tool.tar.gz.asc" ] && [ -f "$tmp/dist/SHA256SUMS.asc" ] || fail "signatures missing"
run "$fullkey" "$sub_fpr" >"$tmp/log" 2>&1 && fail "primary secret accepted"
grep -q 'primary secret material' "$tmp/log" || fail "primary message"
run "$subkey" "$fpr" >"$tmp/log" 2>&1 && fail "primary fingerprint accepted"
run "" "$sub_fpr" >"$tmp/log" 2>&1 && fail "missing key accepted when required"
run "" "$sub_fpr" false >"$tmp/log" 2>&1 || fail "optional skip"
echo "sign-artifacts tests passed"
