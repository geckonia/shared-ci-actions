#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
printf '[toolchain]\nchannel = "1.96.1"\n' >"$tmp/rust-toolchain.toml"
run() { (cd "$tmp" && DOCKERFILE=Dockerfile TOOLCHAIN_FILE=rust-toolchain.toml IMAGE=rust WORKING_DIRECTORY=. bash "$here/toolchain-drift.sh"); }
printf 'FROM rust:1.96.1-slim AS build\nFROM debian:bookworm\n' >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "matching"; }
printf 'FROM rust:1.95.0 AS build\n' >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "drift accepted"
grep -q drifts "$tmp/log" || fail "drift message"
printf 'FROM debian:bookworm\n' >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "missing rust stage accepted"
# Untagged and digest-only forms naming the image fail
# closed: none of them names a comparable tag, and a matching
# stage elsewhere must not cover for them.
for form in 'FROM rust' 'FROM rust@sha256:abc123' \
    'FROM docker.io/library/rust'; do
  printf 'FROM rust:1.96.1 AS build\n%s\n' "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "uncomparable form accepted: $form"
  grep -q 'no comparable tag' "$tmp/log" \
    || fail "uncomparable form unnamed: $form"
done
# A digest beside a tag still compares by the tag.
printf 'FROM rust:1.96.1@sha256:abc123 AS build\n' >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "tagged digest"; }
# A FROM ref containing a build argument fails closed naming
# the ref, beside a matching stage too: the image it resolves
# to cannot be checked against the channel.
# shellcheck disable=SC2016 # the ARG forms are literal Dockerfile text
for ref in '${RUST_IMAGE}' '$RUST_IMAGE' 'rust:$TAG' 'rust:${TAG}' \
    '${REGISTRY}/rust:1.96.1' 'debian:${DEBIAN_TAG}'; do
  printf 'FROM rust:1.96.1 AS build\nFROM %s AS runtime\n' "$ref" \
    >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "ARG image ref accepted: $ref"
  grep -qF "$ref" "$tmp/log" || fail "ARG image ref unnamed: $ref"
  grep -q 'build argument' "$tmp/log" \
    || fail "ARG image ref reason unnamed: $ref"
done
# shellcheck disable=SC2016 # the ARG forms are literal Dockerfile text
printf 'FROM rust:1.96.1 AS build\nFROM --platform=$BUILDPLATFORM ${RUST_IMAGE} AS runtime\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "ARG image ref behind platform accepted"
# shellcheck disable=SC2016 # the ARG form is literal Dockerfile text
grep -qF '${RUST_IMAGE}' "$tmp/log" \
  || fail "ARG image ref behind platform unnamed"
# A build argument in --platform is not an image ref: the
# image beside it still compares.
# shellcheck disable=SC2016 # the ARG forms are literal Dockerfile text
printf 'FROM --platform=$BUILDPLATFORM rust:1.96.1 AS build\nFROM --platform=${BUILDPLATFORM} debian:bookworm AS runtime\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "ARG platform"; }
# A comment line inside a continuation does not end it: the
# split FROM still counts, matching or drifting, beside a
# matching stage too.
printf 'FROM rust:1.96.1 AS build\nFROM \\\n# comment\nrust:1.95.0 AS runtime\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "drift behind a continuation comment accepted"
grep -q 'tag 1.95.0 drifts' "$tmp/log" \
  || fail "drift behind a continuation comment unnamed"
printf 'FROM \\\n  # comment\n  rust:1.96.1 AS build\n' >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "matching split FROM"; }
# A non-backslash escape directive changes the continuation
# character, so the FROM lines cannot be checked as written:
# it fails closed naming the directive, beside a matching
# stage too. The backslash directive stays allowed.
# shellcheck disable=SC2016 # the escape form is literal Dockerfile text
printf '# escape=`\nFROM rust:1.96.1 AS build\nFROM rust:1.95.0 `\nAS runtime\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "backtick escape directive accepted"
grep -qF "escape directive '\`'" "$tmp/log" \
  || fail "escape directive unnamed"
printf '# escape=\\\nFROM rust:1.96.1 AS build\n' >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "backslash escape directive"; }
echo "toolchain-drift tests passed"
