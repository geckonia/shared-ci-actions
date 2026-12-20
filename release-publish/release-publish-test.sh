#!/usr/bin/env bash
# Tests for release-publish.sh with a stub gh recording its calls.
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
mkdir -p "$tmp/bin" "$tmp/work/dist"
printf 'asset\n' > "$tmp/work/dist/tool.tar.gz"
mkdir -p "$tmp/gnupg"; chmod 700 "$tmp/gnupg"
GNUPGHOME="$tmp/gnupg" gpg --batch --pinentry-mode loopback --passphrase '' \
  --quick-gen-key 'Test Signing <test@example.invalid>' ed25519 cert never 2>/dev/null
primary=$(GNUPGHOME="$tmp/gnupg" gpg --batch --list-secret-keys --with-colons |
  awk -F: '/^fpr:/ { print $10; exit }')
GNUPGHOME="$tmp/gnupg" gpg --batch --pinentry-mode loopback --passphrase '' \
  --quick-add-key "$primary" ed25519 sign 30d 2>/dev/null
fpr=$(GNUPGHOME="$tmp/gnupg" gpg --batch --list-secret-keys --with-colons |
  awk -F: '/^fpr:/ { f = $10 } END { print f }')
GNUPGHOME="$tmp/gnupg" gpg --batch --yes --pinentry-mode loopback --passphrase '' \
  --detach-sign --armor --local-user "$fpr" \
  -o "$tmp/work/dist/tool.tar.gz.asc" "$tmp/work/dist/tool.tar.gz"
printf '%s  tool.tar.gz\n' \
  "$(sha256_of "$tmp/work/dist/tool.tar.gz" | awk '{print $1}')" \
  > "$tmp/work/dist/SHA256SUMS"
GNUPGHOME="$tmp/gnupg" gpg --batch --yes --pinentry-mode loopback --passphrase '' \
  --detach-sign --armor --local-user "$fpr" \
  -o "$tmp/work/dist/SHA256SUMS.asc" "$tmp/work/dist/SHA256SUMS"
pubkey=$(GNUPGHOME="$tmp/gnupg" gpg --batch --export --armor "$primary")
asset_digest="sha256:$(sha256_of "$tmp/work/dist/tool.tar.gz" | awk '{print $1}')"
sig_digest="sha256:$(sha256_of "$tmp/work/dist/tool.tar.gz.asc" | awk '{print $1}')"
sums_digest="sha256:$(sha256_of "$tmp/work/dist/SHA256SUMS" | awk '{print $1}')"
sums_sig_digest="sha256:$(sha256_of "$tmp/work/dist/SHA256SUMS.asc" | awk '{print $1}')"
tool_size=$(wc -c < "$tmp/work/dist/tool.tar.gz" | tr -d ' ')
sig_size=$(wc -c < "$tmp/work/dist/tool.tar.gz.asc" | tr -d ' ')
sums_size=$(wc -c < "$tmp/work/dist/SHA256SUMS" | tr -d ' ')
sums_sig_size=$(wc -c < "$tmp/work/dist/SHA256SUMS.asc" | tr -d ' ')
export ASSET_DIGEST="$asset_digest" SIG_DIGEST="$sig_digest" \
  SUMS_DIGEST="$sums_digest" SUMS_SIG_DIGEST="$sums_sig_digest" WORK_DIR="$tmp/work" \
  TOOL_SIZE="$tool_size" SIG_SIZE="$sig_size" SUMS_SIZE="$sums_size" SUMS_SIG_SIZE="$sums_sig_size"
cat > "$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf 'gh %s\n' "$*" >> "$GH_LOG"
case "$1 $2" in
  "api -X") printf 'notes body\n' ;;
  "api repos/"*)
    case "$2" in
      */git/ref/tags/*)
        if [ "${GH_TAG_NESTED:-}" = "1" ]; then
          printf 'tag\taaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n'
        elif [ "${GH_TAG_MOVE:-}" = "1" ] &&
             [ "$(grep -c 'git/ref/tags' "$GH_LOG")" -gt 1 ]; then
          printf 'commit\tffffffffffffffffffffffffffffffffffffffff\n'
        else
          printf 'commit\t%s\n' "${GH_TAG_SHA:-0123456789abcdef0123456789abcdef01234567}"
        fi ;;
      */git/tags/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa)
        printf 'tag\tbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n' ;;
      */git/tags/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb)
        printf 'commit\t0123456789abcdef0123456789abcdef01234567\n' ;;
      *) printf 'commit\t0123456789abcdef0123456789abcdef01234567\n' ;;
    esac ;;
  "release view")
    if grep -q 'release create\|release upload\|release edit .*--draft=false' "$GH_LOG"; then
      # Post state derives from the create call when one ran:
      # final-state verification catches a missing flag.
      post_draft="${GH_POST_DRAFT:-false}"
      post_prerelease="${GH_POST_PRERELEASE:-false}"
      post_name="${GH_POST_NAME:-}"
      if [ -f "$GH_LOG.state" ]; then
        IFS="$(printf '\t')" read -r post_draft post_prerelease post_name \
          < "$GH_LOG.state"
      fi
      printf '{"isDraft":%s,"isImmutable":true,"isPrerelease":%s,"name":"%s","databaseId":43,"assets":[{"name":"tool.tar.gz","size":%s,"digest":"%s"},{"name":"tool.tar.gz.asc","size":%s,"digest":"%s"},{"name":"SHA256SUMS","size":%s,"digest":"%s"},{"name":"SHA256SUMS.asc","size":%s,"digest":"%s"}]}\n' \
        "$post_draft" "$post_prerelease" "$post_name" \
        "$TOOL_SIZE" "$ASSET_DIGEST" "$SIG_SIZE" "$SIG_DIGEST" \
        "$SUMS_SIZE" "$SUMS_DIGEST" "$SUMS_SIG_SIZE" "$SUMS_SIG_DIGEST"
      exit 0
    fi
    case "${GH_VIEW:-missing}" in
      missing)
        if [ "${GH_SWAP:-}" = "1" ]; then
          printf 'swapped\n' > "$WORK_DIR/dist/tool.tar.gz"
        fi
        echo "release not found" >&2; exit 1 ;;
      published) printf '{"isDraft":false,"isImmutable":true,"isPrerelease":false,"name":"","assets":[{"name":"tool.tar.gz","digest":"%s"},{"name":"tool.tar.gz.asc","digest":"%s"},{"name":"SHA256SUMS","digest":"%s"},{"name":"SHA256SUMS.asc","digest":"%s"}]}\n' "$ASSET_DIGEST" "$SIG_DIGEST" "$SUMS_DIGEST" "$SUMS_SIG_DIGEST" ;;
      draft) printf '{"isDraft":true,"isImmutable":false,"isPrerelease":false,"name":"","databaseId":41,"assets":[]}\n' ;;
      immutable-empty) printf '{"isDraft":false,"isImmutable":true,"isPrerelease":false,"name":"","assets":[]}\n' ;;
      partial) printf '{"isDraft":false,"isImmutable":true,"isPrerelease":false,"name":"","assets":[{"name":"other.tar.gz"}]}\n' ;;
      draft-stale) printf '{"isDraft":true,"isImmutable":false,"isPrerelease":false,"name":"STALE TITLE","databaseId":42,"assets":[{"name":"stale.tar.gz","size":6},{"name":"stale.tar.gz.asc","size":100}]}\n' ;;
      draft-hidden) printf '{"isDraft":true,"isImmutable":false,"isPrerelease":false,"name":"","assets":[{"name":".hidden.tar.gz","size":6},{"name":".hidden.tar.gz.asc","size":100}]}\n' ;;
      draft-signed) printf '{"isDraft":true,"isImmutable":false,"isPrerelease":false,"name":"","assets":[{"name":"tool.tar.gz","size":%s,"digest":"%s"},{"name":"tool.tar.gz.asc","size":%s,"digest":"%s"},{"name":"SHA256SUMS","size":%s,"digest":"%s"},{"name":"SHA256SUMS.asc","size":%s,"digest":"%s"}]}
' "$TOOL_SIZE" "$ASSET_DIGEST" "$SIG_SIZE" "$SIG_DIGEST" "$SUMS_SIZE" "$SUMS_DIGEST" "$SUMS_SIG_SIZE" "$SUMS_SIG_DIGEST" ;;
      draft-title-newline) printf '{"isDraft":true,"isImmutable":false,"isPrerelease":false,"name":"My Title\\n","assets":[{"name":"tool.tar.gz","size":%s,"digest":"%s"},{"name":"tool.tar.gz.asc","size":%s,"digest":"%s"},{"name":"SHA256SUMS","size":%s,"digest":"%s"},{"name":"SHA256SUMS.asc","size":%s,"digest":"%s"}]}\n' "$TOOL_SIZE" "$ASSET_DIGEST" "$SIG_SIZE" "$SIG_DIGEST" "$SUMS_SIZE" "$SUMS_DIGEST" "$SUMS_SIG_SIZE" "$SUMS_SIG_DIGEST" ;;
      draft-lowercase) printf '{"isDraft":true,"isImmutable":false,"isPrerelease":false,"name":"","assets":[{"name":"tool.tar.gz","size":%s,"digest":"%s"},{"name":"tool.tar.gz.asc","size":%s,"digest":"%s"},{"name":"sha256sums","size":%s,"digest":"%s"},{"name":"sha256sums.asc","size":%s,"digest":"%s"}]}\n' "$TOOL_SIZE" "$ASSET_DIGEST" "$SIG_SIZE" "$SIG_DIGEST" "$SUMS_SIZE" "$SUMS_DIGEST" "$SUMS_SIG_SIZE" "$SUMS_SIG_DIGEST" ;;
      draft-unsigned) printf '{"isDraft":true,"isImmutable":false,"isPrerelease":false,"name":"","assets":[{"name":"tool.tar.gz"}]}\n' ;;
      draft-sums-only) printf '{"isDraft":true,"isImmutable":false,"isPrerelease":false,"name":"","assets":[{"name":"SHA256SUMS","size":80},{"name":"SHA256SUMS.asc","size":100}]}\n' ;;
      draft-hijack) printf '{"isDraft":true,"isImmutable":false,"isPrerelease":true,"name":"HIJACKED TITLE","assets":[{"name":"tool.tar.gz","size":6},{"name":"tool.tar.gz.asc","size":100},{"name":"SHA256SUMS","size":80},{"name":"SHA256SUMS.asc","size":100}]}\n' ;;
      mutable-empty) printf '{"isDraft":false,"isImmutable":false,"isPrerelease":false,"name":"","databaseId":44,"assets":[]}\n' ;;
      mutable-partial) printf '{"isDraft":false,"isImmutable":false,"isPrerelease":false,"name":"","databaseId":45,"assets":[{"name":"other.tar.gz","size":6}]}\n' ;;
      published-signed) printf '{"isDraft":false,"isImmutable":true,"isPrerelease":false,"name":"","databaseId":46,"assets":[{"name":"tool.tar.gz","size":%s,"digest":"%s"},{"name":"tool.tar.gz.asc","size":%s,"digest":"%s"},{"name":"SHA256SUMS","size":%s,"digest":"%s"},{"name":"SHA256SUMS.asc","size":%s,"digest":"%s"}]}\n' "$TOOL_SIZE" "$ASSET_DIGEST" "$SIG_SIZE" "$SIG_DIGEST" "$SUMS_SIZE" "$SUMS_DIGEST" "$SUMS_SIG_SIZE" "$SUMS_SIG_DIGEST" ;;
      published-bad-digest) printf '{"isDraft":false,"isImmutable":true,"isPrerelease":false,"name":"","assets":[{"name":"tool.tar.gz","digest":"sha256:0000000000000000000000000000000000000000000000000000000000000000"},{"name":"tool.tar.gz.asc","digest":"%s"},{"name":"SHA256SUMS","digest":"%s"},{"name":"SHA256SUMS.asc","digest":"%s"}]}\n' "$SIG_DIGEST" "$SUMS_DIGEST" "$SUMS_SIG_DIGEST" ;;
      error-inject) printf 'boom\n::add-mask::viewerr\n' >&2; exit 1 ;;
    esac ;;
  "release download")
    dir=""
    while [ $# -gt 0 ]; do
      if [ "$1" = "--dir" ]; then dir="$2"; fi
      shift
    done
    cp "$WORK_DIR/dist/tool.tar.gz" "$WORK_DIR/dist/tool.tar.gz.asc" \
      "$WORK_DIR/dist/SHA256SUMS" "$WORK_DIR/dist/SHA256SUMS.asc" "$dir/"
    if [ "${GH_DOWNLOAD_EXTRA:-}" = "fifo" ]; then mkfifo "$dir/extra"; fi ;;
  "attestation verify")
    if [ "${GH_ATTEST:-ok}" = "fail" ]; then exit 1; fi ;;
  "release create")
    if [ "${GH_CREATE_FAIL:-}" = "1" ]; then
      printf 'boom\n::add-mask::create\n' >&2; exit 1
    fi
    state_draft=false; state_prerelease=false; state_name=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --draft) state_draft=true ;;
        --prerelease) state_prerelease=true ;;
        --title) state_name="$2"; shift ;;
      esac
      shift
    done
    printf '%s\t%s\t%s\n' "$state_draft" "$state_prerelease" "$state_name" \
      > "$GH_LOG.state" ;;
esac
STUB
chmod +x "$tmp/bin/gh"
printf 'bundle\n' > "$tmp/bundle.jsonl"
export PATH="$tmp/bin:$PATH"
export GH_LOG="$tmp/gh.log"

fail() { echo "FAIL: $1" >&2; exit 1; }
run() {
  : > "$GH_LOG"; rm -f "$GH_LOG.state"
  expected_digests="tool.tar.gz $asset_digest"
  bundle="$tmp/bundle.jsonl"
  source_digest="0123456789abcdef0123456789abcdef01234567"
  for arg in "$@"; do
    case "$arg" in
      VALIDATE_ONLY=true|INPUT_MODE=undraft)
        expected_digests=""; bundle=""; source_digest="" ;;
    esac
  done
  env -i PATH="$PATH" GH_LOG="$GH_LOG" WORKING_DIRECTORY="$tmp/work" \
    INPUT_EXPECTED_DIGESTS="$expected_digests" \
    INPUT_ATTESTATION_BUNDLE="$bundle" \
    INPUT_SOURCE_DIGEST="$source_digest" \
    ASSET_DIGEST="$asset_digest" SIG_DIGEST="$sig_digest" \
    SUMS_DIGEST="$sums_digest" SUMS_SIG_DIGEST="$sums_sig_digest" WORK_DIR="$tmp/work" \
    TOOL_SIZE="$tool_size" SIG_SIZE="$sig_size" SUMS_SIZE="$sums_size" SUMS_SIG_SIZE="$sums_sig_size" \
    INPUT_GPG_PUBLIC_KEY="$pubkey" INPUT_GPG_SIGNING_FINGERPRINT="$fpr" \
    GH_TOKEN=fixture INPUT_TAG=v1.2.3 INPUT_REPOSITORY=owner/repo \
    INPUT_ASSETS='dist/*' INPUT_SUBJECT_PATH='dist/*.tar.gz' "$@" bash "$script_dir/release-publish.sh"
}

run
grep -q 'release create v1.2.3' "$GH_LOG" || fail "create on missing release"
grep -q 'release create v1.2.3 .*SHA256SUMS .*tool.tar.gz' "$GH_LOG" \
  || fail "assets ride the create call"
grep -q 'attestation verify .*--repo owner/repo' "$GH_LOG" \
  || fail "attestation repository pinned"
grep -q -- '--notes-file' "$GH_LOG" || fail "notes file used"
if grep -q -- '--generate-notes' "$GH_LOG"; then
  fail "generate-notes reached create"
fi
if grep -q ' dist/' "$GH_LOG"; then
  fail "create uploaded live workspace paths, not the verified snapshot"
fi
# Bytes swapped in the workspace after validation never publish:
# the snapshot taken at publish start is what uploads.
run GH_SWAP=1
printf 'asset\n' > "$tmp/work/dist/tool.tar.gz"
if run INPUT_EXPECTED_DIGESTS= 2>/dev/null; then
  fail "publish without expected digests accepted"
fi
if grep -q 'release create' "$GH_LOG"; then
  fail "unbound publish reached create"
fi
run
grep -q -- '--bundle' "$GH_LOG" || fail "minted attestation bundle verified"
grep -q -- '--source-ref refs/tags/v1.2.3' "$GH_LOG" \
  || fail "publish attestation source ref pinned to the tag"
grep -q -- '--source-digest 0123456789abcdef0123456789abcdef01234567' "$GH_LOG" \
  || fail "publish attestation source digest pinned"
if run INPUT_SOURCE_DIGEST= 2>/dev/null; then
  fail "publish without source digest accepted"
fi
if run INPUT_ATTESTATION_BUNDLE= 2>/dev/null; then
  fail "publish without attestation bundle accepted"
fi
if grep -q 'release create' "$GH_LOG"; then
  fail "unattested publish reached create"
fi
if run GH_ATTEST=fail 2>/dev/null; then
  fail "publish with unverifiable attestation accepted"
fi
if grep -q 'release create' "$GH_LOG"; then
  fail "unverified-attestation publish reached create"
fi

run GH_VIEW=published
if grep -q 'release create' "$GH_LOG"; then
  fail "published release recreated"
fi
run INPUT_MODE=draft GH_VIEW=published
if grep -q 'release create\|release upload' "$GH_LOG"; then
  fail "draft mode touched an exact published release"
fi
run INPUT_MODE=undraft INPUT_SUBJECT_PATH= GH_VIEW=published-signed INPUT_EXPECTED_COUNT=4
if grep -q 'release edit' "$GH_LOG"; then
  fail "undraft edited an exact published release"
fi
if run INPUT_MODE=undraft INPUT_SUBJECT_PATH= INPUT_ASSETS='nonexistent/*' \
    GH_VIEW=draft-signed INPUT_EXPECTED_COUNT=4 2>/dev/null; then
  fail "undraft assets input ignored"
fi
if grep -q 'release edit' "$GH_LOG"; then
  fail "undraft with assets input reached edit"
fi
if run GH_VIEW=published INPUT_TITLE=Other 2>/dev/null; then
  fail "published title mismatch left alone"
fi
run GH_VIEW=mutable-empty
grep -q 'release delete v1.2.3' "$GH_LOG" || fail "mutable asset-less leftover deleted"
grep -q 'release create v1.2.3' "$GH_LOG" || fail "mutable asset-less leftover recreated"
if run GH_VIEW=mutable-partial 2>/dev/null; then
  fail "mutable different-set release accepted"
fi
if grep -q 'release delete\|release create' "$GH_LOG"; then
  fail "mutable different-set release mutated"
fi

run GH_VIEW=draft
grep -q 'release delete v1.2.3' "$GH_LOG" || fail "draft deleted"
grep -q 'release create v1.2.3' "$GH_LOG" || fail "draft recreated"

if run GH_VIEW=immutable-empty 2>/dev/null; then
  fail "immutable asset-less release accepted"
fi

run INPUT_MODE=draft GH_VIEW=draft GH_POST_DRAFT=true
grep -q 'release upload v1.2.3' "$GH_LOG" || fail "draft upload clobber"

run INPUT_MODE=undraft INPUT_SUBJECT_PATH= GH_VIEW=draft-signed INPUT_EXPECTED_COUNT=4
grep -q 'release edit v1.2.3 --draft=false' "$GH_LOG" || fail "undraft"
if run INPUT_MODE=undraft INPUT_SUBJECT_PATH= GH_VIEW=draft-unsigned INPUT_EXPECTED_COUNT=1 2>/dev/null; then
  fail "unsigned draft undrafted"
fi
if run INPUT_MODE=undraft INPUT_SUBJECT_PATH= GH_VIEW=draft INPUT_EXPECTED_COUNT=0 2>/dev/null; then
  fail "asset-less draft undrafted"
fi
run INPUT_MODE=undraft INPUT_SUBJECT_PATH= VALIDATE_ONLY=true GH_VIEW=draft-signed INPUT_EXPECTED_COUNT=4
if grep -q 'release edit' "$GH_LOG"; then
  fail "validate-only undraft edited the release"
fi
if run INPUT_MODE=undraft INPUT_SUBJECT_PATH= GH_VIEW=draft-hidden INPUT_EXPECTED_COUNT=2 2>/dev/null; then
  fail "hidden draft asset undrafted"
fi
if run INPUT_MODE=undraft INPUT_SUBJECT_PATH= GH_VIEW=draft-signed INPUT_EXPECTED_COUNT=4 GH_DOWNLOAD_EXTRA=fifo 2>/dev/null; then
  fail "draft download with a fifo undrafted"
fi
if run INPUT_MODE=undraft INPUT_SUBJECT_PATH= GH_VIEW=draft-sums-only INPUT_EXPECTED_COUNT=2 2>/dev/null; then
  fail "SHA256SUMS-only draft undrafted"
fi
if run INPUT_ASSETS="$(printf 'dist/SHA256SUMS\ndist/SHA256SUMS.asc')" \
    INPUT_SUBJECT_PATH='dist/SHA256SUMS' VALIDATE_ONLY=true \
    GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "SHA256SUMS-only asset set accepted"
fi
run INPUT_MODE=undraft INPUT_SUBJECT_PATH= GH_VIEW=draft-signed INPUT_EXPECTED_COUNT=4 \
  INPUT_SIGNER_WORKFLOW=owner/repo/.github/workflows/release.yml
grep -q -- '--signer-workflow owner/repo/.github/workflows/release.yml' "$GH_LOG" \
  || fail "signer workflow pinned"
grep -q -- '--source-ref refs/tags/v1.2.3' "$GH_LOG" \
  || fail "attestation source ref pinned to the tag"
grep -q -- '--source-digest 0123456789abcdef0123456789abcdef01234567' "$GH_LOG" \
  || fail "undraft attestation source digest pinned to the tag commit"
if run INPUT_MODE=undraft INPUT_SUBJECT_PATH= GH_VIEW=draft-signed INPUT_EXPECTED_COUNT=4 GH_ATTEST=fail 2>/dev/null; then
  fail "unattested draft undrafted"
fi
grep -q 'attestation verify' "$GH_LOG" || fail "undraft attestation verified"
if run INPUT_MODE=undraft INPUT_SUBJECT_PATH= GH_VIEW=draft-hijack INPUT_EXPECTED_COUNT=4 2>/dev/null; then
  fail "hijacked draft metadata undrafted"
fi
if run GH_VIEW=partial 2>/dev/null; then
  fail "partial published release left alone"
fi
run INPUT_MODE=draft GH_VIEW=draft-stale GH_POST_DRAFT=true
grep -q 'release delete-asset v1.2.3 stale.tar.gz' "$GH_LOG" || fail "stale draft asset deleted"
grep -q 'api -X PATCH repos/owner/repo/releases/42' "$GH_LOG" || fail "draft metadata patched"
grep -q -- '-f name= -F body=@' "$GH_LOG" || fail "stale draft title and notes cleared"
grep -q -- '-F prerelease=false -F draft=true' "$GH_LOG" \
  || fail "draft recovery PATCH fields"
if run INPUT_MODE=draft GH_VIEW=mutable-partial 2>/dev/null; then
  fail "draft mode on different published set accepted"
fi

run INPUT_TAG=1.2.3-rc.1 GH_POST_PRERELEASE=true
grep -q -- '--prerelease' "$GH_LOG" || fail "prerelease auto"
# Draft and title on a missing release ride the create call;
# the stub post state derives from it, so a missing flag fails
# final-state verification here.
run INPUT_MODE=draft
grep -q 'release create v1.2.3 .*--draft' "$GH_LOG" || fail "draft on missing"
run INPUT_TITLE='My Title'
grep -q -- '--title My Title' "$GH_LOG" || fail "title on create"

if run INPUT_ASSETS='dist/tool.tar.gz' 2>/dev/null; then
  fail "unsigned asset set accepted"
fi
if run INPUT_ASSETS='dist/*.zip' 2>/dev/null; then
  fail "empty asset glob accepted"
fi
if run INPUT_SUBJECT_PATH='dist/*' VALIDATE_ONLY=true GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "signature and checksum subjects accepted"
fi
if run INPUT_ASSETS='my dist/*' 2>/dev/null; then
  fail "whitespace glob entry accepted"
fi
# shellcheck disable=SC2016
if run INPUT_ASSETS='dist/$(touch${IFS}pwned)*' 2>/dev/null; then
  fail "command substitution glob entry accepted"
fi
test ! -e "$tmp/work/pwned" || fail "glob entry executed a command"
sign_file() {
  GNUPGHOME="$tmp/gnupg" gpg --batch --yes --pinentry-mode loopback --passphrase '' \
    --detach-sign --armor --local-user "$fpr" -o "$1.asc" "$1"
}
printf 'hidden\n' > "$tmp/work/dist/.hidden.tar.gz"
printf 'garbage\n' > "$tmp/work/dist/.hidden.tar.gz.asc"
if run INPUT_ASSETS="$(printf 'dist/.hidden.tar.gz\ndist/.hidden.tar.gz.asc\ndist/tool.tar.gz\ndist/tool.tar.gz.asc')" 2>/dev/null; then
  fail "hidden asset with garbage signature accepted"
fi
rm "$tmp/work/dist/.hidden.tar.gz" "$tmp/work/dist/.hidden.tar.gz.asc"
printf 'spaced\n' > "$tmp/work/dist/a b.tar.gz"
sign_file "$tmp/work/dist/a b.tar.gz"
printf 'unsigned\n' > "$tmp/work/dist/a"
if run INPUT_ASSETS="$(printf 'dist/a?b.tar.gz\ndist/a?b.tar.gz.asc\ndist/a')" \
    INPUT_SUBJECT_PATH='dist/a?b.tar.gz' 2>/dev/null; then
  fail "space name dropped a later unsigned asset"
fi
rm "$tmp/work/dist/a b.tar.gz" "$tmp/work/dist/a b.tar.gz.asc" "$tmp/work/dist/a"
printf 'glob\n' > "$tmp/work/dist/tool[1].tar.gz"
sign_file "$tmp/work/dist/tool[1].tar.gz"
if run INPUT_ASSETS="$(printf 'dist/tool[1].tar.gz\ndist/tool[1].tar.gz.asc')" \
    INPUT_SUBJECT_PATH='dist/tool[1].tar.gz' 2>/dev/null; then
  fail "glob character asset name accepted"
fi
rm "$tmp/work/dist/tool[1].tar.gz" "$tmp/work/dist/tool[1].tar.gz.asc"
mkdir -p "$tmp/work/dist-eof"
printf 'eof\n' > "$tmp/work/dist-eof/EOF"
sign_file "$tmp/work/dist-eof/EOF"
printf '%s  EOF\n' "$(sha256_of "$tmp/work/dist-eof/EOF" | awk '{print $1}')" \
  > "$tmp/work/dist-eof/SHA256SUMS"
sign_file "$tmp/work/dist-eof/SHA256SUMS"
: > "$tmp/out"
run INPUT_ASSETS='dist-eof/*' \
  INPUT_SUBJECT_PATH='dist-eof/EOF' VALIDATE_ONLY=true GITHUB_OUTPUT="$tmp/out"
grep -q '/dist-eof/EOF$' "$tmp/out" || fail "EOF subject emitted"
grep -q '^subjects<<subjects-' "$tmp/out" || fail "random output delimiter"
if grep -qx 'EOF' "$tmp/out"; then
  fail "fixed EOF output delimiter"
fi
mkdir -p "$tmp/work/dist-garbage"
printf 'asset\n' > "$tmp/work/dist-garbage/tool.tar.gz"
sign_file "$tmp/work/dist-garbage/tool.tar.gz"
printf 'garbage not checksums\n' > "$tmp/work/dist-garbage/SHA256SUMS"
sign_file "$tmp/work/dist-garbage/SHA256SUMS"
if run INPUT_ASSETS='dist-garbage/*' \
    INPUT_SUBJECT_PATH='dist-garbage/tool.tar.gz' VALIDATE_ONLY=true \
    GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "signed garbage checksums accepted"
fi
mkdir -p "$tmp/work/dist-nocheck"
printf 'asset\n' > "$tmp/work/dist-nocheck/tool.tar.gz"
sign_file "$tmp/work/dist-nocheck/tool.tar.gz"
if run INPUT_ASSETS='dist-nocheck/*' \
    INPUT_SUBJECT_PATH='dist-nocheck/tool.tar.gz' VALIDATE_ONLY=true \
    GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "asset set without SHA256SUMS accepted"
fi
if run WORKING_DIRECTORY='wd/+(dist)' VALIDATE_ONLY=true \
    GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "extglob working-directory accepted"
fi
if run WORKING_DIRECTORY='../outside' VALIDATE_ONLY=true \
    GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "dotdot working-directory accepted"
fi
mkdir -p "$tmp/work/--repo=evil"
printf 'asset\n' > "$tmp/work/--repo=evil/tool.tar.gz"
sign_file "$tmp/work/--repo=evil/tool.tar.gz"
if run INPUT_ASSETS="$(printf -- '--repo=evil/tool.tar.gz.asc\n--repo=evil/tool.tar.gz')" \
    INPUT_SUBJECT_PATH='--repo=evil/tool.tar.gz' VALIDATE_ONLY=true \
    GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "leading-dash asset path accepted"
fi
printf 'asset\n' > "$tmp/work/dist/a,b.tar.gz"
sign_file "$tmp/work/dist/a,b.tar.gz"
if run INPUT_ASSETS="$(printf 'dist/a,b.tar.gz\ndist/a,b.tar.gz.asc\ndist/SHA256SUMS\ndist/SHA256SUMS.asc')" \
    INPUT_SUBJECT_PATH='dist/a,b.tar.gz' VALIDATE_ONLY=true \
    GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "comma asset name accepted"
fi
rm "$tmp/work/dist/a,b.tar.gz" "$tmp/work/dist/a,b.tar.gz.asc"
if run INPUT_SUBJECT_PATH='~/dist/tool.tar.gz' VALIDATE_ONLY=true \
    GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "tilde subject-path accepted"
fi
mkdir -p "$tmp/work/di#st"
cp "$tmp/work/dist/tool.tar.gz" "$tmp/work/dist/tool.tar.gz.asc" \
  "$tmp/work/dist/SHA256SUMS" "$tmp/work/dist/SHA256SUMS.asc" "$tmp/work/di#st/"
if run INPUT_ASSETS='di#st/*' INPUT_SUBJECT_PATH='di#st/tool.tar.gz' \
    VALIDATE_ONLY=true GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "hash in asset directory accepted"
fi
# A second key in the public-key input is rejected outright,
# crafted UID or not.
mkdir -p "$tmp/gnupg-attacker" "$tmp/work/dist-attacker"
chmod 700 "$tmp/gnupg-attacker"
GNUPGHOME="$tmp/gnupg-attacker" gpg --batch --pinentry-mode loopback \
  --passphrase '' --quick-gen-key "VALIDSIG $fpr <a@example.invalid>" \
  ed25519 sign never 2>/dev/null
cp "$tmp/work/dist/tool.tar.gz" "$tmp/work/dist/SHA256SUMS" \
  "$tmp/work/dist-attacker/"
for attacker_file in tool.tar.gz SHA256SUMS; do
  GNUPGHOME="$tmp/gnupg-attacker" gpg --batch --yes --pinentry-mode loopback \
    --passphrase '' --detach-sign --armor \
    -o "$tmp/work/dist-attacker/$attacker_file.asc" \
    "$tmp/work/dist-attacker/$attacker_file"
done
attacker_pubkey=$(GNUPGHOME="$tmp/gnupg-attacker" gpg --batch --export --armor)
if run INPUT_ASSETS='dist-attacker/*' \
    INPUT_SUBJECT_PATH='dist-attacker/tool.tar.gz' VALIDATE_ONLY=true \
    GITHUB_OUTPUT="$tmp/out" \
    INPUT_GPG_PUBLIC_KEY="$(printf '%s\n%s' "$pubkey" "$attacker_pubkey")" \
    2>/dev/null; then
  fail "crafted-UID second key accepted"
fi
mkdir -p "$tmp/work/dist-deb"
cp "$tmp/work/dist/tool.tar.gz" "$tmp/work/dist-deb/"
printf 'deb\n' > "$tmp/work/dist-deb/tool.deb"
sign_file "$tmp/work/dist-deb/tool.tar.gz"
sign_file "$tmp/work/dist-deb/tool.deb"
{ printf '%s  tool.tar.gz\n' \
    "$(sha256_of "$tmp/work/dist-deb/tool.tar.gz" | awk '{print $1}')"
  printf '%s  tool.deb\n' \
    "$(sha256_of "$tmp/work/dist-deb/tool.deb" | awk '{print $1}')"
} > "$tmp/work/dist-deb/SHA256SUMS"
sign_file "$tmp/work/dist-deb/SHA256SUMS"
if run INPUT_ASSETS='dist-deb/*' INPUT_SUBJECT_PATH='dist-deb/*.tar.gz' \
    VALIDATE_ONLY=true GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "deb outside subject-path accepted"
fi
run INPUT_ASSETS='dist-deb/*' \
  INPUT_SUBJECT_PATH="$(printf 'dist-deb/tool.tar.gz\ndist-deb/tool.deb')" \
  VALIDATE_ONLY=true GITHUB_OUTPUT="$tmp/out"
mkdir -p "$tmp/work/dist-aux"
printf 'asset\n' > "$tmp/work/dist-aux/aux.tar.gz"
sign_file "$tmp/work/dist-aux/aux.tar.gz"
printf '%s  aux.tar.gz\n' \
  "$(sha256_of "$tmp/work/dist-aux/aux.tar.gz" | awk '{print $1}')" \
  > "$tmp/work/dist-aux/SHA256SUMS"
sign_file "$tmp/work/dist-aux/SHA256SUMS"
if run INPUT_ASSETS='dist-aux/*' INPUT_SUBJECT_PATH='dist-aux/aux.tar.gz' \
    VALIDATE_ONLY=true GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "reserved Windows asset name accepted"
fi
mkdir -p "$tmp/work/wd/dist"
cp "$tmp/work/dist/tool.tar.gz" "$tmp/work/dist/tool.tar.gz.asc" \
  "$tmp/work/dist/SHA256SUMS" "$tmp/work/dist/SHA256SUMS.asc" "$tmp/work/wd/dist/"
: > "$tmp/out"
run WORKING_DIRECTORY="$tmp/work/wd/." VALIDATE_ONLY=true GITHUB_OUTPUT="$tmp/out"
grep -q '/wd/dist/tool.tar.gz$' "$tmp/out" || fail "normalized subject emitted"
if grep -q '/\./' "$tmp/out"; then
  fail "dot component in emitted subject"
fi
mkdir -p "$tmp/work/dist-dotdot"
printf 'asset\n' > "$tmp/work/dist-dotdot/tool..tar.gz"
sign_file "$tmp/work/dist-dotdot/tool..tar.gz"
printf '%s  tool..tar.gz\n' \
  "$(sha256_of "$tmp/work/dist-dotdot/tool..tar.gz" | awk '{print $1}')" \
  > "$tmp/work/dist-dotdot/SHA256SUMS"
sign_file "$tmp/work/dist-dotdot/SHA256SUMS"
run INPUT_ASSETS="$(printf 'dist-dotdot/tool..tar.gz\ndist-dotdot/tool..tar.gz.asc\ndist-dotdot/SHA256SUMS\ndist-dotdot/SHA256SUMS.asc')" \
  INPUT_SUBJECT_PATH='dist-dotdot/tool..tar.gz' \
  VALIDATE_ONLY=true GITHUB_OUTPUT="$tmp/out"
mkdir -p "$tmp/outside-pub"
cp "$tmp/work/dist/tool.tar.gz" "$tmp/work/dist/tool.tar.gz.asc" \
  "$tmp/work/dist/SHA256SUMS" "$tmp/work/dist/SHA256SUMS.asc" "$tmp/outside-pub/"
if run INPUT_ASSETS='.*/outside-pub/*' \
    INPUT_SUBJECT_PATH='.*/outside-pub/tool.tar.gz' \
    VALIDATE_ONLY=true GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "glob escape outside the working directory accepted"
fi
if run INPUT_ASSETS='dist/**/*.tar.gz' VALIDATE_ONLY=true \
    GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "recursive glob accepted"
fi
mkdir -p "$tmp/work/dist-sha1"
cp "$tmp/work/dist/tool.tar.gz" "$tmp/work/dist/SHA256SUMS" "$tmp/work/dist-sha1/"
for sha1_file in tool.tar.gz SHA256SUMS; do
  GNUPGHOME="$tmp/gnupg" gpg --batch --yes --pinentry-mode loopback \
    --passphrase '' --digest-algo SHA1 --detach-sign --armor \
    --local-user "$fpr" -o "$tmp/work/dist-sha1/$sha1_file.asc" \
    "$tmp/work/dist-sha1/$sha1_file" 2>/dev/null
done
if run INPUT_ASSETS='dist-sha1/*' INPUT_SUBJECT_PATH='dist-sha1/tool.tar.gz' \
    VALIDATE_ONLY=true GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "SHA1 signature accepted"
fi
# Internal // and /./ spellings normalize on every bash version.
run INPUT_ASSETS='dist//*' INPUT_SUBJECT_PATH='dist/./*.tar.gz' \
  VALIDATE_ONLY=true GITHUB_OUTPUT="$tmp/out"
run WORKING_DIRECTORY="$tmp/work/./wd" VALIDATE_ONLY=true GITHUB_OUTPUT="$tmp/out"
# A tag that no longer names the run commit never publishes:
# create and draft update re-resolve it before mutating.
if run GH_TAG_SHA=ffffffffffffffffffffffffffffffffffffffff 2>/dev/null; then
  fail "publish under a moved tag accepted"
fi
if grep -q 'release create' "$GH_LOG"; then
  fail "moved-tag publish reached create"
fi
if run INPUT_MODE=draft GH_VIEW=draft-stale GH_POST_DRAFT=true \
    GH_TAG_SHA=ffffffffffffffffffffffffffffffffffffffff 2>/dev/null; then
  fail "draft update under a moved tag accepted"
fi
if grep -q 'release delete-asset\|release upload' "$GH_LOG"; then
  fail "moved-tag draft update mutated the draft"
fi
# Annotated tags peel however deeply nested, and a tag that
# moves between undraft verification and publishing fails.
run INPUT_MODE=undraft INPUT_SUBJECT_PATH= GH_VIEW=draft-signed \
  INPUT_EXPECTED_COUNT=4 GH_TAG_NESTED=1
grep -q 'release edit' "$GH_LOG" || fail "nested annotated tag undraft"
if run INPUT_MODE=undraft INPUT_SUBJECT_PATH= GH_VIEW=draft-signed \
    INPUT_EXPECTED_COUNT=4 GH_TAG_MOVE=1 2>/dev/null; then
  fail "undraft under a tag moved during verification accepted"
fi
if grep -q 'release edit' "$GH_LOG"; then
  fail "moved-tag undraft reached edit"
fi
# A crafted UID spelling a VALIDSIG line on the one pinned key
# never substitutes for a valid signature: the asset is
# tampered after signing, so verification fails and only the
# BADSIG line carries the crafted text.
mkdir -p "$tmp/gnupg-crafted" "$tmp/work/dist-crafted"
chmod 700 "$tmp/gnupg-crafted"
GNUPGHOME="$tmp/gnupg-crafted" gpg --batch --pinentry-mode loopback \
  --passphrase '' --quick-gen-key 'Crafted <c@example.invalid>' \
  ed25519 cert never 2>/dev/null
crafted_primary=$(GNUPGHOME="$tmp/gnupg-crafted" gpg --batch \
  --list-keys --with-colons | awk -F: '/^fpr:/ { print $10; exit }')
GNUPGHOME="$tmp/gnupg-crafted" gpg --batch --pinentry-mode loopback \
  --passphrase '' --quick-add-key "$crafted_primary" ed25519 sign 30d 2>/dev/null
crafted_sub=$(GNUPGHOME="$tmp/gnupg-crafted" gpg --batch \
  --list-keys --with-colons | awk -F: '/^fpr:/ { f = $10 } END { print f }')
GNUPGHOME="$tmp/gnupg-crafted" gpg --batch --pinentry-mode loopback \
  --passphrase '' --quick-add-uid "$crafted_primary" \
  "Evil [GNUPG:] VALIDSIG $crafted_sub 2026-01-01 1767225600 0 4 0 1 10 00 $crafted_primary <evil@example.invalid>" 2>/dev/null
printf 'asset\n' > "$tmp/work/dist-crafted/tool.tar.gz"
printf '%s  tool.tar.gz\n' \
  "$(sha256_of "$tmp/work/dist-crafted/tool.tar.gz" | awk '{print $1}')" \
  > "$tmp/work/dist-crafted/SHA256SUMS"
for crafted_file in tool.tar.gz SHA256SUMS; do
  GNUPGHOME="$tmp/gnupg-crafted" gpg --batch --yes --pinentry-mode loopback \
    --passphrase '' --detach-sign --armor --digest-algo SHA256 \
    --local-user "$crafted_sub" \
    -o "$tmp/work/dist-crafted/$crafted_file.asc" \
    "$tmp/work/dist-crafted/$crafted_file"
done
printf 'tampered\n' > "$tmp/work/dist-crafted/tool.tar.gz"
crafted_pubkey=$(GNUPGHOME="$tmp/gnupg-crafted" gpg --batch --export --armor)
if run INPUT_ASSETS='dist-crafted/*' \
    INPUT_SUBJECT_PATH='dist-crafted/tool.tar.gz' VALIDATE_ONLY=true \
    GITHUB_OUTPUT="$tmp/out" INPUT_GPG_PUBLIC_KEY="$crafted_pubkey" \
    INPUT_GPG_SIGNING_FINGERPRINT="$crafted_sub" 2>/dev/null; then
  fail "crafted-UID VALIDSIG spelling accepted"
fi
# An uppercase checksum suffix is not a primary asset.
mkdir -p "$tmp/work/dist-upper"
cp "$tmp/work/dist/tool.tar.gz" "$tmp/work/dist/tool.tar.gz.asc" \
  "$tmp/work/dist/SHA256SUMS" "$tmp/work/dist/SHA256SUMS.asc" \
  "$tmp/work/dist-upper/"
printf '%s  tool.tar.gz\n' \
  "$(sha256_of "$tmp/work/dist-upper/tool.tar.gz" | awk '{print $1}')" \
  > "$tmp/work/dist-upper/tool.tar.gz.SHA256"
sign_file "$tmp/work/dist-upper/tool.tar.gz.SHA256"
if run INPUT_ASSETS='dist-upper/*' \
    INPUT_SUBJECT_PATH='dist-upper/tool.tar.gz' VALIDATE_ONLY=true \
    GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "uppercase .SHA256 asset accepted"
fi
# Canonical checksum bytes end with a newline.
mkdir -p "$tmp/work/dist-noeol"
cp "$tmp/work/dist/tool.tar.gz" "$tmp/work/dist/tool.tar.gz.asc" \
  "$tmp/work/dist-noeol/"
printf '%s  tool.tar.gz' \
  "$(sha256_of "$tmp/work/dist-noeol/tool.tar.gz" | awk '{print $1}')" \
  > "$tmp/work/dist-noeol/SHA256SUMS"
sign_file "$tmp/work/dist-noeol/SHA256SUMS"
if run INPUT_ASSETS='dist-noeol/*' \
    INPUT_SUBJECT_PATH='dist-noeol/tool.tar.gz' VALIDATE_ONLY=true \
    GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "SHA256SUMS without trailing newline accepted"
fi
printf '%s  tool.tar.gz\n' \
  "$(sha256_of "$tmp/work/dist-noeol/tool.tar.gz" | awk '{print $1}')" \
  > "$tmp/work/dist-noeol/SHA256SUMS"
sign_file "$tmp/work/dist-noeol/SHA256SUMS"
printf '%s  tool.tar.gz' \
  "$(sha256_of "$tmp/work/dist-noeol/tool.tar.gz" | awk '{print $1}')" \
  > "$tmp/work/dist-noeol/tool.tar.gz.sha256"
sign_file "$tmp/work/dist-noeol/tool.tar.gz.sha256"
if run INPUT_ASSETS='dist-noeol/*' \
    INPUT_SUBJECT_PATH='dist-noeol/tool.tar.gz' VALIDATE_ONLY=true \
    GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "per-asset checksum without trailing newline accepted"
fi
# An exact published set under a moved tag is not left alone.
if run GH_VIEW=published \
    GH_TAG_SHA=ffffffffffffffffffffffffffffffffffffffff 2>/dev/null; then
  fail "exact published set under a moved tag left alone"
fi
# Malformed tags and empty prerelease fail before any work.
if run INPUT_TAG=v01.2.3 VALIDATE_ONLY=true GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "leading-zero tag accepted"
fi
if run INPUT_TAG=v1.2.3. VALIDATE_ONLY=true GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "trailing-dot tag accepted"
fi
if run INPUT_PRERELEASE= VALIDATE_ONLY=true GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "empty prerelease accepted"
fi
mkdir -p "$tmp/work/my dir/dist"
cp "$tmp/work/dist/tool.tar.gz" "$tmp/work/dist/tool.tar.gz.asc" \
  "$tmp/work/dist/SHA256SUMS" "$tmp/work/dist/SHA256SUMS.asc" \
  "$tmp/work/my dir/dist/"
if run WORKING_DIRECTORY="$tmp/work/my dir" VALIDATE_ONLY=true \
    GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "spaced working-directory accepted"
fi
# The checksum file name is exact, not case-folded.
mkdir -p "$tmp/work/dist-lower"
cp "$tmp/work/dist/tool.tar.gz" "$tmp/work/dist/tool.tar.gz.asc" \
  "$tmp/work/dist-lower/"
cp "$tmp/work/dist/SHA256SUMS" "$tmp/work/dist-lower/sha256sums"
sign_file "$tmp/work/dist-lower/sha256sums"
if run INPUT_ASSETS='dist-lower/*' \
    INPUT_SUBJECT_PATH='dist-lower/tool.tar.gz' VALIDATE_ONLY=true \
    GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "lowercase sha256sums accepted"
fi
if run INPUT_MODE=undraft INPUT_SUBJECT_PATH= GH_VIEW=draft-lowercase \
    INPUT_EXPECTED_COUNT=4 2>/dev/null; then
  fail "lowercase sha256sums draft undrafted"
fi
if grep -q 'release edit' "$GH_LOG"; then
  fail "lowercase sha256sums undraft reached edit"
fi
if run INPUT_TITLE=' Title ' VALIDATE_ONLY=true GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "whitespace-padded title accepted"
fi
if run INPUT_TOKEN_PRESENT=false VALIDATE_ONLY=true GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "empty token accepted in validate step"
fi
if run GH_VIEW=published-bad-digest 2>/dev/null; then
  fail "exact published set with a bad digest left alone"
fi
# Crafted names and gh error text cannot inject log commands.
mkdir -p "$tmp/work/dist-evil"
printf 'asset\n' > "$tmp/work/dist-evil/"$'evil\n::add-mask::pwned.tar.gz'
run INPUT_ASSETS='dist-evil/*' INPUT_SUBJECT_PATH='dist-evil/*.tar.gz' \
  VALIDATE_ONLY=true GITHUB_OUTPUT="$tmp/out" >"$tmp/log" 2>&1 \
  && fail "newline asset name accepted"
if grep -q '^::add-mask' "$tmp/log"; then
  fail "workflow command injected through asset name"
fi
run GH_VIEW=error-inject >"$tmp/log" 2>&1 \
  && fail "gh view error accepted"
if grep -q '^::add-mask' "$tmp/log"; then
  fail "workflow command injected through gh error text"
fi
# The composite wiring carries no source digest in undraft.
grep -q "INPUT_SOURCE_DIGEST: \${{ inputs.mode != 'undraft'" \
  "$script_dir/action.yml" || fail "undraft source digest wiring"
if run INPUT_MODE=undraft INPUT_SUBJECT_PATH= GH_VIEW=draft-title-newline \
    INPUT_EXPECTED_COUNT=4 INPUT_TITLE='My Title' 2>/dev/null; then
  fail "draft title with trailing newline accepted"
fi
run INPUT_MODE=undraft INPUT_SUBJECT_PATH= GH_VIEW=error-inject \
  INPUT_EXPECTED_COUNT=4 >"$tmp/log" 2>&1 \
  && fail "undraft gh view error accepted"
if grep -q '^::add-mask' "$tmp/log"; then
  fail "workflow command injected through undraft gh error"
fi
# A plain-call external failure prints its stderr, sanitized.
run GH_CREATE_FAIL=1 >"$tmp/log" 2>&1 && fail "create failure accepted"
grep -q '^ext: boom' "$tmp/log" || fail "create failure stderr swallowed"
if grep -q '^::add-mask' "$tmp/log"; then
  fail "workflow command injected through create error"
fi
# A future-dated signature never verifies.
mkdir -p "$tmp/work/dist-future"
cp "$tmp/work/dist/tool.tar.gz" "$tmp/work/dist/SHA256SUMS" \
  "$tmp/work/dist-future/"
future_time=$(date -u -v+2d +%Y%m%dT%H%M%S 2>/dev/null ||
  date -u -d '+2 days' +%Y%m%dT%H%M%S)
for future_file in tool.tar.gz SHA256SUMS; do
  GNUPGHOME="$tmp/gnupg" gpg --batch --yes --pinentry-mode loopback \
    --passphrase '' --faked-system-time "$future_time" \
    --detach-sign --armor --digest-algo SHA256 --local-user "$fpr" \
    -o "$tmp/work/dist-future/$future_file.asc" \
    "$tmp/work/dist-future/$future_file" 2>/dev/null
done
if run INPUT_ASSETS='dist-future/*' \
    INPUT_SUBJECT_PATH='dist-future/tool.tar.gz' VALIDATE_ONLY=true \
    GITHUB_OUTPUT="$tmp/out" 2>/dev/null; then
  fail "future-dated signature accepted"
fi

# The validate step pins the publish-only inputs empty
# against an inherited job environment.
grep -qF 'INPUT_EXPECTED_DIGESTS: ""' "$script_dir/action.yml" \
  || fail "action does not pin inherited job env: INPUT_EXPECTED_DIGESTS"
grep -qF 'INPUT_ATTESTATION_BUNDLE: ""' "$script_dir/action.yml" \
  || fail "action does not pin inherited job env: INPUT_ATTESTATION_BUNDLE"
grep -qF 'INPUT_SOURCE_DIGEST: ""' "$script_dir/action.yml" \
  || fail "action does not pin inherited job env: INPUT_SOURCE_DIGEST"

echo "release-publish tests pass"
