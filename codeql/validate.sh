#!/usr/bin/env bash
# Validate codeql action inputs before CodeQL init runs. An unknown
# language, an unsupported language/build-mode pair, or a manual
# build mode without its build command fails here with the
# accepted values named, instead of inside the CodeQL bundle
# download or as an analysis of an unbuilt tree.
set -euo pipefail

language="${INPUT_LANGUAGE:-}"
build_mode="${INPUT_BUILD_MODE:-}"
build_command="${INPUT_BUILD_COMMAND:-}"
upload="${INPUT_UPLOAD:-}"
queries="${INPUT_QUERIES:-}"
category="${INPUT_CATEGORY:-}"

case "$language" in
  actions|c-cpp|csharp|go|java-kotlin|javascript-typescript|python|ruby|rust|swift) ;;
  *)
    echo "invalid language input: $language (want a CodeQL language)" >&2
    exit 2
    ;;
esac
case "$build_mode" in
  none|autobuild|manual) ;;
  *)
    echo "invalid build-mode input: $build_mode (want none, autobuild, or manual)" >&2
    exit 2
    ;;
esac
# Build modes CodeQL supports per language: none creates the
# database without a build (interpreted languages, C/C++, C#,
# Java, Rust); autobuild and manual build the code (C/C++, C#,
# Go, Java/Kotlin, Swift).
case "$language" in
  actions|javascript-typescript|python|ruby|rust)
    supported="none"
    ;;
  go|swift)
    supported="autobuild manual"
    ;;
  *)
    supported="none autobuild manual"
    ;;
esac
case " $supported " in
  *" $build_mode "*) ;;
  *)
    echo "invalid build-mode input: $build_mode for language $language (want one of: $supported)" >&2
    exit 2
    ;;
esac
# A whitespace-only, comment-only, or no-op-only command builds
# nothing between init and analyze, the same as no command. The
# command splits on shell separators; a segment that only prints,
# sets shell state, or exits is not a build segment, and a
# command with no build segment fails. A build segment beside
# no-op segments is a build command.
build_segments=$(printf '%s' "$build_command" | tr '\r\n' ';;' \
  | sed -e 's/&&/;/g' -e 's/||/;/g' -e 's/[|&]/;/g')
builds=0
saved_ifs=$IFS
IFS=';'
set -f
# The unquoted expansion is the segment split itself.
# shellcheck disable=SC2206
segments=($build_segments)
set +f
IFS=$saved_ifs
for segment in ${segments[@]+"${segments[@]}"}; do
  segment="${segment#"${segment%%[![:space:]]*}"}"
  segment="${segment%"${segment##*[![:space:]]}"}"
  case "$segment" in
    '#'*) segment="" ;;
    *' #'*) segment="${segment%%' #'*}" ;;
  esac
  segment="${segment#"${segment%%[![:space:]]*}"}"
  segment="${segment%"${segment##*[![:space:]]}"}"
  while true; do
    case "$segment" in
      '('*|'{'*|'!'*)
        segment="${segment#?}"
        segment="${segment#"${segment%%[![:space:]]*}"}"
        ;;
      *')'|*'}')
        segment="${segment%?}"
        segment="${segment%"${segment##*[![:space:]]}"}"
        ;;
      'command '*|'builtin '*|'exec '*)
        segment="${segment#* }"
        segment="${segment#"${segment%%[![:space:]]*}"}"
        ;;
      *) break ;;
    esac
  done
  case "$segment" in
    ""|:|true|false|exit|exit\ *|return|return\ *|echo|echo\ *|\
printf|printf\ *|pwd|cd|cd\ *|export\ *|set|set\ *|unset\ *|\
umask\ *|shift|shift\ *) ;;
    *)
      if ! [[ "$segment" =~ ^[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*$ ]]; then
        builds=1
      fi
      ;;
  esac
done
if [ "$build_mode" = "manual" ] && [ "$builds" -eq 0 ]; then
  echo "build-mode manual needs a build-command input that builds: the build runs between CodeQL init and analyze" >&2
  exit 2
fi
if [ "$build_mode" != "manual" ] && [ -n "$build_command" ]; then
  echo "build-command input has no meaning with build-mode $build_mode" >&2
  exit 2
fi
case "$upload" in
  true|false|failure-only) ;;
  *)
    echo "invalid upload input: $upload (want true, false, or failure-only)" >&2
    exit 2
    ;;
esac
# Query suites are comma-separated names, paths, or pack
# references such as codeql/rust-queries:codeql-suites/x.qls; a
# leading + adds to the config-file queries instead of replacing
# them.
if [ -n "$queries" ] \
    && ! [[ "$queries" =~ ^\+?[A-Za-z0-9_./@:-]+(,[[:space:]]*[A-Za-z0-9_./@:-]+)*$ ]]; then
  echo "invalid queries input: $queries" >&2
  exit 2
fi
if [ -n "$category" ] \
    && ! [[ "$category" =~ ^/[A-Za-z0-9_./:-]+$ ]]; then
  echo "invalid category input: $category" >&2
  exit 2
fi
