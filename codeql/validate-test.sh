#!/usr/bin/env bash
# Tests for validate.sh.
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)

valid() {
  INPUT_LANGUAGE="$1" INPUT_BUILD_MODE="$2" INPUT_QUERIES="$3" \
    INPUT_UPLOAD="$4" INPUT_BUILD_COMMAND="${5:-}" \
    INPUT_CATEGORY="${6:-}" bash "$script_dir/validate.sh"
}
invalid() {
  if valid "$@" 2> /dev/null; then
    echo "FAIL: accepted language=$1 build-mode=$2 queries=$3 upload=$4 build-command=${5:-} category=${6:-}" >&2
    exit 1
  fi
}

valid rust none security-and-quality true
valid actions none "" false
valid actions none "" failure-only
valid c-cpp autobuild security-extended true
valid c-cpp manual security-extended true "make -j4"
valid go autobuild "" true
valid swift manual "" true "xcodebuild build"
valid java-kotlin none "" true
valid rust none "codeql/rust-queries:codeql-suites/rust-security-and-quality.qls" true
valid rust none "+security-and-quality" true
valid rust none "security-extended, security-and-quality" true
valid rust none "" true "" "/language:rust"
invalid "" none security-and-quality true
invalid cobol none security-and-quality true
invalid rust sometimes security-and-quality true
invalid rust none "security and quality" true
invalid rust none security-and-quality yes
# Unsupported language/build-mode pairs.
invalid swift none "" true
invalid go none "" true
invalid rust autobuild "" true
invalid rust manual "" true "cargo build"
invalid python autobuild "" true
invalid actions manual "" true "make"
# Manual mode without its build command, and a build command
# outside manual mode.
invalid c-cpp manual "" true
invalid c-cpp manual "" true ""
invalid c-cpp manual "" true "   "
invalid c-cpp manual "" true " 	 "
invalid c-cpp autobuild "" true "   "
valid c-cpp manual "" true " make -j4 "
# A comment-only or no-op-only command builds nothing.
invalid c-cpp manual "" true "# make"
invalid c-cpp manual "" true ":"
invalid c-cpp manual "" true "true"
invalid c-cpp manual "" true "true # build"
invalid c-cpp manual "" true ":; true"
invalid c-cpp manual "" true "(true)"
invalid c-cpp manual "" true "exit 0"
invalid c-cpp manual "" true "echo building"
valid c-cpp manual "" true "true && make -j4"
valid c-cpp manual "" true "# build
make -j4"
invalid c-cpp autobuild "" true "make"
invalid c-cpp none "" true "make"
# Malformed queries and category.
invalid rust none "security-extended," true
invalid rust none ",security-extended" true
invalid rust none "security-extended,,security-and-quality" true
invalid rust none "" true "" "language:rust"
invalid rust none "" true "" "/language: rust"

echo "codeql validate tests passed"
