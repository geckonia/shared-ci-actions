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
echo "toolchain-drift tests passed"
