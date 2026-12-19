#!/usr/bin/env bash
# cargo-deny policy check with the pinned upstream prebuilt
# binary, verified by sha256. The Docker action image pulls a
# Rust image at build time and rate-limits on hosted runners;
# the prebuilt binary needs no toolchain. Linux x86_64 only:
# the pinned artifact is the x86_64 musl build, and another
# platform fails with that named. Feature selection stays with
# deny.toml; --all-features passes only when the input asks.
set -euo pipefail

manifest=${INPUT_MANIFEST-Cargo.toml}
audit=${INPUT_AUDIT-false}
all_features=${INPUT_ALL_FEATURES-false}
case "$audit" in
  true|false) ;;
  *)
    echo "invalid audit input: $audit (want true or false)" >&2
    exit 2
    ;;
esac
case "$all_features" in
  true|false) ;;
  *)
    echo "invalid all-features input: $all_features (want true or false)" >&2
    exit 2
    ;;
esac
case "$manifest" in
  ""|/*|..|../*|*/..|*/../*)
    echo "invalid manifest input: $manifest" >&2
    exit 2
    ;;
esac
if [ ! -f "$manifest" ]; then
  echo "manifest not found: $manifest" >&2
  exit 2
fi
if [ "$(uname -s)" != Linux ] || [ "$(uname -m)" != x86_64 ]; then
  echo "rust-deny needs a Linux x86_64 runner" >&2
  exit 2
fi

version=0.21.0
audit_version=0.23.0
sha256=a2170b854ff697e79e39c4c538981c9c1bdd803addbae6719a4cb66b4585a903
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
url="https://github.com/EmbarkStudios/cargo-deny/releases/download/${version}/cargo-deny-${version}-x86_64-unknown-linux-musl.tar.gz"
curl -sSLf --retry 3 -o "$work/cargo-deny.tar.gz" "$url"
echo "${sha256}  $work/cargo-deny.tar.gz" | sha256sum -c -
tar -xzf "$work/cargo-deny.tar.gz" -C "$work"
deny="$work/cargo-deny-${version}-x86_64-unknown-linux-musl/cargo-deny"
deny_actual=$("$deny" --version)
printf '%s\n' "$deny_actual"
case "$deny_actual" in
  "$version"|*" $version"|*" $version "*) ;;
  *)
    echo "cargo-deny version is not the pin $version: $deny_actual" >&2
    exit 2
    ;;
esac
deny_args=()
if [ "$all_features" = true ]; then
  deny_args=(--all-features)
fi
# --all-features is a global option: it precedes the check
# subcommand, which rejects it.
"$deny" --manifest-path "$manifest" \
  ${deny_args[@]+"${deny_args[@]}"} check

if [ "$audit" = true ]; then
  # The action installs the pinned prebuilt binary. Run by
  # installed path, never as cargo audit: a .cargo/config.toml
  # alias named audit shadows the external subcommand and
  # replaces the check.
  audit_bin="${CARGO_HOME:-$HOME/.cargo}/bin/cargo-audit"
  if [ ! -x "$audit_bin" ]; then
    echo "cargo-audit is not installed at $audit_bin" >&2
    exit 2
  fi
  # A stale binary at the installed path is not the pinned check.
  audit_actual=$("$audit_bin" --version 2>/dev/null || true)
  case "$audit_actual" in
    "$audit_version"|*" $audit_version"|*" $audit_version "*) ;;
    *)
      echo "cargo-audit version is not the pin $audit_version: ${audit_actual:-no version output}" >&2
      exit 2
      ;;
  esac
  lock="$(dirname "$manifest")/Cargo.lock"
  "$audit_bin" audit --file "$lock"
fi
