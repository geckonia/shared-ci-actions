#!/usr/bin/env bash
# The Dockerfile Rust tag and the rust-toolchain channel name the
# same compiler; drift means the image builds with a different
# toolchain than CI tests.
set -euo pipefail
fail() { echo "::error::$*" >&2; exit 1; }
cd "${WORKING_DIRECTORY:-.}"
dockerfile=${DOCKERFILE:-Dockerfile}
toolchain_file=${TOOLCHAIN_FILE:-rust-toolchain.toml}
image=${IMAGE:-rust}
[ -f "$dockerfile" ] || fail "$dockerfile not found"
[ -f "$toolchain_file" ] || fail "$toolchain_file not found"
channel=$(python3 - "$toolchain_file" <<'PYEOF'
import sys, tomllib
try:
    with open(sys.argv[1], "rb") as fh:
        channel = tomllib.load(fh)["toolchain"]["channel"]
except Exception:
    raise SystemExit(1)
if isinstance(channel, str) and channel:
    print(channel)
PYEOF
) || fail "no toolchain channel in $toolchain_file"
[ -n "$channel" ] || fail "no toolchain channel in $toolchain_file"
# FROM lines naming the image, with or without a stage alias or
# registry prefix; the tag is the part after the final colon,
# before any digest.
tags=$(awk -v image="$image" '
  tolower($1) == "from" {
    ref = $2
    if (ref ~ /^--/) ref = $3
    sub(/@.*/, "", ref)
    n = split(ref, parts, "/")
    name = parts[n]
    if (name ~ ("^" image ":")) { sub("^" image ":", "", name); print name }
  }' "$dockerfile")
[ -n "$tags" ] || fail "no FROM $image:<tag> line in $dockerfile"
status=0
while IFS= read -r tag; do
  # A tag may carry a variant suffix (1.96-slim); the version
  # part must equal the channel.
  version=${tag%%-*}
  if [ "$version" != "$channel" ]; then
    echo "::error::$dockerfile $image tag $tag drifts from $toolchain_file channel $channel" >&2
    status=1
  fi
done <<<"$tags"
[ "$status" = 0 ] || exit 1
echo "$dockerfile $image tag matches channel $channel"
