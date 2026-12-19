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
  --quick-add-key "$fpr" ed25519 sign 30d >/dev/null 2>&1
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
dist/SHA256SUMS' WORKING_DIRECTORY=. \
    bash "$here/sign-artifacts.sh")
}
run "$subkey" "$sub_fpr" >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "sign"; }
[ -f "$tmp/dist/tool.tar.gz.asc" ] && [ -f "$tmp/dist/SHA256SUMS.asc" ] || fail "signatures missing"
GNUPGHOME="$tmp/gnupg" gpg --batch --verify \
  "$tmp/dist/tool.tar.gz.asc" "$tmp/dist/tool.tar.gz" 2>/dev/null \
  || fail "signature does not verify"
# Internal // and /./ spellings normalize on every bash version.
(cd "$tmp" && GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" SIGN_FILES='dist//tool.tar.gz
dist/./SHA256SUMS' WORKING_DIRECTORY=. \
  bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  || { cat "$tmp/log"; fail "slash spellings not signed"; }
run "$fullkey" "$sub_fpr" >"$tmp/log" 2>&1 && fail "primary secret accepted"
grep -q 'primary secret material' "$tmp/log" || fail "primary message"
run "$subkey" "$fpr" >"$tmp/log" 2>&1 && fail "primary fingerprint accepted"
run "" "$sub_fpr" >"$tmp/log" 2>&1 && fail "missing key accepted when required"
(cd "$tmp" && GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" SIGN_FILES='my dist/*' \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  && fail "whitespace glob accepted"
ln -s tool.tar.gz "$tmp/dist/link.tar.gz"
(cd "$tmp" && GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" SIGN_FILES='dist/link.tar.gz' \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  && fail "symlink artifact signed"
ln -s dist "$tmp/link"
(cd "$tmp" && GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" SIGN_FILES='link/tool.tar.gz' \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  && fail "symlinked parent signed through"
mkdir -p "$tmp/dist2"
printf 'artifact\n' > "$tmp/dist2/tool.tar.gz"
mkdir "$tmp/dist2/tool.tar.gz.asc"
(cd "$tmp" && GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" SIGN_FILES='dist2/tool.tar.gz' \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  && fail "directory signature output accepted"
mkdir -p "$tmp/dist3/sub"
printf 'artifact\n' > "$tmp/dist3/tool.tar.gz"
(cd "$tmp" && GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" SIGN_FILES='dist3/*' \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  && fail "glob subdirectory silently skipped"
mkdir -p "$tmp/-d"
printf 'artifact\n' > "$tmp/-d/tool.tar.gz"
(cd "$tmp" && GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" SIGN_FILES='-d/tool.tar.gz' \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  || { cat "$tmp/log"; fail "dash directory not signed"; }
[ -f "$tmp/-d/tool.tar.gz.asc" ] || fail "dash directory signature missing"
printf 'artifact\n' > "$tmp/dist/Tool.tar.gz"
(cd "$tmp" && GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" SIGN_FILES='dist/Tool.tar.gz
dist/tool.tar.gz' \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  && fail "case-folded duplicate signed"
printf 'artifact\n' > "$tmp/dist/aux.tar.gz"
(cd "$tmp" && GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" SIGN_FILES='dist/aux.tar.gz' \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  && fail "reserved Windows artifact name signed"
# A second secret key in the import is a misprovisioned secret.
export GNUPGHOME="$tmp/gnupg"
gpg --batch --pinentry-mode loopback --passphrase test-pass \
  --quick-generate-key "Other <other@example.invalid>" ed25519 cert never >/dev/null 2>&1
other_fpr=$(gpg --batch --list-keys --with-colons | awk -F: '/^fpr:/{n++; if(n==3) print $10}')
gpg --batch --pinentry-mode loopback --passphrase test-pass \
  --quick-add-key "$other_fpr" ed25519 sign 30d >/dev/null 2>&1
other_sub_fpr=$(gpg --batch --list-keys --with-colons | awk -F: '/^fpr:/{n++; if(n==4) print $10}')
other_subkey=$(printf 'test-pass' | gpg --batch --pinentry-mode loopback --passphrase-fd 0 \
  --armor --export-secret-subkeys "$other_sub_fpr")
other_pubkey=$(gpg --batch --export --armor "$other_fpr")
unset GNUPGHOME
run "$(printf '%s\n%s' "$subkey" "$other_subkey")" "$sub_fpr" >"$tmp/log" 2>&1 \
  && fail "second secret key accepted"
run "$(printf '%s\n%s' "$subkey" "$other_pubkey")" "$sub_fpr" >"$tmp/log" 2>&1 \
  && fail "appended unrelated public key accepted"
printf 'artifact\n' > "$tmp/dist/tool..tar.gz"
(cd "$tmp" && GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" SIGN_FILES='dist/tool..tar.gz' \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  || { cat "$tmp/log"; fail "dotdot basename not signed"; }
[ -f "$tmp/dist/tool..tar.gz.asc" ] || fail "dotdot basename signature missing"
mkdir -p "$tmp/worksign" "$tmp/outside"
printf 'artifact\n' > "$tmp/outside/tool.tar.gz"
(cd "$tmp/worksign" && GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" SIGN_FILES='.*/outside/tool.tar.gz' \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  && fail "glob escape signed outside the working directory"
[ ! -e "$tmp/outside/tool.tar.gz.asc" ] || fail "signature written outside"
(cd "$tmp" && GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" SIGN_FILES='dist/**/*.tar.gz' \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  && fail "recursive glob accepted"
mkdir -p "$tmp/dist4"
printf 'primary-a\n' > "$tmp/dist4/tool.tar.gz"
printf 'primary-b\n' > "$tmp/dist4/tool.tar.gz.ASC"
(cd "$tmp" && GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" SIGN_FILES='dist4/*' \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  && fail "folded signature output collision signed"
grep -qx 'primary-b' "$tmp/dist4/tool.tar.gz.ASC" \
  || fail "folded collision input overwritten"
mkdir -p "$tmp/dist5"
printf 'artifact\n' > "$tmp/dist5/foo.tar.gz"
(cd "$tmp" && GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" SIGN_FILES='./dist5/foo.tar.gz
dist5/foo.tar.gz' \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  || { cat "$tmp/log"; fail "normalized duplicate not signed"; }
[ "$(grep -c '^signed ' "$tmp/log")" = "1" ] || fail "duplicate signed twice"
printf 'primary\n' > "$tmp/dist5/foo.asc"
printf 'artifact\n' > "$tmp/dist5/FOO"
(cd "$tmp" && GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" SIGN_FILES='dist5/FOO
./dist5/foo.asc' \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  && fail "normalized folded collision signed"
grep -qx 'primary' "$tmp/dist5/foo.asc" || fail "normalized collision input overwritten"
mkdir -p "$tmp/my dist" "$tmp/di#st"
printf 'artifact\n' > "$tmp/my dist/tool.tar.gz"
printf 'artifact\n' > "$tmp/di#st/tool.tar.gz"
(cd "$tmp" && GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" SIGN_FILES='my dist/tool.tar.gz' \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  && fail "spaced artifact path signed"
(cd "$tmp" && GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" SIGN_FILES='di#st/tool.tar.gz' \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  && fail "hash artifact path signed"
mkdir -p "$tmp/dist6"
printf 'sums\n' > "$tmp/dist6/sha256sums"
(cd "$tmp" && GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" SIGN_FILES='dist6/sha256sums' \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  && fail "lowercase sha256sums signed"
# An unprotected subkey masks a misprovisioned secret.
mkdir -p "$tmp/gnupg-open"; chmod 700 "$tmp/gnupg-open"
GNUPGHOME="$tmp/gnupg-open" gpg --batch --pinentry-mode loopback \
  --passphrase '' --quick-generate-key "Open <open@example.invalid>" \
  ed25519 cert never >/dev/null 2>&1
open_fpr=$(GNUPGHOME="$tmp/gnupg-open" gpg --batch --list-keys \
  --with-colons | awk -F: '/^fpr:/{print $10; exit}')
GNUPGHOME="$tmp/gnupg-open" gpg --batch --pinentry-mode loopback \
  --passphrase '' --quick-add-key "$open_fpr" ed25519 sign 30d >/dev/null 2>&1
open_sub_fpr=$(GNUPGHOME="$tmp/gnupg-open" gpg --batch --list-keys \
  --with-colons | awk -F: '/^fpr:/{n++; if(n==2) print $10}')
open_subkey=$(GNUPGHOME="$tmp/gnupg-open" gpg --batch --pinentry-mode loopback \
  --passphrase '' --armor --export-secret-subkeys "$open_sub_fpr")
(cd "$tmp" && GPG_PRIVATE_KEY="$open_subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$open_sub_fpr" SIGN_FILES='dist5/foo.tar.gz' \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  && fail "unprotected subkey accepted"
grep -q 'not passphrase-protected' "$tmp/log" || fail "unprotected message"
(cd "$tmp" && GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE='' \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" SIGN_FILES='dist/tool.tar.gz' \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  && fail "empty passphrase accepted"
# A crafted directory name cannot inject a workflow command.
mkdir -p "$tmp/"$'evil\n::add-mask::x'
printf 'artifact\n' > "$tmp/"$'evil\n::add-mask::x'"/tool.tar.gz"
(cd "$tmp" && GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" SIGN_FILES='evil*/tool.tar.gz' \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  && fail "newline artifact path signed"
if grep -q '^::add-mask' "$tmp/log"; then
  fail "workflow command injected through artifact name"
fi
run "" "$sub_fpr" >"$tmp/log" 2>&1 && fail "missing key accepted"
grep -q 'refusing to publish unsigned' "$tmp/log" || fail "missing key message"
(cd "$tmp" && GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" SIGN_FILES='dist/tool.tar.gz' \
  WORKING_DIRECTORY="$(printf 'nope\n::add-mask::x')" \
  bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  && fail "control working-directory accepted"
if grep -q '^::add-mask' "$tmp/log"; then
  fail "workflow command injected through working-directory"
fi
# A .// spelling never manufactures an absolute path.
mkdir -p "$tmp/outside-sign"
printf 'artifact\n' > "$tmp/outside-sign/tool.tar.gz"
(cd "$tmp" && GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" \
  SIGN_FILES=".//$tmp/outside-sign/tool.tar.gz" \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  && fail "absolute escape through .// signed"
[ ! -e "$tmp/outside-sign/tool.tar.gz.asc" ] \
  || fail "signature written outside the working directory"
# A weak signing subkey never signs.
mkdir -p "$tmp/gnupg-weak"; chmod 700 "$tmp/gnupg-weak"
GNUPGHOME="$tmp/gnupg-weak" gpg --batch --pinentry-mode loopback \
  --passphrase test-pass --quick-generate-key "Weak <w@example.invalid>" \
  rsa1024 cert never >/dev/null 2>&1
weak_fpr=$(GNUPGHOME="$tmp/gnupg-weak" gpg --batch --list-keys \
  --with-colons | awk -F: '/^fpr:/{print $10; exit}')
GNUPGHOME="$tmp/gnupg-weak" gpg --batch --pinentry-mode loopback \
  --passphrase test-pass --quick-add-key "$weak_fpr" rsa1024 sign 30d >/dev/null 2>&1
weak_sub_fpr=$(GNUPGHOME="$tmp/gnupg-weak" gpg --batch --list-keys \
  --with-colons | awk -F: '/^fpr:/{n++; if(n==2) print $10}')
weak_subkey=$(printf 'test-pass' | GNUPGHOME="$tmp/gnupg-weak" gpg --batch \
  --pinentry-mode loopback --passphrase-fd 0 --armor \
  --export-secret-subkeys "$weak_sub_fpr")
(cd "$tmp" && GPG_PRIVATE_KEY="$weak_subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$weak_sub_fpr" SIGN_FILES='dist5/foo.tar.gz' \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  && fail "weak RSA-1024 subkey signed"
mkdir -p "$tmp/dist-long"
printf 'artifact\n' > "$tmp/dist-long/$(printf 'a%.0s' $(seq 1 245)).tar.gz"
(cd "$tmp" && GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" \
  SIGN_FILES="dist-long/$(printf 'a%.0s' $(seq 1 245)).tar.gz" \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  && fail "252-byte artifact signed"
grep -q "too long for a .asc suffix" "$tmp/log" \
  || fail "252-byte artifact rejected for the wrong reason"
printf 'artifact\n' > "$tmp/dist-long/$(printf 'b%.0s' $(seq 1 244)).tar.gz"
(cd "$tmp" && GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" \
  SIGN_FILES="dist-long/$(printf 'b%.0s' $(seq 1 244)).tar.gz" \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  || fail "251-byte artifact not signed"
test -f "$tmp/dist-long/$(printf 'b%.0s' $(seq 1 244)).tar.gz.asc" \
  || fail "251-byte artifact signature missing"
printf 'artifact\n' > "$tmp/dist-long/short.tar.gz"
(cd "$tmp" && GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" \
  SIGN_FILES="$(printf 'dist-long/short.tar.gz\ndist-long/%s.tar.gz.asc' "$(printf 'b%.0s' $(seq 1 244))")" \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  || fail "255-byte signature input not skipped"
# Folded paths compute once per artifact, not per comparison:
# a python3 shim counts case-folding interpreter launches.
mkdir -p "$tmp/shim" "$tmp/dist-many"
real_python3=$(command -v python3)
cat >"$tmp/shim/python3" <<EOF
#!/usr/bin/env bash
case "\$*" in *casefold*) echo fold >>"\$FOLD_LOG" ;; esac
exec $real_python3 "\$@"
EOF
chmod +x "$tmp/shim/python3"
many_files=""
for i in 1 2 3 4 5 6 7 8; do
  printf 'artifact\n' >"$tmp/dist-many/tool$i.tar.gz"
  many_files="${many_files}dist-many/tool$i.tar.gz
"
done
: >"$tmp/folds"
(cd "$tmp" && PATH="$tmp/shim:$PATH" FOLD_LOG="$tmp/folds" \
  GPG_PRIVATE_KEY="$subkey" GPG_PASSPHRASE=test-pass \
  GPG_SIGNING_FINGERPRINT="$sub_fpr" SIGN_FILES="$many_files" \
  WORKING_DIRECTORY=. bash "$here/sign-artifacts.sh") >"$tmp/log" 2>&1 \
  || { cat "$tmp/log"; fail "many artifacts not signed"; }
fold_count=$(awk 'END { print NR }' "$tmp/folds")
[ "$fold_count" -le 24 ] \
  || fail "folding launched $fold_count interpreters for 8 artifacts"
echo "sign-artifacts tests passed"
