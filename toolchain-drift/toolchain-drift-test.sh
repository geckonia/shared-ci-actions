#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
printf '[toolchain]\nchannel = "1.96.1"\n' >"$tmp/rust-toolchain.toml"
run() { (cd "$tmp" && DOCKERFILE=Dockerfile TOOLCHAIN_FILE=rust-toolchain.toml IMAGE=rust ARG_NAME=${ARG_NAME-RUST_VERSION} WORKING_DIRECTORY=. bash "$here/toolchain-drift.sh"); }
printf 'FROM rust:1.96.1-slim AS build\nFROM debian:bookworm\n' >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "matching"; }
printf 'FROM rust:1.95.0 AS build\n' >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "drift accepted"
grep -q drifts "$tmp/log" || fail "drift message"
printf 'FROM debian:bookworm\n' >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "missing rust stage accepted"
# Untagged and digest-only forms naming the image fail
# closed: none of them names a comparable tag, and a matching
# stage elsewhere must not cover for them.
for form in 'FROM rust' 'FROM rust@sha256:abc123' \
    'FROM docker.io/library/rust'; do
  printf 'FROM rust:1.96.1 AS build\n%s\n' "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "uncomparable form accepted: $form"
  grep -q 'no comparable tag' "$tmp/log" \
    || fail "uncomparable form unnamed: $form"
done
# A digest beside a tag still compares by the tag.
printf 'FROM rust:1.96.1@sha256:abc123 AS build\n' >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "tagged digest"; }
# A FROM ref containing a build argument fails closed naming
# the ref, beside a matching stage too: the image it resolves
# to cannot be checked against the channel.
# shellcheck disable=SC2016 # the ARG forms are literal Dockerfile text
for ref in '${RUST_IMAGE}' '$RUST_IMAGE' 'rust:$TAG' 'rust:${TAG}' \
    '${REGISTRY}/rust:1.96.1' 'debian:${DEBIAN_TAG}'; do
  printf 'FROM rust:1.96.1 AS build\nFROM %s AS runtime\n' "$ref" \
    >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "ARG image ref accepted: $ref"
  grep -qF "$ref" "$tmp/log" || fail "ARG image ref unnamed: $ref"
  grep -q 'build argument' "$tmp/log" \
    || fail "ARG image ref reason unnamed: $ref"
done
# shellcheck disable=SC2016 # the ARG forms are literal Dockerfile text
printf 'FROM rust:1.96.1 AS build\nFROM --platform=$BUILDPLATFORM ${RUST_IMAGE} AS runtime\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "ARG image ref behind platform accepted"
# shellcheck disable=SC2016 # the ARG form is literal Dockerfile text
grep -qF '${RUST_IMAGE}' "$tmp/log" \
  || fail "ARG image ref behind platform unnamed"
# A build argument in --platform is not an image ref: the
# image beside it still compares.
# shellcheck disable=SC2016 # the ARG forms are literal Dockerfile text
printf 'FROM --platform=$BUILDPLATFORM rust:1.96.1 AS build\nFROM --platform=${BUILDPLATFORM} debian:bookworm AS runtime\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "ARG platform"; }
# Only a plain Dockerfile form is checked. A blank or comment
# line inside a continuation, matching or drifting, beside a
# matching stage too, fails closed naming the construct: the
# split FROM behind it cannot be tokenized exactly.
printf 'FROM rust:1.96.1 AS build\nFROM \\\n# comment\nrust:1.95.0 AS runtime\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "comment inside a continuation accepted"
grep -q 'comment line inside a continuation' "$tmp/log" \
  || fail "comment inside a continuation unnamed"
printf 'FROM \\\n  # comment\n  rust:1.96.1 AS build\n' >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "matching comment inside a continuation accepted"
grep -q 'comment line inside a continuation' "$tmp/log" \
  || fail "matching comment inside a continuation unnamed"
for blank in '' '   '; do
  printf 'FROM rust:1.96.1 AS build\nFROM \\\n%s\nrust:1.95.0 AS runtime\n' \
    "$blank" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "blank line inside a continuation accepted"
  grep -q 'blank line inside a continuation' "$tmp/log" \
    || fail "blank line inside a continuation unnamed"
done
printf 'FROM rust:1.96.1 AS build\nRUN echo \\\n\n  hi\n' >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "blank line inside a RUN continuation accepted"
grep -q 'blank line inside a continuation' "$tmp/log" \
  || fail "blank line inside a RUN continuation unnamed"
# A FROM split across a continuation fails the same way,
# matching or drifting.
printf 'FROM \\\n  rust:1.96.1 AS build\n' >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "split FROM accepted"
grep -q 'splits a FROM instruction' "$tmp/log" \
  || fail "split FROM unnamed"
printf 'FROM rust:1.96.1 \\\n  AS build\n' >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "FROM split before AS accepted"
grep -q 'splits a FROM instruction' "$tmp/log" \
  || fail "FROM split before AS unnamed"
# An escaped backslash at the end of a line does not join the
# next instruction; the form is refused instead of joining it.
printf 'FROM rust:1.96.1 AS build\nRUN echo \\\\\nFROM rust:1.95.0 AS runtime\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "escaped backslash accepted"
grep -q 'escaped backslash' "$tmp/log" \
  || fail "escaped backslash unnamed"
# A byte order mark, a carriage return outside CRLF, and
# whitespace other than space or tab around a FROM are refused
# naming the construct, beside a matching stage too.
# shellcheck disable=SC2016 # the escape form is literal Dockerfile text
printf '\357\273\277# escape=`\nFROM rust:1.96.1 AS build\nFROM `\nrust:1.95.0 AS runtime\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "byte order mark accepted"
grep -q 'byte order mark' "$tmp/log" || fail "byte order mark unnamed"
printf 'FROM rust:1.96.1 AS build\n\rFROM rust:1.95.0 AS runtime\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "lone carriage return accepted"
grep -q 'carriage return' "$tmp/log" || fail "carriage return unnamed"
for form in '\302\240FROM rust:1.95.0 AS runtime' \
    'FROM\013rust:1.95.0 AS runtime' \
    'FROM\014rust:1.95.0 AS runtime' \
    'FROM\302\240rust:1.95.0 AS runtime' \
    'FROM rust:1.95.0\302\240AS runtime'; do
  printf 'FROM rust:1.96.1 AS build\n%b\n' "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "exotic whitespace accepted: $form"
  grep -q 'whitespace other than space or tab' "$tmp/log" \
    || fail "exotic whitespace unnamed: $form"
done
# A FROM line outside the plain shape is refused naming it.
for form in 'FROM --platform=linux/amd64 --other=x rust:1.95.0' \
    'FROM --platform=linux/amd64' \
    'FROM rust:1.96.1 extra' \
    'FROM rust:1.96.1 AS'; do
  printf 'FROM rust:1.96.1 AS build\n%s\n' "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "non-plain FROM accepted: $form"
  grep -q 'not in the plain' "$tmp/log" \
    || fail "non-plain FROM unnamed: $form"
done
# A non-backslash escape directive changes the continuation
# character, so the FROM lines cannot be checked as written:
# it fails closed naming the directive, beside a matching
# stage too. The backslash directive stays allowed.
# shellcheck disable=SC2016 # the escape form is literal Dockerfile text
printf '# escape=`\nFROM rust:1.96.1 AS build\nFROM rust:1.95.0 `\nAS runtime\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "backtick escape directive accepted"
grep -qF "escape directive '\`'" "$tmp/log" \
  || fail "escape directive unnamed"
printf '# escape=\\\nFROM rust:1.96.1 AS build\n' >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "backslash escape directive"; }
# The leading directive block runs through other exact
# directives; a malformed escape directive in it is refused.
# shellcheck disable=SC2016 # the escape form is literal Dockerfile text
printf '# syntax=docker/dockerfile:1\n# escape=`\nFROM rust:1.96.1 AS build\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "escape after syntax directive accepted"
grep -qF "escape directive '\`'" "$tmp/log" \
  || fail "escape after syntax directive unnamed"
printf '# escape=\nFROM rust:1.96.1 AS build\n' >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "empty escape directive accepted"
grep -q 'escape directive is not in the plain' "$tmp/log" \
  || fail "empty escape directive unnamed"
# Trailing text after the escape value is not the plain form
# either, for the backtick and the backslash value alike.
# shellcheck disable=SC2016 # the escape forms are literal Dockerfile text
for form in '# escape=` junk' '# escape=\ junk' '# escape=`junk'; do
  printf '%s\nFROM rust:1.96.1 AS build\n' "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "escape trailing text accepted: $form"
  grep -q 'escape directive' "$tmp/log" \
    || fail "escape trailing text unnamed: $form"
done
# An escape line after a plain comment, a blank line, or an
# instruction is a plain comment: the backslash escape applies
# and a matching FROM still passes.
# shellcheck disable=SC2016 # the escape forms are literal Dockerfile text
for prefix in '# hello' '' 'FROM debian:bookworm'; do
  printf '%s\n# escape=`\nFROM rust:1.96.1 AS build\n' "$prefix" \
    >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 \
    || { cat "$tmp/log"; fail "escape comment after: $prefix"; }
done
# A heredoc body is not instructions: a matching FROM inside
# one must not cover for a missing or drifting stage, and the
# plain checker does not tokenize heredocs, so any heredoc
# marker outside a comment fails closed naming it.
printf 'RUN <<EOF\nFROM rust:1.96.1 AS build\nEOF\nFROM debian:bookworm\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "heredoc fake stage accepted"
grep -q heredoc "$tmp/log" || fail "heredoc unnamed"
printf "FROM rust:1.96.1 AS build\nCOPY <<'EOF' /x\nFROM rust:1.95.0\nEOF\n" \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "quoted-delimiter heredoc accepted"
grep -q heredoc "$tmp/log" || fail "quoted-delimiter heredoc unnamed"
printf 'FROM rust:1.96.1 AS build\nRUN <<-EOF\n\techo hi\n\tEOF\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "heredoc beside matching stage accepted"
grep -q heredoc "$tmp/log" || fail "heredoc beside matching stage unnamed"
printf 'FROM rust:1.96.1 AS build\nRUN cat <<<EOF\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "herestring accepted"
grep -q heredoc "$tmp/log" || fail "herestring unnamed"
# A heredoc marker inside a comment is a comment.
printf '# RUN <<EOF\nFROM rust:1.96.1 AS build\n' >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "heredoc comment"; }
# A quoted or bracketed FROM form is outside the plain shape:
# the ref, platform, and stage carry no quotes.
# shellcheck disable=SC2016 # the quoted forms are literal Dockerfile text
for form in 'FROM "rust:1.95.0" AS runtime' \
    "FROM 'rust:1.95.0' AS runtime" \
    'FROM `rust:1.95.0` AS runtime' \
    'FROM ["rust:1.95.0"] AS runtime' \
    'FROM --platform="linux/amd64" rust:1.95.0 AS runtime' \
    'FROM rust:1.95.0 AS "runtime"'; do
  printf 'FROM rust:1.96.1 AS build\n%s\n' "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "quoted FROM accepted: $form"
  grep -q 'not in the plain' "$tmp/log" \
    || fail "quoted FROM unnamed: $form"
done
# Only plain known parser directives are checked: a custom or
# labs syntax frontend, a quoted directive value, an unknown
# directive, and a repeated directive fail closed naming the
# directive, since the grammar they select cannot be checked.
for form in '# syntax=example.com/custom-frontend:1' \
    '# syntax=docker/dockerfile:1-labs' \
    '# syntax="docker/dockerfile:1"' \
    '# check="skip=JSONArgsRecommended"' \
    '# frontend=docker/dockerfile:1'; do
  printf '%s\nFROM rust:1.96.1 AS build\n' "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "non-plain directive accepted: $form"
  grep -q directive "$tmp/log" \
    || fail "non-plain directive unnamed: $form"
done
printf '# syntax=docker/dockerfile:1\n# syntax=docker/dockerfile:1\nFROM rust:1.96.1 AS build\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "repeated directive accepted"
grep -q directive "$tmp/log" || fail "repeated directive unnamed"
# Plain syntax, check, and escape directives still pass, and a
# leading tool comment is a plain comment, not a directive.
printf '# syntax=docker/dockerfile:1\n# check=skip=JSONArgsRecommended\n# escape=\\\nFROM rust:1.96.1 AS build\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "plain directives"; }
printf '# hadolint ignore=DL3008\nFROM rust:1.96.1 AS build\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "tool comment"; }
# A COPY --from naming an image pulls it with no FROM line
# to check, beside a matching stage too: only a stage defined
# earlier in the file, by alias or index, is plain. An image
# ref, an undefined name, a build argument, and a quoted
# value fail closed naming the form.
for form in 'COPY --from=rust:1.95.0 /x /y' \
    'COPY --from=docker.io/library/rust:1.95.0 /x /y' \
    'COPY --from=undefined /x /y' \
    'COPY --from="build" /x /y'; do
  printf 'FROM rust:1.96.1 AS build\nFROM debian:bookworm\n%s\n' \
    "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "non-stage --from accepted: $form"
  grep -q -- '--from' "$tmp/log" \
    || fail "non-stage --from unnamed: $form"
done
# shellcheck disable=SC2016 # the ARG form is literal Dockerfile text
printf 'FROM rust:1.96.1 AS build\nFROM debian:bookworm\nCOPY --from=${IMG} /x /y\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "ARG --from accepted"
grep -q -- '--from' "$tmp/log" || fail "ARG --from unnamed"
printf 'FROM rust:1.96.1 AS build\nFROM debian:bookworm\nCOPY --from=build /x /y\nCOPY --from=0 /a /b\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "stage --from"; }
# The same forms split across a continuation, behind an fd
# prefix, a digit or escaped delimiter, or a vertical-tab or
# form-feed separator are the same constructs: continuations
# concatenate, and BuildKit word whitespace includes both.
for form in 'RUN 0<<EOF' 'RUN <<9EOF' 'RUN <<\\EOF' \
    'RUN\013<<EOF' 'RUN\014<<EOF'; do
  printf 'FROM rust:1.96.1 AS build\n%b\nFROM rust:1.95.0\nEOF\n' \
    "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "heredoc form accepted: $form"
  grep -qE 'heredoc|whitespace other than space or tab' "$tmp/log" \
    || fail "heredoc form unnamed: $form"
done
printf 'FROM rust:1.96.1 AS build\nRUN <<\\\nEOF\necho hi\nEOF\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "split heredoc marker accepted"
grep -q heredoc "$tmp/log" || fail "split heredoc marker unnamed"
printf 'FROM rust:1.96.1 AS build\nRUN <\\\n<EOF\necho hi\nEOF\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "split heredoc angle accepted"
grep -q heredoc "$tmp/log" || fail "split heredoc angle unnamed"
for form in 'COPY\013--from=rust:1.95.0 /x /y' \
    'COPY --chown=a:b\014--from=rust:1.95.0 /x /y'; do
  printf 'FROM rust:1.96.1 AS build\nFROM debian:bookworm\n%b\n' \
    "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "exotic separator --from accepted: $form"
  grep -qE -- '--from|whitespace other than space or tab' "$tmp/log" \
    || fail "exotic separator --from unnamed: $form"
done
printf 'FROM rust:1.96.1 AS build\nFROM debian:bookworm\nCOPY --from=\\\nrust:1.95.0 /x /y\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "split --from value accepted"
grep -q -- '--from' "$tmp/log" || fail "split --from value unnamed"
printf 'FROM rust:1.96.1 AS build\nFROM debian:bookworm\nCOPY --from\\\n=rust:1.95.0 /x /y\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "split --from flag accepted"
grep -q -- '--from' "$tmp/log" || fail "split --from flag unnamed"
# A RUN --mount from= naming an image mounts it with no FROM
# line to check, the COPY --from pattern in another flag:
# only an earlier stage, by alias or index, is plain.
for form in 'RUN --mount=type=bind,from=rust:1.95.0,source=/x,target=/y true' \
    'RUN --mount=type=cache,from=undefined,target=/y true'; do
  printf 'FROM rust:1.96.1 AS build\nFROM debian:bookworm\n%s\n' \
    "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "non-stage mount from accepted: $form"
  grep -q 'mount' "$tmp/log" \
    || fail "non-stage mount from unnamed: $form"
done
# shellcheck disable=SC2016 # the ARG form is literal Dockerfile text
printf 'FROM rust:1.96.1 AS build\nFROM debian:bookworm\nRUN --mount=type=bind,from=${IMG},source=/x,target=/y true\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "ARG mount from accepted"
grep -q 'mount' "$tmp/log" || fail "ARG mount from unnamed"
printf 'FROM rust:1.96.1 AS build\nFROM debian:bookworm\nRUN --mount=type=bind,from=build,source=/x,target=/y true\nRUN --mount=type=bind,from=0,source=/a,target=/b true\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "stage mount from"; }
# A syntax directive pinned by digest resolves by digest, so
# the plain name proves nothing about the frontend grammar.
printf '# syntax=docker/dockerfile:1@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\nFROM rust:1.96.1 AS build\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "digest syntax directive accepted"
grep -q directive "$tmp/log" || fail "digest syntax directive unnamed"
# A FROM instruction token split across a continuation is
# one token when concatenated: its tag compares like any
# other stage, drifting or matching.
printf 'FROM rust:1.96.1 AS build\nFR\\\nOM rust:1.95.0 AS runtime\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "split FROM token drift accepted"
grep -q drifts "$tmp/log" || fail "split FROM token drift unnamed"
printf 'FR\\\nOM rust:1.96.1 AS build\n' >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "split FROM token matching"; }
# A quoted or escaped flag spelling is outside the plain
# form: shell-word processing strips the quote or backslash,
# so the plain --from and --mount scans would miss it.
for form in 'COPY --fro\\m=rust:1.95.0 /x /y' \
    'COPY --from\\=rust:1.95.0 /x /y' \
    'RUN --moun\\t=type=bind,from=rust:1.95.0,source=/x,target=/y true' \
    'RUN --mount\\=type=bind,from=rust:1.95.0,source=/x,target=/y true' \
    'RUN --mount=type=bind,"from=rust:1.95.0",source=/x,target=/y true' \
    "RUN --mount=type=bind,'from=rust:1.95.0',source=/x,target=/y true" \
    'RUN --mount=type=bind,"from"=rust:1.95.0,source=/x,target=/y true' \
    'RUN --mount=type=bind,fr\\om=rust:1.95.0,source=/x,target=/y true' \
    'RUN --mount=type=bind,from\\=rust:1.95.0,source=/x,target=/y true'; do
  printf 'FROM rust:1.96.1 AS build\nFROM debian:bookworm\n%s\n' \
    "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "escaped flag spelling accepted: $form"
  grep -q 'flag' "$tmp/log" \
    || fail "escaped flag spelling unnamed: $form"
done
# A plain Dockerfile still passes: a syntax directive, blank
# and comment lines, a tab-separated CRLF FROM, non-ASCII label
# text, and a RUN continuation.
printf '# syntax=docker/dockerfile:1\n\n# comment\nFROM\trust:1.96.1 AS build\r\nLABEL name="Tom\303\241s" description="a\302\240b"\nRUN echo \\\n  hi\nFROM debian:bookworm\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "plain Dockerfile"; }
# The ARG pin form: a build stage that installs the compiler
# itself (openSUSE base plus rustup) names the version in a plain
# ARG RUST_VERSION pin instead of a rust image tag.
printf 'FROM registry.opensuse.org/opensuse/tumbleweed:latest AS build\nARG RUST_VERSION=1.96.1\nFROM registry.opensuse.org/opensuse/bci/bci-micro:latest\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "matching ARG pin"; }
printf 'FROM registry.opensuse.org/opensuse/tumbleweed:latest AS build\nARG RUST_VERSION=1.95.0\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "drifting ARG pin accepted"
grep -q drifts "$tmp/log" || fail "drifting ARG pin unnamed"
# Any other RUST_VERSION assignment form overrides the plain pin
# at build time: beside the pin, and beside a matching FROM tag
# too, each refuses naming the form. Judged on logical lines, so
# continuation-joined assignments count.
for form in 'arg RUST_VERSION=1.95.0' '  ARG RUST_VERSION=1.95.0' \
    'ENV RUST_VERSION=1.95.0' 'ENV RUST_VERSION 1.95.0' \
    'ARG RUST_VERSION="1.95.0"' 'ENV "RUST_VERSION"=1.95.0' \
    "ENV 'RUST_VERSION'=1.95.0" 'ARG OTHER=1 RUST_VERSION=1.95.0' \
    'ARG RUST_VERSION' 'ARG RUST_VERSION =1.95.0'; do
  printf 'FROM rust:1.96.1 AS build\nARG RUST_VERSION=1.96.1\n%s\n' \
    "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "ARG override form accepted: $form"
  grep -q 'sole plain ARG' "$tmp/log" \
    || fail "ARG override form unnamed: $form"
done
printf 'FROM registry.opensuse.org/opensuse/tumbleweed:latest AS build\nARG RUST_VERSION=1.96.1\nARG OTHER=1 \\\n    RUST_VERSION=1.95.0\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "continuation ARG override accepted"
grep -q 'sole plain ARG' "$tmp/log" \
  || fail "continuation ARG override unnamed"
printf 'FROM registry.opensuse.org/opensuse/tumbleweed:latest AS build\nARG \\\n    RUST_VERSION=1.96.1\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "continuation-split ARG pin accepted"
# A comment naming the pin is not an assignment.
printf 'FROM registry.opensuse.org/opensuse/tumbleweed:latest AS build\n# ARG RUST_VERSION=1.95.0\nARG RUST_VERSION=1.96.1\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "commented ARG pin"; }
# A comment line ending in a backslash does not swallow the
# next instruction: the comment is dropped first, so an ENV
# override behind it still refuses beside the matching pin.
for form in "# comment \\" "  # comment \\" "# comment \\   "; do
  printf 'FROM registry.opensuse.org/opensuse/tumbleweed:latest AS build\nARG RUST_VERSION=1.96.1\n%s\nENV RUST_VERSION=1.95.0\n' \
    "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "comment continuation ENV accepted: $form"
  grep -q 'sole plain ARG' "$tmp/log" \
    || fail "comment continuation ENV unnamed: $form"
done
# A blank line inside a continuation, and an escaped backslash
# ending one, refuse the same way with the override behind them.
printf 'FROM registry.opensuse.org/opensuse/tumbleweed:latest AS build\nARG RUST_VERSION=1.96.1\nRUN echo \\\n\nENV RUST_VERSION=1.95.0\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "blank continuation ENV accepted"
grep -q 'blank line inside a continuation' "$tmp/log" \
  || fail "blank continuation ENV unnamed"
printf 'FROM registry.opensuse.org/opensuse/tumbleweed:latest AS build\nARG RUST_VERSION=1.96.1\nRUN echo \\\\\nENV RUST_VERSION=1.95.0\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "escaped backslash ENV accepted"
grep -q 'escaped backslash' "$tmp/log" \
  || fail "escaped backslash ENV unnamed"
# Exotic whitespace separating ARG/ENV from the assignment is
# refused locale-independently, beside pin and matching FROM.
for form in 'ARG\302\240RUST_VERSION=1.95.0' \
    'ENV\302\240RUST_VERSION=1.95.0'; do
  printf 'FROM rust:1.96.1 AS build\nARG RUST_VERSION=1.96.1\n%b\n' \
    "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "exotic ARG/ENV separator accepted: $form"
  grep -q 'whitespace other than space or tab' "$tmp/log" \
    || fail "exotic ARG/ENV separator unnamed: $form"
done
# A token-split plain pin joins to the exact value and compares.
printf 'FROM registry.opensuse.org/opensuse/tumbleweed:latest AS build\nARG RUST_VER\\\nSION=1.96.1\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "token-split ARG pin"; }
# A token-split instruction hides its exotic separator from a
# physical-line scan; the logical-line refusal catches it.
for form in 'AR\\\nG\302\240RUST_VERSION=1.95.0' \
    'EN\\\nV\302\240RUST_VERSION=1.95.0' \
    'FR\\\nOM\302\240rust:1.95.0'; do
  printf 'FROM rust:1.96.1 AS build\nARG RUST_VERSION=1.96.1\n%b\n' \
    "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "split exotic separator accepted: $form"
  grep -q 'whitespace other than space or tab' "$tmp/log" \
    || fail "split exotic separator unnamed: $form"
done
# Exotic whitespace before a --from/--mount flag hides the
# image pull from the flag scans; refused on logical lines.
for form in 'COPY\302\240--from=rust:1.95.0 /a /b' \
    'RUN\302\240--mount=from=rust:1.95.0 echo hi' \
    'COPY --chown=1:1\302\240--from=rust:1.95.0 /a /b'; do
  printf 'FROM rust:1.96.1 AS build\nARG RUST_VERSION=1.96.1\n%b\n' \
    "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "exotic flag separator accepted: $form"
  grep -q 'exotic whitespace before' "$tmp/log" \
    || fail "exotic flag separator unnamed: $form"
done

# Two valid pins together: both must match, so only the FROM
# drifting and only the ARG drifting each fail.
printf 'FROM rust:1.96.1 AS build\nARG RUST_VERSION=1.96.1\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "both pins matching"; }
printf 'FROM rust:1.95.0 AS build\nARG RUST_VERSION=1.96.1\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "only FROM drifting accepted"
grep -q drifts "$tmp/log" || fail "only FROM drifting unnamed"
printf 'FROM rust:1.96.1 AS build\nARG RUST_VERSION=1.95.0\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "only ARG drifting accepted"
grep -q drifts "$tmp/log" || fail "only ARG drifting unnamed"
# A custom argument name is the pin; the default name and a
# longer key sharing the custom name are other variables.
printf 'FROM registry.opensuse.org/opensuse/tumbleweed:latest AS build\nARG CUSTOM_RUST_VERSION=1.96.1\nARG CUSTOM_RUST_VERSION_SUFFIX=stable\nARG RUST_VERSION=1.95.0\n' \
  >"$tmp/Dockerfile"
( ARG_NAME=CUSTOM_RUST_VERSION; run ) >"$tmp/log" 2>&1 \
  || { cat "$tmp/log"; fail "custom arg pin"; }
printf 'FROM registry.opensuse.org/opensuse/tumbleweed:latest AS build\nARG CUSTOM_RUST_VERSION=1.95.0\n' \
  >"$tmp/Dockerfile"
( ARG_NAME=CUSTOM_RUST_VERSION; run ) >"$tmp/log" 2>&1 \
  && fail "drifting custom arg pin accepted"
grep -q drifts "$tmp/log" || fail "drifting custom arg pin unnamed"
# The arg name is literal data, never a pattern: a name that
# is not a plain identifier fails before any scan.
for name in 'RUST.VERSION' '1RUST_VERSION' 'RUST-VERSION' $'RUST_VERSION\n' ''; do
  printf 'FROM registry.opensuse.org/opensuse/tumbleweed:latest AS build\nARG RUSTXVERSION=1.96.1\n' \
    >"$tmp/Dockerfile"
  ( ARG_NAME=$name; run ) >"$tmp/log" 2>&1 \
    && fail "non-identifier arg name accepted: $name"
  grep -q 'not a plain identifier' "$tmp/log" \
    || fail "non-identifier arg name unnamed: $name"
done
# Exact keys only: a longer key, the name inside a value, and
# a differently cased key are other variables beside a
# matching FROM; a quoted key is ambiguous and refuses.
printf 'FROM rust:1.96.1 AS build\nARG RUST_VERSION_SUFFIX=stable\nARG OTHER=RUST_VERSION\nENV OTHER="x RUST_VERSION=1.95.0"\nENV OTHER2 legacy RUST_VERSION=1.95.0 text\nARG rust_version=1.95.0\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "exact-key neighbours"; }
printf 'FROM rust:1.96.1 AS build\nARG RUST_VERSION=1.96.1\nARG "RUST_VERSION"=1.95.0\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "quoted ARG key accepted"
grep -q 'sole plain ARG' "$tmp/log" || fail "quoted ARG key unnamed"
# An expandable assignment key expands at build time in
# either ENV form and in ARG, behind ONBUILD too: the key it
# assigns cannot be checked exactly, beside a matching pin.
# shellcheck disable=SC2016 # the expansion forms are literal Dockerfile text
printf 'FROM registry.opensuse.org/opensuse/tumbleweed:latest AS build\nARG RUST_VERSION=1.96.1\nENV PIN_KEY=RUST_VERSION\nENV ${PIN_KEY}=1.95.0\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "expanded ENV key accepted"
grep -q 'expandable key' "$tmp/log" || fail "expanded ENV key unnamed"
# shellcheck disable=SC2016 # the expansion forms are literal Dockerfile text
for form in 'ENV ${PIN_KEY}=1.95.0' 'ENV ${PIN_KEY} 1.95.0' \
    'ENV $PIN_KEY=1.95.0' 'ENV RUST_${SUFFIX}=1.95.0' \
    'ENV OTHER=1 ${PIN_KEY}=1.95.0' 'ENV "${PIN_KEY}"=1.95.0' \
    "ENV '\${PIN_KEY}'=1.95.0" 'ENV -- ${PIN_KEY}=1.95.0' \
    'ENV ${PIN_KEY:-RUST_VERSION}=1.95.0' \
    'ARG ${PIN_KEY}=1.95.0' 'ARG ${PIN_KEY}' \
    'ONBUILD ENV ${PIN_KEY}=1.95.0' \
    'ONBUILD ARG ${PIN_KEY}=1.95.0'; do
  printf 'FROM registry.opensuse.org/opensuse/tumbleweed:latest AS build\nARG RUST_VERSION=1.96.1\n%s\n' \
    "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "expandable key accepted: $form"
  grep -q 'expandable key' "$tmp/log" \
    || fail "expandable key unnamed: $form"
done
# An expandable key behind an unbalanced quote or in legacy
# value text with an apostrophe refuses the same way.
# shellcheck disable=SC2016 # the expansion forms are literal Dockerfile text
for form in 'ENV ${PIN_KEY}="unclosed' \
    "ENV \${PIN_KEY} it's fine"; do
  printf 'FROM registry.opensuse.org/opensuse/tumbleweed:latest AS build\nARG RUST_VERSION=1.96.1\n%s\n' \
    "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "expandable key form accepted: $form"
  grep -q ambiguous "$tmp/log" \
    || fail "expandable key form unnamed: $form"
done
# Expansions in values stay allowed, in either ENV form and
# in ARG, beside the matching pin.
# shellcheck disable=SC2016 # the expansion forms are literal Dockerfile text
printf 'FROM registry.opensuse.org/opensuse/tumbleweed:latest AS build\nARG RUST_VERSION=1.96.1\nENV OTHER=${RUST_VERSION}\nENV OTHER2=$HOME/bin\nENV PATH=${PATH}:/opt\nENV OTHER3 ${PIN_KEY}\nARG OTHER4=${RUST_VERSION}\nENV PIN_KEY=RUST_VERSION\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "expansion in values"; }
# A pin before the first FROM is global: a stage does not
# inherit it, so alone it names no stage version; a bare
# redeclaration in a stage resolves it, matching or
# drifting. Beside a checked FROM tag the unredeclared
# global pin is inert.
printf 'ARG RUST_VERSION=1.96.1\nFROM registry.opensuse.org/opensuse/tumbleweed:latest AS build\nRUN echo hi\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "global-only pin accepted"
grep -q 'pin is global' "$tmp/log" || fail "global-only pin unnamed"
printf 'ARG RUST_VERSION=1.96.1\nFROM registry.opensuse.org/opensuse/tumbleweed:latest AS build\nARG RUST_VERSION\nFROM registry.opensuse.org/opensuse/bci/bci-micro:latest\nARG RUST_VERSION\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "global pin redeclared"; }
printf 'ARG RUST_VERSION=1.95.0\nFROM registry.opensuse.org/opensuse/tumbleweed:latest AS build\nARG RUST_VERSION\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "drifting global pin accepted"
grep -q drifts "$tmp/log" || fail "drifting global pin unnamed"
printf 'ARG RUST_VERSION=1.95.0\nFROM rust:1.96.1 AS build\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 \
  || { cat "$tmp/log"; fail "inert global pin beside FROM"; }
# A quoted or escaped bare redeclaration is not the plain
# spelling and does not make the global pin count.
for form in 'ARG "RUST_VERSION"' "ARG 'RUST_VERSION'" \
    'ARG RUST\_VERSION' 'ARG RUST_"VERSION"'; do
  printf 'ARG RUST_VERSION=1.96.1\nFROM registry.opensuse.org/opensuse/tumbleweed:latest AS build\n%s\n' \
    "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "non-plain bare redeclaration accepted: $form"
  grep -q 'sole plain ARG' "$tmp/log" \
    || fail "non-plain bare redeclaration unnamed: $form"
done
# A bare redeclaration in a stage without the pin names no
# version, even beside a stage-scoped pin elsewhere.
printf 'FROM registry.opensuse.org/opensuse/tumbleweed:latest AS build\nARG RUST_VERSION=1.96.1\nFROM registry.opensuse.org/opensuse/bci/bci-micro:latest\nARG RUST_VERSION\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "bare ARG in pinless stage accepted"
grep -q 'sole plain ARG' "$tmp/log" || fail "bare ARG in pinless stage unnamed"
# An ONBUILD assignment runs as a trigger in a child build
# FROM the parent stage and overrides the version there:
# ENV and ARG forms, either instruction case, refuse beside
# a matching pin; a longer key is another variable. The
# same trigger position keeps COPY --from and RUN --mount
# flag checks.
for form in 'ONBUILD ENV RUST_VERSION=1.95.0' \
    'ONBUILD ARG RUST_VERSION=1.95.0' \
    'onbuild env RUST_VERSION 1.95.0' \
    'ONBUILD ARG RUST_VERSION'; do
  printf 'FROM registry.opensuse.org/opensuse/tumbleweed:latest AS base\n%s\nFROM base AS build\nARG RUST_VERSION=1.96.1\n' \
    "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "ONBUILD override accepted: $form"
  grep -q ONBUILD "$tmp/log" || fail "ONBUILD override unnamed: $form"
done
printf 'FROM registry.opensuse.org/opensuse/tumbleweed:latest AS base\nONBUILD ENV RUST_VERSION_SUFFIX=stable\nFROM base AS build\nARG RUST_VERSION=1.96.1\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "ONBUILD suffix key"; }
printf 'FROM rust:1.96.1 AS build\nFROM debian:bookworm\nONBUILD COPY --from=rust:1.95.0 /x /y\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "ONBUILD COPY --from image accepted"
grep -q -- '--from' "$tmp/log" || fail "ONBUILD COPY --from unnamed"
printf 'FROM rust:1.96.1 AS build\nFROM debian:bookworm\nONBUILD RUN --mount=type=bind,from=rust:1.95.0,source=/x,target=/y true\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "ONBUILD RUN mount image accepted"
grep -q mount "$tmp/log" || fail "ONBUILD RUN mount unnamed"
# An ONBUILD --from/--mount resolves in the child build,
# where a parent stage alias or index names a child stage
# or an image pull: alias, index, and mount forms refuse
# beside the external-value forms above.
for form in 'ONBUILD COPY --from=rust /x /y' \
    'ONBUILD COPY --from=0 /x /y' \
    'ONBUILD RUN --mount=type=bind,from=rust,source=/x,target=/y true'; do
  printf 'FROM alpine AS rust\n%s\nFROM rust:1.96.1 AS build\n' \
    "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "ONBUILD stage flag accepted: $form"
  grep -q ONBUILD "$tmp/log" || fail "ONBUILD stage flag unnamed: $form"
done
# Image-naming flags in flag position on an instruction
# that does not take them, and non-lowercase flag spellings,
# are not the plain form.
for form in 'RUN --from=rust:1.95.0 true' \
    'COPY --mount=type=bind,from=rust:1.95.0,target=/y /x /y' \
    'ADD --from=rust:1.95.0 /x /y' \
    'ONBUILD RUN --from=rust:1.95.0 true' \
    'ONBUILD COPY --mount=from=rust:1.95.0 /x /y' \
    'COPY --FROM=rust:1.95.0 /x /y' \
    'RUN --mount=type=bind,From=rust:1.95.0,source=/x,target=/y true'; do
  printf 'FROM rust:1.96.1 AS build\n%s\n' "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "non-plain flag accepted: $form"
  grep -q flag "$tmp/log" || fail "non-plain flag unnamed: $form"
done
# Flag position is not COPY/RUN-only: HEALTHCHECK parses
# leading flags before CMD, and the builder parses leading
# flag tokens on the remaining instructions too, so an
# image-naming flag there is not literal text. Extra-dash
# spellings are the same non-plain class.
for form in 'HEALTHCHECK --from=rust:1.95.0 CMD true' \
    'HEALTHCHECK --mount=from=rust:1.95.0 CMD true' \
    'HEALTHCHECK --interval=5s --from=rust:1.95.0 CMD true' \
    'ONBUILD HEALTHCHECK --from=rust:1.95.0 CMD true' \
    'LABEL --from=rust:1.95.0 other=y' \
    'WORKDIR --from=rust:1.95.0 /app' \
    'COPY ---from=rust:1.95.0 /x /y' \
    'RUN ---mount=from=rust:1.95.0 true' \
    'HEALTHCHECK ---from=rust:1.95.0 CMD true'; do
  printf 'FROM rust:1.96.1 AS build\n%s\n' "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "flag-position form accepted: $form"
  grep -q flag "$tmp/log" || fail "flag-position form unnamed: $form"
done
# CMD/ENTRYPOINT parse leading builder flags, and the CMD
# of a HEALTHCHECK parses its own: an image flag there is
# not literal command text, behind ONBUILD too.
for form in 'CMD --from=rust:1.95.0' \
    'ENTRYPOINT --mount=from=rust:1.95.0' \
    'CMD --FROM=rust:1.95.0' 'CMD ---from=rust:1.95.0' \
    'CMD --from' 'ENTRYPOINT --mount' \
    'CMD "--from=rust:1.95.0"' 'cmd --from=rust:1.95.0' \
    'ONBUILD CMD --from=rust:1.95.0' \
    'ONBUILD ENTRYPOINT --mount=from=rust:1.95.0' \
    'HEALTHCHECK CMD --from=rust:1.95.0' \
    'HEALTHCHECK --interval=5s CMD --mount=from=rust:1.95.0' \
    'ONBUILD HEALTHCHECK CMD --from=rust:1.95.0' \
    'healthcheck cmd --from=rust:1.95.0'; do
  printf 'FROM rust:1.96.1 AS build\n%s\n' "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "command flag form accepted: $form"
  grep -q flag "$tmp/log" || fail "command flag form unnamed: $form"
done
# Literal text after the first operand stays literal, and
# the JSON form is literal command text.
printf 'FROM rust:1.96.1 AS build\nCMD echo --from=rust:1.95.0\nENTRYPOINT echo --mount=from=rust:1.95.0\nHEALTHCHECK CMD echo --from=rust:1.95.0\nCMD ["--from=rust:1.95.0"]\nENTRYPOINT ["--mount=from=rust:1.95.0"]\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "literal command flag text"; }
# --from/--mount text outside COPY/RUN flag position is
# literal text: LABEL descriptions and RUN command text,
# behind exotic whitespace too, stay allowed.
printf 'FROM rust:1.96.1 AS build\nLABEL description="example\302\240--from=source"\nLABEL other="--from=rust:1.95.0 --mount=from=rust:1.95.0"\nRUN echo\302\240--from=rust:1.95.0\nRUN echo --mount=from=rust:1.95.0\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "flag text outside flag position"; }
# A patch pin against a minor channel matches by minor, and
# a drifting patch still fails.
printf '[toolchain]\nchannel = "1.96"\n' >"$tmp/rust-toolchain.toml"
printf 'FROM registry.opensuse.org/opensuse/tumbleweed:latest AS build\nARG RUST_VERSION=1.96.1\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "patch pin minor channel"; }
printf 'FROM registry.opensuse.org/opensuse/tumbleweed:latest AS build\nARG RUST_VERSION=1.95.9\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 && fail "drifting patch pin minor channel accepted"
grep -q drifts "$tmp/log" || fail "drifting patch pin unnamed"
printf '[toolchain]\nchannel = "1.96.1"\n' >"$tmp/rust-toolchain.toml"
# An empty flag value names no stage, unnamed stage or not.
for form in 'COPY --from= /x /y' \
    'RUN --mount=type=bind,from=,source=/x,target=/y true' \
    'RUN --mount= true' 'RUN --mount=, true' \
    'RUN --mount=from true' \
    'RUN --mount=type=bind,from true' \
    'RUN --mount=FROM true'; do
  printf 'FROM rust:1.96.1\n%s\n' "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "empty flag value accepted: $form"
  grep -Eq 'does not name a stage|not in the plain spelling|empty value' \
    "$tmp/log" || fail "empty flag value unnamed: $form"
done
# An empty --mount value, a bare from option, and
# dash-prefixed from option keys are not the plain form.
for form in 'RUN --mount= true' \
    'RUN --mount=type=bind,from,target=/y true' \
    'RUN --mount=type=bind,-from=rust:1.95.0,target=/y true' \
    'RUN --mount=type=bind,--from=rust:1.95.0,target=/y true' \
    'RUN --mount=type=bind,---from=rust:1.95.0,target=/y true'; do
  printf 'FROM rust:1.96.1 AS build\n%s\n' "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "non-plain mount option accepted: $form"
  grep -q flag "$tmp/log" || fail "non-plain mount option unnamed: $form"
done
# A bare global ARG beside the global pin, empty mount
# option components, empty flag values, and a chained
# ONBUILD trigger are not the plain form.
for form in 'ARG RUST_VERSION\nARG RUST_VERSION=1.96.1\nFROM registry.opensuse.org/opensuse/tumbleweed:latest AS build\nARG RUST_VERSION' \
    'ARG RUST_VERSION=1.96.1\nARG RUST_VERSION\nFROM registry.opensuse.org/opensuse/tumbleweed:latest AS build\nARG RUST_VERSION'; do
  printf '%b\n' "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "bare global ARG accepted: $form"
  grep -q 'sole plain ARG' "$tmp/log" || fail "bare global ARG unnamed: $form"
done
for form in 'RUN --mount=type=,from=build true' \
    'RUN --mount==foo,from=build true' \
    'RUN --mount=type=bind,from=build,target= true' \
    'COPY --chmod= --from=build /x /y' \
    'COPY --chown= --from=build /x /y' \
    'RUN --network= --mount=from=build true' \
    'ONBUILD ONBUILD ARG RUST_VERSION=1.95.0' \
    'ONBUILD ONBUILD COPY --from=rust:1.95.0 /x /y'; do
  printf 'FROM rust:1.96.1 AS build\nARG RUST_VERSION=1.96.1\n%s\n' \
    "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "non-plain form accepted: $form"
  grep -Eq 'flag|ONBUILD' "$tmp/log" || fail "non-plain form unnamed: $form"
done
# A quoted or escaped flag token is still a flag: it does
# not literalise a following image flag.
for form in 'COPY "--chown=1:1" --from=rust:1.95.0 /x /y' \
    "COPY '--chown=1:1' --from=rust:1.95.0 /x /y" \
    'COPY \\--chown=1:1 --from=rust:1.95.0 /x /y' \
    'RUN "--network=none" --mount=from=rust:1.95.0 true' \
    'ONBUILD COPY "--chown=1:1" --from=rust:1.95.0 /x /y' \
    'COPY "--from" /x /y' 'COPY "---from=rust:1.95.0" /x /y' \
    'COPY "-from=rust:1.95.0" /x /y' \
    'RUN "---mount=from=rust:1.95.0" true' \
    'COPY "--chmod=" --from=build /x /y'; do
  printf 'FROM rust:1.96.1 AS build\nARG RUST_VERSION=1.96.1\n%s\n' \
    "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "quoted flag accepted: $form"
  grep -q flag "$tmp/log" || fail "quoted flag unnamed: $form"
done
# A lone -- ends flag parsing; what follows is the
# assignment or ONBUILD subcommand and is judged.
for form in 'ENV -- RUST_VERSION=1.95.0' \
    'ENV -- RUST_VERSION 1.95.0' \
    'ONBUILD -- ENV RUST_VERSION=1.95.0' \
    'ONBUILD -- ARG RUST_VERSION=1.95.0' \
    'ONBUILD -- COPY --from=rust:1.95.0 /x /y' \
    'ONBUILD -- RUN --mount=from=rust:1.95.0 true'; do
  printf 'FROM rust:1.96.1 AS build\nARG RUST_VERSION=1.96.1\n%s\n' \
    "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "lone -- form accepted: $form"
  grep -Eq 'RUST_VERSION|ONBUILD' "$tmp/log" \
    || fail "lone -- form unnamed: $form"
done
printf 'FROM rust:1.96.1 AS build\nENV -- OTHER=1\nCOPY -- --from=source /y\n' \
  >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "lone -- literal operands"; }
# An overlong ARG/ENV assignment line refuses before
# tokenization, in either ENV form and behind ONBUILD; a
# long value under the limit still passes.
long_value=$(printf 'x%.0s' {1..20000})
for form in "ENV OTHER=$long_value" "ARG OTHER=$long_value" \
    "ENV OTHER $long_value" "ONBUILD ENV OTHER=$long_value"; do
  printf 'FROM rust:1.96.1 AS build\nARG RUST_VERSION=1.96.1\n%s\n' \
    "$form" >"$tmp/Dockerfile"
  run >"$tmp/log" 2>&1 && fail "overlong assignment accepted"
  grep -q overlong "$tmp/log" || fail "overlong assignment unnamed"
done
long_value=$(printf 'x%.0s' {1..8000})
printf 'FROM rust:1.96.1 AS build\nARG RUST_VERSION=1.96.1\nENV OTHER=%s\n' \
  "$long_value" >"$tmp/Dockerfile"
run >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "long value under limit"; }
echo "toolchain-drift tests passed"
