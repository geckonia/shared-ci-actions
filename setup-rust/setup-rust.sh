#!/usr/bin/env bash
# Validate setup-rust inputs, write the job environment the
# options need, and emit the final shared cache key. The action
# installs the toolchain, cache, and tools around this script.
set -euo pipefail

fail() { echo "::error::$*" >&2; exit 2; }

toolchain=${TOOLCHAIN:-}
components=${COMPONENTS:-}
targets=${TARGETS:-}
cache=${CACHE:-true}
cache_on_failure=${CACHE_ON_FAILURE:-true}
cache_save_if_main=${CACHE_SAVE_IF_MAIN:-true}
cache_restore_only=${CACHE_RESTORE_ONLY:-false}
cache_targets=${CACHE_TARGETS:-true}
cache_prefix_key=${CACHE_PREFIX_KEY:-}
cache_workspaces=${CACHE_WORKSPACES:-". -> target"}
cache_shared_key=${CACHE_SHARED_KEY:-rust}
cache_key_extra=${CACHE_KEY_EXTRA:-}
sccache=${SCCACHE:-false}
linker=${LINKER:-none}
nextest=${NEXTEST:-false}

case "$toolchain" in
  ""|stable|beta|nightly) ;;
  *)
    if ! [[ "$toolchain" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
      fail "invalid toolchain input: $toolchain"
    fi
    ;;
esac
if [ -n "$components" ] && [ -z "$toolchain" ]; then
  fail "components is set but toolchain is empty"
fi
if [ -n "$targets" ] && [ -z "$toolchain" ]; then
  fail "targets is set but toolchain is empty"
fi
for pair in "components $components" "targets $targets"; do
  # shellcheck disable=SC2086
  set -- $pair
  name=$1; shift
  value="$*"
  if [ -n "$value" ] && ! [[ "$value" =~ ^[A-Za-z0-9_.-]+(,[[:space:]]*[A-Za-z0-9_.-]+)*$ ]]; then
    fail "invalid $name input: $value"
  fi
done
for value in "$cache" "$cache_on_failure" "$cache_save_if_main" \
             "$cache_restore_only" "$cache_targets" "$sccache" \
             "$nextest"; do
  case "$value" in
    true|false) ;;
    *) fail "invalid boolean input: $value" ;;
  esac
done
case "$linker" in
  none|mold|lld) ;;
  *) fail "invalid linker input: $linker (want none, mold, or lld)" ;;
esac
if [ "$linker" != none ] && [ "$(uname -s)" != Linux ]; then
  fail "linker $linker needs a Linux runner"
fi
if ! [[ "$cache_shared_key" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
  fail "invalid cache-shared-key input: $cache_shared_key"
fi
if [ -n "$cache_key_extra" ] \
  && ! [[ "$cache_key_extra" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
  fail "invalid cache-key-extra input: $cache_key_extra"
fi
# sccache and rust-cache draw on the one Actions cache pool:
# stacking them pays both stores for one compile. sccache
# replaces the rust cache, it does not add to it.
if [ "$sccache" = true ] && [ "$cache" = true ]; then
  fail "sccache is set but cache is true: set cache to false, sccache replaces rust-cache"
fi
if [ "$cache_restore_only" = true ] && [ "$cache_save_if_main" != true ]; then
  fail "cache-restore-only is set but cache-save-if-main is false"
fi
if [ "$cache" = true ]; then
  case "$cache_workspaces" in
    *[![:space:]]*) ;;
    *) fail "cache-workspaces is empty" ;;
  esac
  if [ -n "$cache_prefix_key" ]; then
    case "$cache_prefix_key" in
      *[![:space:]]*) ;;
      *) fail "cache-prefix-key is whitespace only" ;;
    esac
  fi
else
  if [ -n "$cache_prefix_key" ] || [ -n "$cache_key_extra" ] \
    || [ "$cache_shared_key" != rust ] \
    || [ "$cache_on_failure" != true ] \
    || [ "$cache_save_if_main" != true ] \
    || [ "$cache_restore_only" != false ] \
    || [ "$cache_targets" != true ] \
    || [ "$cache_workspaces" != ". -> target" ]; then
    fail "cache inputs are set but cache is false"
  fi
fi

shared_key=$cache_shared_key
if [ -n "$cache_key_extra" ]; then
  shared_key="$cache_shared_key-$cache_key_extra"
fi
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  printf 'shared-key=%s\n' "$shared_key" >> "$GITHUB_OUTPUT"
fi

# Incremental artifacts are not reusable across runners, and
# sccache cannot cache them: both shapes compile without them.
if [ -n "${GITHUB_ENV:-}" ]; then
  if [ "$cache" != true ] || [ "$sccache" = true ]; then
    printf 'CARGO_INCREMENTAL=0\n' >> "$GITHUB_ENV"
  fi
  if [ "$sccache" = true ]; then
    printf 'SCCACHE_GHA_ENABLED=true\n' >> "$GITHUB_ENV"
    printf 'RUSTC_WRAPPER=sccache\n' >> "$GITHUB_ENV"
  fi
  if [ "$linker" != none ]; then
    # RUSTFLAGS replaces .cargo/config.toml rustflags for the
    # job; caller flags stay in front of the linker argument.
    printf 'RUSTFLAGS=%s-C link-arg=-fuse-ld=%s\n' \
      "${RUSTFLAGS:+$RUSTFLAGS }" "$linker" >> "$GITHUB_ENV"
  fi
fi
echo "setup-rust: toolchain=${toolchain:-caller} cache=$cache cache-restore-only=$cache_restore_only shared-key=$shared_key sccache=$sccache linker=$linker"
