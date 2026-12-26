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
arg_name=${ARG_NAME-RUST_VERSION}
# The name is compared as literal data below, never as a
# pattern; anything but a plain identifier is not a
# Dockerfile argument name and cannot be checked.
case "$arg_name" in
  ''|[0-9]*|*[!A-Za-z0-9_]*)
    fail "arg input '$arg_name' is not a plain identifier and cannot be checked exactly" ;;
esac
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
# (an image pulled that way has no FROM line to check; both
# count only in flag position on every instruction that
# parses leading flags, CMD/ENTRYPOINT and the CMD of a
# HEALTHCHECK included, literal text after the first
# operand aside, and a cross-instruction flag, a
# non-lowercase flag spelling, an empty flag value, and an
# ONBUILD COPY/RUN flag refuse), an
# ONBUILD assignment of the pin name (a trigger overriding
# it in a child build), a pin-name assignment other than
# the sole plain pin scoped to a stage (or a global pin
# redeclared bare in a stage), a heredoc marker outside
# a comment, and a
# directive in the leading directive block outside the plain
# known forms: a custom or labs syntax frontend, a quoted
# value, an unknown directive, a repeated directive, and a
# non-backslash escape. An escape line after a blank line, a
# plain comment, or an instruction is a plain comment, so the
# backslash escape applies. Remaining continuations join, so a
# FROM joined into another instruction is not a stage.
joined=$(python3 - "$dockerfile" "$arg_name" <<'PYEOF'
import re
import shlex
import sys

path = sys.argv[1]
arg_name = sys.argv[2]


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
separator = re.compile(
    r"([ \t" + "".join(re.escape(char) for char in exotic) + r"]+)"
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
    # FROM, ARG and ENV lines: exotic whitespace there would
    # hide the instruction separator from the exact-key scan
    # below, so it is refused here, locale-independently.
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
    # --from/--mount count only in flag position: the flag
    # tokens after the instruction, behind ONBUILD too, on
    # every instruction that parses leading flags, CMD and
    # ENTRYPOINT included, and behind the CMD of a
    # HEALTHCHECK; FROM is the exception, its plain shape
    # refusing flags. The
    # same text after the first operand is literal text, not
    # a flag. Exotic
    # whitespace before a flag in that position hides it
    # from a space/tab scan. An ONBUILD --from/--mount
    # resolves in the child build, where a parent stage
    # alias or index names a child stage or an image, so
    # it refuses whatever value it carries; a --from
    # outside COPY or a --mount outside RUN, and a
    # non-lowercase flag spelling, are not the plain form.
    parts = separator.split(line.lstrip(" \t"))
    words = parts[::2]
    separators = [""] + parts[1::2]
    first = words[0].lower() if words and words[0] else ""
    offset = 1
    onbuild = first == "onbuild"
    if onbuild:
        offset = 2
        first = words[1].lower() if len(words) > 1 else ""
        if first == "--":
            # A lone -- ends flag parsing; the subcommand
            # follows it.
            offset = 3
            first = words[2].lower() if len(words) > 2 else ""
            if first == "--":
                refuse(
                    "ONBUILD -- -- cannot be checked exactly"
                )
    if onbuild and first == "from":
        refuse("ONBUILD FROM cannot be checked exactly")
    if onbuild and first == "onbuild":
        refuse("ONBUILD ONBUILD cannot be checked exactly")
    if first == "from":
        continue
    effective = first
    for index in range(offset, len(words)):
        token = words[index]
        if effective.strip("\"'\\") == "healthcheck" and \
                token.strip("\"'\\").lower() == "cmd":
            # The HEALTHCHECK CMD subcommand parses its own
            # leading flags.
            effective = "cmd"
            continue
        if token == "--":
            break
        if not token.startswith("--"):
            stripped = token.lstrip("\"'\\").lower()
            if stripped.startswith("--") or re.fullmatch(
                r"-+(from|mount)(=.*)?", stripped
            ):
                refuse(
                    f"flag '{token}' is not in the plain spelling "
                    "and cannot be checked exactly"
                )
            break
        if any(char in token for char in "\"'\\"):
            refuse(
                f"flag '{token}' is not in the plain spelling "
                "and cannot be checked exactly"
            )
        if re.fullmatch(r"--[A-Za-z][A-Za-z0-9-]*=", token):
            refuse(
                f"flag '{token}' has an empty value and cannot "
                "be checked exactly"
            )
        lower = token.lower()
        if re.fullmatch(
            r"-+(from|mount)(=.*)?", lower
        ) and not lower.startswith(("--from=", "--mount=")) \
                and lower not in ("--from", "--mount"):
            refuse(
                f"flag '{token}' is not in the plain spelling "
                "and cannot be checked exactly"
            )
        if any(
            char in exotic for char in separators[index]
        ) and lower.startswith(("--from=", "--mount=")):
            refuse(
                "exotic whitespace before a --from/--mount flag "
                "cannot be checked exactly"
            )
        if lower in ("--from", "--mount"):
            refuse(
                f"flag '{token}' without '=' cannot be checked "
                "exactly"
            )
        if lower.startswith("--from=") and (
            effective != "copy" or token[:7] != "--from="
        ):
            refuse(
                f"flag '{token}' is not in the plain spelling "
                "and cannot be checked exactly"
            )
        if lower.startswith("--mount=") and (
            effective != "run" or token[:8] != "--mount="
        ):
            refuse(
                f"flag '{token}' is not in the plain spelling "
                "and cannot be checked exactly"
            )
        if effective == "copy" and token.startswith("--from="):
            if onbuild:
                refuse(
                    f"ONBUILD COPY {token} resolves in the child "
                    "build, not against a stage defined earlier "
                    "in this file, and cannot be checked exactly"
                )
            value = token[len("--from="):]
            plain_stage = bool(value) and (
                value.lower() in stages
                or (value.isdigit() and int(value) < len(stages))
            )
            if not plain_stage:
                refuse(
                    f"--from={value} does not name a stage defined "
                    "earlier in the file and cannot be checked "
                    "exactly"
                )
        if effective == "run" and token.startswith("--mount="):
            for option in token[len("--mount="):].split(","):
                if (
                    not option
                    or option.lower() == "from"
                    or re.fullmatch(r"-+from(=.*)?", option.lower())
                ):
                    refuse(
                        f"flag '{token}' is not in the plain "
                        "spelling and cannot be checked exactly"
                    )
                if "=" in option:
                    key, _, value = option.partition("=")
                    if not key or not value:
                        refuse(
                            f"flag '{token}' is not in the plain "
                            "spelling and cannot be checked exactly"
                        )
                if not option.lower().startswith("from="):
                    continue
                if option[:5] != "from=":
                    refuse(
                        f"flag '{token}' is not in the plain "
                        "spelling and cannot be checked exactly"
                    )
                if onbuild:
                    refuse(
                        f"ONBUILD RUN {token} resolves in the "
                        "child build, not against a stage defined "
                        "earlier in this file, and cannot be "
                        "checked exactly"
                    )
                value = option[len("from="):]
                plain_stage = bool(value) and (
                    value.lower() in stages
                    or (value.isdigit() and int(value) < len(stages))
                )
                if not plain_stage:
                    refuse(
                        f"--mount from={value} does not name a stage "
                        "defined earlier in the file and cannot be "
                        "checked exactly"
                    )
# The exotic-whitespace refusal also runs over the concatenated
# logical lines: a token-split instruction (AR\ + G) hides its
# separator from the physical-line scan above.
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
# The ARG pin, judged on the same logical lines by exact,
# case-sensitive assignment key (the instruction alone is
# case-insensitive): a longer key sharing the name as a
# prefix, the name inside a value, and a differently cased
# key are other variables, not assignments of the pin. The
# sole plain `ARG <name>=x.y.z` pin counts scoped to its
# stage; a global pin before the first FROM counts only
# when a stage redeclares it bare, inheriting the global
# value -- a stage does not inherit a global ARG on its
# own. Any other assignment of the exact key refuses:
# lowercase or indented ARG with a value, ENV in either
# separator form, a quoted key or value, a multi-assignment
# line, a bare ARG naming no version -- each would override
# or hide the pin at build time, beside a matching FROM
# tag too. An ONBUILD assignment refuses the same way: the
# trigger runs in a child build FROM this stage and
# overrides the version there. An expandable assignment key
# refuses in either ENV form and in ARG: the builder
# expands keys as well as values, so the key it assigns
# cannot be checked exactly; expansions in values stay
# allowed. An overlong assignment line refuses before
# tokenization: shell-word splitting a long unrelated
# value is the expensive shape, and no plain pin line is
# anywhere near the limit.
plain_pin = re.compile(
    r"ARG " + re.escape(arg_name)
    + r"=([0-9]+\.[0-9]+\.[0-9]+)[ \t]*"
)
assignment = re.compile(
    r"[ \t]*(?:onbuild[ \t]+(?:--[ \t]+)?)?(arg|env)(?:[ \t]+(.*))?[ \t]*$",
    re.I,
)
entries = []
stage = 0
for line in concatenated.split("\n"):
    stripped = line.lstrip(" \t")
    if not stripped:
        continue
    words = separator.split(stripped)[::2]
    first = words[0].lower() if words and words[0] else ""
    if first == "from":
        stage += 1
        continue
    onbuild = first == "onbuild"
    sub = 2 if onbuild and len(words) > 1 and words[1] == "--" else 1
    instruction = (
        words[sub].lower() if onbuild and len(words) > sub else first
    )
    if instruction not in ("arg", "env"):
        continue
    if any(char in exotic for char in line):
        refuse(
            f"an {instruction.upper()} line contains whitespace "
            "other than space or tab and cannot be checked exactly"
        )
    match = assignment.fullmatch(line)
    if not match:
        continue
    payload = match.group(2) or ""
    if len(payload) > 16384:
        refuse(
            f"an overlong {instruction.upper()} assignment line "
            "cannot be checked exactly"
        )
    try:
        tokens = shlex.split(payload)
    except ValueError:
        words = [
            word
            for word in re.split(r"[ \t]+", payload.strip(" \t"))
            if word
        ]
        if words and words[0] == "--":
            words = words[1:]
        first_word = words[0] if words else ""
        if instruction == "env" and first_word \
                and "=" not in first_word:
            # Legacy ENV form: only the first token is the
            # key, the rest is its value text.
            if "$" in first_word or \
                    first_word.strip("\"'") == arg_name:
                refuse(
                    f"{arg_name} assignment syntax is ambiguous "
                    "and cannot be checked exactly"
                )
            continue
        if re.search(
            r"(?<![A-Za-z0-9_])" + re.escape(arg_name)
            + r"(?![A-Za-z0-9_])",
            payload,
        ) or any("$" in word.split("=", 1)[0] for word in words):
            refuse(
                f"{arg_name} assignment syntax is ambiguous and "
                "cannot be checked exactly"
            )
        continue
    if tokens and tokens[0] == "--":
        tokens = tokens[1:]
        if tokens and tokens[0] == "--":
            refuse(
                f"{arg_name} assignment syntax is ambiguous and "
                "cannot be checked exactly"
            )
    if instruction == "env" and tokens and "=" not in tokens[0]:
        # Legacy ENV form: only the first token is the key,
        # the rest is its value text.
        keys = [tokens[0]]
    else:
        keys = [token.split("=", 1)[0] for token in tokens]
    if any("$" in key for key in keys):
        refuse(
            ("ONBUILD " if onbuild else "")
            + f"{instruction.upper()} assignment with an "
            "expandable key cannot be checked exactly"
        )
    relevant = any(key.strip("\"'") == arg_name for key in keys)
    if not relevant:
        continue
    if onbuild:
        refuse(
            f"ONBUILD {instruction.upper()} {arg_name} assignment "
            "runs as a trigger in a child build and cannot be "
            "checked exactly"
        )
    pin_match = plain_pin.fullmatch(line)
    if instruction == "arg" and pin_match and len(tokens) == 1:
        entries.append(("plain", stage, pin_match.group(1)))
    elif (
        instruction == "arg"
        and tokens == [arg_name]
        and (match.group(2) or "").strip(" \t") == arg_name
    ):
        entries.append(("bare", stage, ""))
    else:
        entries.append(("other", stage, ""))
sole = (
    f"{arg_name} assignment is not the sole plain "
    f"ARG {arg_name}=x.y.z line and cannot be checked exactly"
)
if any(kind == "other" for kind, _, _ in entries):
    refuse(sole)
plains = [entry for entry in entries if entry[0] == "plain"]
bares = [entry for entry in entries if entry[0] == "bare"]
if len(plains) > 1:
    refuse(sole)
if any(bare_stage == 0 for _, bare_stage, _ in bares):
    refuse(sole)
pin_value = ""
global_only = False
if plains:
    _, pin_stage, pin_value = plains[0]
    if pin_stage == 0:
        # Global pin: a stage inherits it only through a bare
        # redeclaration in that stage.
        if not any(bare_stage >= 1 for _, bare_stage, _ in bares):
            global_only = True
            pin_value = ""
    elif bares:
        refuse(sole)
elif bares:
    refuse(sole)
# The tag comparison reads the concatenated form, so a FROM
# instruction token split across a continuation compares
# like any other stage. The first line carries the pin
# verdict: its value, "global" for an unredeclared global
# pin, or empty for no pin.
print("pin\t" + (pin_value or ("global" if global_only else "")))
print(concatenated)
PYEOF
) || exit 1
pin_state=${joined%%$'\n'*}
if [ "$pin_state" = "$joined" ]; then
  joined=""
else
  joined=${joined#*$'\n'}
fi
pin=${pin_state#pin$'\t'}
[ "$pin" != "$pin_state" ] || pin=""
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
# The pin verdict from the scan above joins the tag
# comparison: both forms present, both must match. An
# unredeclared global pin names no stage version, so beside
# a checked FROM tag it is inert, and without one there is
# no pin to compare.
if [ "$pin" = global ]; then
  [ -n "$tags" ] || fail "$dockerfile $arg_name pin is global, before the first FROM, and no stage redeclares it; a stage does not inherit it and it cannot be checked exactly"
  pin=""
fi
if [ -n "$pin" ]; then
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
