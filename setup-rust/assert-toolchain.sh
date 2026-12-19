#!/usr/bin/env bash
# Assert the rustc in the working directory is the toolchain
# the caller asked for. A rust-toolchain.toml in the working
# directory pins the toolchain there, past the install step.
set -euo pipefail
toolchain=${TOOLCHAIN:-}
rustc --version
case "$toolchain" in
  stable|beta|nightly)
    actual=$(rustc --version | cut -d' ' -f2)
    channel=$(rustc "+$toolchain" --version | cut -d' ' -f2)
    if [ "$actual" != "$channel" ]; then
      echo "rustc $actual, expected $toolchain $channel" >&2
      exit 1
    fi
    ;;
  [0-9]*.[0-9]*)
    actual=$(rustc --version | cut -d' ' -f2)
    if ! [[ "$actual" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
      || { [ "$actual" != "$toolchain" ] && [[ "$actual" != "$toolchain".* ]]; }; then
      echo "rustc $actual, expected $toolchain" >&2
      exit 1
    fi
    ;;
  *)
    echo "invalid toolchain input: $toolchain" >&2
    exit 2
    ;;
esac
