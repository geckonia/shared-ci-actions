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
# Untagged, digest-only, and ARG-tag forms naming the image
# fail closed: none of them names a comparable tag, and a
# matching stage elsewhere must not cover for them.
# shellcheck disable=SC2016 # the ARG forms are literal Dockerfile text
for form in 'FROM rust' 'FROM rust@sha256:abc123' \
    'FROM rust:$TAG' 'FROM rust:${TAG}' 'FROM docker.io/library/rust'; do
  printf 'FROM rust:1.96.1 AS build\n%s\n' "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "uncomparable form accepted: $form"
  grep -q 'no comparable tag' "$tmp/log" \
    || fail "uncomparable form unnamed: $form"
done
# A digest beside a tag still compares by the tag.
printf 'FROM rust:1.96.1@sha256:abc123 AS build\n' >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "tagged digest"; }
echo "toolchain-drift tests passed"
