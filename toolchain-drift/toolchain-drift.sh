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
# before any digest. A form naming the image without a
# comparable tag (untagged, digest-only) emits a marker the
# comparison refuses: it names no toolchain. A ref containing
# a build argument emits its own marker the same way: the
# image it resolves to cannot be checked. Only the ref counts;
# a build argument in --platform names no image.
# Join continuation lines so a split FROM still counts.
# Comment lines are stripped first: one inside a continuation
# does not end it. A non-backslash escape directive in the
# leading directive block changes the continuation character,
# so the FROM lines cannot be checked as written and it fails
# closed naming the directive.
joined=$(python3 - "$dockerfile" <<'PYEOF'
import re
import sys

lines = open(sys.argv[1]).read().splitlines()
for line in lines:
    stripped = line.strip()
    if not stripped:
        continue
    if not stripped.startswith("#"):
        break
    directive = re.match(r"#\s*escape\s*=\s*(\S*)", stripped, re.I)
    if directive and directive.group(1) != "\\":
        print(
            f"::error::{sys.argv[1]} escape directive "
            f"'{directive.group(1)}' is not supported; only the "
            "backslash escape can be checked",
            file=sys.stderr,
        )
        raise SystemExit(1)
kept = [line for line in lines if not line.lstrip().startswith("#")]
print(re.sub(r"\\[ \t]*\n", " ", "\n".join(kept)))
PYEOF
) || exit 1
tags=$(printf '%s\n' "$joined" | awk -v image="$image" '
  tolower($1) == "from" {
    ref = $2
    if (ref ~ /^--/) ref = $3
    if (ref ~ /\$/) { print "?" ref; next }
    sub(/@.*/, "", ref)
    n = split(ref, parts, "/")
    name = parts[n]
    prefix = image ":"
    if (name == image) {
      print "!" ref
    } else if (substr(name, 1, length(prefix)) == prefix) {
      tag = substr(name, length(prefix) + 1)
      if (tag == "") print "!" ref
      else print tag
    }
  }')
[ -n "$tags" ] || fail "no FROM $image:<tag> line in $dockerfile"
status=0
while IFS= read -r tag; do
  case "$tag" in
    '!'*)
      echo "::error::$dockerfile ${tag#!} names $image with no comparable tag" >&2
      status=1
      continue
      ;;
    '?'*)
      echo "::error::$dockerfile FROM ${tag#?} contains a build argument; the image it names cannot be checked against channel $channel" >&2
      status=1
      continue
      ;;
  esac
  # The tag equals the channel, or carries it as the version
  # part before a variant suffix (1.96.1-slim, channel 1.96.1
  # or 1.96).
  version=${tag%%-*}
  # Minor channel (1.96) matches a patch tag (1.96.1); a
  # four-part tag does not.
  minor_match=0
  if [[ $channel =~ ^[0-9]+\.[0-9]+$ ]] \
      && [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
      && [ "${version%.*}" = "$channel" ]; then
    minor_match=1
  fi
  if [ "$tag" != "$channel" ] && [ "$version" != "$channel" ] \
      && [ "$minor_match" = 0 ]; then
    echo "::error::$dockerfile $image tag $tag drifts from $toolchain_file channel $channel" >&2
    status=1
  fi
done <<<"$tags"
[ "$status" = 0 ] || exit 1
echo "$dockerfile $image tag matches channel $channel"
