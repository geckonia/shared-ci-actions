#!/usr/bin/env bash
# Delegate toolchain and cache validation to the setup-rust
# sibling script. The shared cache key gains a fragment naming
# the generator feature scope, matching the rust-checks
# fragment for the same features.
set -euo pipefail
action_path=$(printf '%s' "${ACTION_PATH:-.}" | tr '\134' '/')
setup_script="$action_path/../setup-rust/setup-rust.sh"
cache_key="$action_path/../setup-rust/cache-key.py"
for sibling in "$setup_script" "$cache_key"; do
  if [ ! -f "$sibling" ]; then
    echo "::error::setup-rust sibling file not found: $sibling" >&2
    exit 2
  fi
done
# Empty features builds without --features and fragments as
# the default scope; only an unset input takes the gen default.
fragment=$(CACHE_KEY_INPUTS="" \
  CACHE_KEY_FEATURES="${ASSETS_FEATURES-gen}" python3 "$cache_key")
if [ "${CACHE:-true}" = true ]; then
  CACHE_KEY_EXTRA=$fragment bash "$setup_script"
else
  CACHE_KEY_EXTRA='' bash "$setup_script"
fi
