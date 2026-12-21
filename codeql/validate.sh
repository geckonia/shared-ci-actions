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
# A whitespace-only, comment-only, or recognizably no-op-only
# command builds nothing between init and analyze, the same as
# no command. The helper beside this script is a bounded
# heuristic, not a shell interpreter: it rejects common no-op
# spellings through literal assignments and common wrappers
# such as env and bash -c, and fails closed on malformed input.
# An unrecognized command, an unlisted tool subcommand or
# wrapper, and a name that does not resolve from a literal
# assignment count as building, so a custom build script or
# tool passes; review owns those shapes.
script_dir=$(cd "$(dirname "$0")" && pwd)
if [ "$build_mode" = "manual" ] \
    && ! python3 "$script_dir/check-build-command.py"; then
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
# A category is the derived /language:<language> shape, an
# explicit /-prefixed name, or a legacy default category a
# pre-shared workflow uploaded under
# (.github/workflows/<file>:<job>[/<matrix>...]); the legacy
# shape stays passable so adoption can keep the configuration
# code scanning already expects on the default branch.
if [ -n "$category" ] \
    && ! [[ "$category" =~ ^(/[A-Za-z0-9_./:-]+|\.github/workflows/[A-Za-z0-9_.-]+\.ya?ml:[A-Za-z0-9_./:-]+)$ ]]; then
  echo "invalid category input: $category" >&2
  exit 2
fi
# Degenerate segments name no configuration either shape
# uploads under: every /- and :-separated segment is
# non-empty and neither . nor .. . A dot stem is degenerate
# only as the legacy workflow filename, so that check strips
# the extension from that filename alone; a custom category
# segment such as ..yml keeps passing.
case "$category" in
  */|*:)
    echo "invalid category input: $category" >&2
    exit 2
    ;;
esac
if [ -n "$category" ]; then
  category_segments=${category#/}
  category_segments=${category_segments//:/\/}
  IFS=/ read -r -a category_parts <<< "$category_segments"
  for category_part in "${category_parts[@]}"; do
    case "$category_part" in
      ""|.|..)
        echo "invalid category input: $category" >&2
        exit 2
        ;;
    esac
  done
  case "$category" in
    .github/workflows/*)
      workflow_file=${category#.github/workflows/}
      workflow_file=${workflow_file%%:*}
      case "$workflow_file" in
        *.yml) workflow_stem=${workflow_file%.yml} ;;
        *) workflow_stem=${workflow_file%.yaml} ;;
      esac
      case "$workflow_stem" in
        ""|.|..)
          echo "invalid category input: $category" >&2
          exit 2
          ;;
      esac
      ;;
  esac
fi
