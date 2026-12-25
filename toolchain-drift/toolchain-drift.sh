#!/usr/bin/env bash
# The Dockerfile Rust tag -- or, for a build stage that installs
# the compiler itself (an openSUSE base plus rustup), the plain
# ARG RUST_VERSION pin -- and the rust-toolchain channel name the
# same compiler; drift means the image builds with a different
# toolchain than CI tests.
set -euo pipefail
fail() { echo "::error::$*" >&2; exit 1; }
cd "${WORKING_DIRECTORY:-.}"
dockerfile=${DOCKERFILE:-Dockerfile}
toolchain_file=${TOOLCHAIN_FILE:-rust-toolchain.toml}
image=${IMAGE:-rust}
arg_name=${ARG_NAME:-RUST_VERSION}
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
# Only a plain Dockerfile form is checked. A form that cannot
# be tokenized exactly fails closed naming the construct: a
# byte order mark, whitespace other than space or tab where it
# separates tokens, a blank or comment line inside a
# continuation, an escaped backslash at the end of a line, a
# FROM split across a continuation, a FROM line outside the
# plain shape (a quoted or bracketed ref, platform, or stage
# included), a COPY --from or RUN --mount from= naming
# anything but a stage defined earlier by alias or index
# (an image pulled that
# way has no FROM line to check), a heredoc marker outside
# a comment, and a
# directive in the leading directive block outside the plain
# known forms: a custom or labs syntax frontend, a quoted
# value, an unknown directive, a repeated directive, and a
# non-backslash escape. An escape line after a blank line, a
# plain comment, or an instruction is a plain comment, so the
# backslash escape applies. Remaining continuations join, so a
# FROM joined into another instruction is not a stage.
joined=$(python3 - "$dockerfile" <<'PYEOF'
import re
import sys

path = sys.argv[1]


def refuse(message):
    print(f"::error::{path} {message}", file=sys.stderr)
    raise SystemExit(1)


try:
    with open(path, encoding="utf-8", newline="") as handle:
        text = handle.read()
except (OSError, UnicodeDecodeError):
    refuse("is not readable UTF-8 text and cannot be checked")
if "\ufeff" in text:
    refuse("contains a byte order mark and cannot be checked exactly")
lines = [
    line[:-1] if line.endswith("\r") else line
    for line in text.split("\n")
]
# Whitespace BuildKit splits words on, beyond space and tab.
exotic = set(
    "\v\f\x85\xa0\u1680"
    "\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007"
    "\u2008\u2009\u200a\u2028\u2029\u202f\u205f\u3000"
)


def is_comment(line):
    return line.lstrip(" \t").startswith("#")


def is_blank(line):
    return line.strip(" \t") == ""


def first_token(line):
    parts = re.split(r"[ \t]+", line.strip(" \t"), maxsplit=1)
    return parts[0].lower() if parts and parts[0] else ""


for number, line in enumerate(lines, 1):
    if "\r" in line:
        refuse(
            f"line {number} contains a carriage return outside "
            "a CRLF line ending and cannot be checked exactly"
        )
    stripped = line.lstrip(" \t")
    if stripped and stripped[0] in exotic:
        refuse(
            f"line {number} starts with whitespace other than "
            "space or tab and cannot be checked exactly"
        )
    # FROM, ARG and ENV lines: the ARG/ENV scan below counts
    # assignments with a locale-dependent grep character class
    # that never matches NBSP, so exotic whitespace there is
    # refused here, locale-independently, like on FROM lines.
    for instruction in ("from", "arg", "env"):
        width = len(instruction)
        if (
            stripped[:width].lower() == instruction
            and (
                len(stripped) == width
                or stripped[width] in " \t"
                or stripped[width] in exotic
            )
            and any(char in exotic for char in line)
        ):
            refuse(
                f"line {number} is a {instruction.upper()} line "
                "containing whitespace other than space or tab "
                "and cannot be checked exactly"
            )

# Parser directives count only in the leading block of exact
# directive lines. A malformed known directive in that block,
# or one separated by whitespace other than space or tab, is
# ambiguous and refused; anything else ends the block.
directive = re.compile(
    r"[ \t]*#[ \t]*([A-Za-z][A-Za-z0-9_-]*)[ \t]*=[ \t]*(\S+)[ \t]*"
)
# The plain syntax frontend: the docker/dockerfile image and
# a release tag naming no labs variant. A digest pin resolves
# by digest, so the plain name would prove nothing.
syntax_value = re.compile(
    r"(?:docker\.io/)?docker/dockerfile"
    r"(?::[0-9][A-Za-z0-9._-]*)?"
)
check_value = re.compile(r"[A-Za-z0-9][A-Za-z0-9._=,;-]*")
seen_directives = set()
for line in lines:
    match = directive.fullmatch(line)
    if match:
        name = match.group(1).lower()
        value = match.group(2)
        if name not in ("syntax", "check", "escape"):
            refuse(
                f"unknown parser directive '{name}' cannot be "
                "checked exactly"
            )
        if name in seen_directives:
            refuse(
                f"repeated {name} directive cannot be "
                "checked exactly"
            )
        seen_directives.add(name)
        if name == "escape" and value != "\\":
            refuse(
                f"escape directive '{value}' is not "
                "supported; only the backslash escape can be checked"
            )
        if name == "syntax" and (
            not syntax_value.fullmatch(value)
            or "labs" in value
        ):
            refuse(
                f"syntax directive '{value}' does not name the "
                "plain docker/dockerfile frontend and cannot be "
                "checked exactly"
            )
        if name == "check" and not check_value.fullmatch(value):
            refuse(
                f"check directive '{value}' is not in the plain "
                "form and cannot be checked exactly"
            )
        continue
    known = re.match(
        r"[ \t]*#[ \t]*(syntax|check|escape)[ \t]*=", line, re.I
    )
    if known:
        refuse(
            f"{known.group(1).lower()} directive is not in the "
            "plain '# directive=value' form and cannot be "
            "checked exactly"
        )
    loose = re.match(r"[ \t]*#[^A-Za-z]*[A-Za-z][A-Za-z0-9_-]*[^=]*=", line)
    if loose and any(char in exotic for char in loose.group(0)):
        refuse(
            "a leading directive line contains whitespace other "
            "than space or tab and cannot be checked exactly"
        )
    break

# A heredoc body is not instructions, and the plain checker
# does not tokenize heredocs: any << outside a comment
# fails closed, so a FROM inside a body can neither cover
# for a stage nor hide one. Vertical tab and form feed are
# BuildKit word whitespace the plain form does not split on,
# so either outside a comment fails the same way.
for number, line in enumerate(lines, 1):
    if is_comment(line) or is_blank(line):
        continue
    if "<<" in line:
        refuse(
            f"line {number} contains a heredoc marker and "
            "cannot be checked exactly"
        )
    if "\v" in line or "\f" in line:
        refuse(
            f"line {number} contains whitespace other than "
            "space or tab and cannot be checked exactly"
        )

for number, line in enumerate(lines, 1):
    if is_comment(line) or is_blank(line):
        continue
    body = line.rstrip(" \t")
    backslashes = len(body) - len(body.rstrip("\\"))
    if backslashes >= 2:
        refuse(
            f"line {number} ends with an escaped backslash and "
            "cannot be checked exactly"
        )
    if backslashes != 1:
        continue
    if number >= len(lines) or (
        number == len(lines) - 1 and text.endswith("\n")
    ):
        refuse(
            f"line {number} ends with a continuation at the end "
            "of the file and cannot be checked exactly"
        )
    following = lines[number]
    if is_blank(following):
        refuse(
            f"line {number + 1} is a blank line inside a "
            "continuation and cannot be checked exactly"
        )
    if is_comment(following):
        refuse(
            f"line {number + 1} is a comment line inside a "
            "continuation and cannot be checked exactly"
        )
    if first_token(line) == "from":
        refuse(
            f"line {number} splits a FROM instruction across a "
            "continuation and cannot be checked exactly"
        )

kept = [line for line in lines if not is_comment(line)]
joined = re.sub(r"\\[ \t]*\n", " ", "\n".join(kept))
# Continuations concatenate in BuildKit, so a token split
# across one is one token: the heredoc and --from scans run
# over the concatenated form too.
concatenated = re.sub(r"\\[ \t]*\n", "", "\n".join(kept))
if "<<" in concatenated:
    refuse(
        "a heredoc marker split across a continuation cannot "
        "be checked exactly"
    )
from_shape = re.compile(
    r"[ \t]*from[ \t]+"
    r"(?:--platform=[A-Za-z0-9._\-/${}]+[ \t]+)?"
    r"(?![-])[A-Za-z0-9$][A-Za-z0-9._\-/:@${}]*"
    r"(?:[ \t]+as[ \t]+[A-Za-z0-9][A-Za-z0-9._-]*)?[ \t]*",
    re.I,
)
stages = []
for line in concatenated.split("\n"):
    if first_token(line) == "from":
        if not from_shape.fullmatch(line):
            refuse(
                f"FROM line '{line.strip()}' is not in the plain "
                "'FROM [--platform=<value>] <ref> [AS <stage>]' form "
                "and cannot be checked exactly"
            )
        alias = re.search(
            r"[ \t]as[ \t]+([A-Za-z0-9][A-Za-z0-9._-]*)[ \t]*$",
            line,
            re.I,
        )
        stages.append(alias.group(1).lower() if alias else "")
        continue
    for token in re.split(r"[ \t]+", line.strip(" \t")):
        if token.startswith("--") and any(
            char in token for char in "\"'\\"
        ):
            refuse(
                f"flag '{token}' is not in the plain spelling "
                "and cannot be checked exactly"
            )
    for value in re.findall(r"(?:^|[ \t])--from=(\S+)", line):
        plain_stage = value.lower() in stages or (
            value.isdigit() and int(value) < len(stages)
        )
        if not plain_stage:
            refuse(
                f"--from={value} does not name a stage defined "
                "earlier in the file and cannot be checked exactly"
            )
    for mount in re.findall(r"(?:^|[ \t])--mount=(\S+)", line):
        for option in mount.split(","):
            if not option.startswith("from="):
                continue
            value = option[len("from="):]
            plain_stage = value.lower() in stages or (
                value.isdigit() and int(value) < len(stages)
            )
            if not plain_stage:
                refuse(
                    f"--mount from={value} does not name a stage "
                    "defined earlier in the file and cannot be "
                    "checked exactly"
                )
# The exotic-whitespace refusal also runs over the concatenated
# logical lines: a token-split instruction (AR\ + G) hides its
# separator from the physical-line scan above, and the grep
# assignment count never matches NBSP.
for line in concatenated.split("\n"):
    stripped = line.lstrip(" \t")
    for instruction in ("from", "arg", "env"):
        width = len(instruction)
        if (
            stripped[:width].lower() == instruction
            and (
                len(stripped) == width
                or stripped[width] in " \t"
                or stripped[width] in exotic
            )
            and any(char in exotic for char in line)
        ):
            refuse(
                f"a {instruction.upper()} line contains whitespace "
                "other than space or tab and cannot be checked "
                "exactly"
            )
# Exotic whitespace immediately before a --from=/--mount= flag
# hides it from the flag scans above, which require space, tab
# or line start before the flag; refuse it on the logical lines
# (token-split COPY/RUN included) without refusing exotic
# whitespace in ordinary RUN/LABEL text.
for line in concatenated.split("\n"):
    for index, char in enumerate(line):
        if char in exotic and line[index + 1 :].startswith(
            ("--from=", "--mount=")
        ):
            refuse(
                "exotic whitespace before a --from/--mount flag "
                "cannot be checked exactly"
            )
# The tag comparison reads the concatenated form, so a FROM
# instruction token split across a continuation compares
# like any other stage.
print(concatenated)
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
      else print "tag " tag
    }
  }')
# The ARG pin form, judged on the same logical lines: any
# RUST_VERSION token on an ARG/ENV line other than the sole plain
# `ARG RUST_VERSION=x.y.z` line refuses -- lowercase or indented
# ARG, ENV in either separator form, a quoted key or value, a
# multi-assignment or continuation-joined line all override the
# plain pin at build time, and a bare ARG names no version to
# compare. A matching FROM tag beside such a form must not cover
# for it, so this runs before the tag comparison.
arg_lines=$(printf '%s\n' "$joined" |
  grep -ciE "^[[:space:]]*(arg|env)[[:space:]].*$arg_name" || true)
pin=$(printf '%s\n' "$joined" |
  sed -nE "s/^ARG $arg_name=([0-9]+\.[0-9]+\.[0-9]+)[[:space:]]*$/\1/p")
if [ "$arg_lines" != 0 ]; then
  if [ "$arg_lines" != 1 ] || [ -z "$pin" ]; then
    fail "$dockerfile $arg_name assignment is not the sole plain ARG $arg_name=x.y.z line and cannot be checked exactly"
  fi
  tags=${tags:+$tags$'\n'}pin\ $pin
fi
[ -n "$tags" ] || fail "no FROM $image:<tag> line or ARG $arg_name pin in $dockerfile"
status=0
while IFS= read -r entry; do
  form=${entry%% *}
  tag=${entry#* }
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
    if [ "$form" = pin ]; then
      echo "::error::$dockerfile $arg_name pin $tag drifts from $toolchain_file channel $channel" >&2
    else
      echo "::error::$dockerfile $image tag $tag drifts from $toolchain_file channel $channel" >&2
    fi
    status=1
  fi
done <<<"$tags"
[ "$status" = 0 ] || exit 1
if [ -n "$pin" ]; then
  echo "$dockerfile $arg_name pin matches channel $channel"
else
  echo "$dockerfile $image tag matches channel $channel"
fi
