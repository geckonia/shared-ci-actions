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
# No-op segments with arguments, assignments, wrappers, and
# print commands build nothing, however they are spelled; a
# separator inside quotes or a comment is not a segment, and a
# build segment that cannot run is not a build.
# The single-quoted command substitutions in the lists are the
# commands under test, not expansions in this script.
# shellcheck disable=SC2016
for command in \
  "true foo" ": foo" "false foo" "pwd -L" "export" "umask" \
  "umask 022" "FOO=bar true" "x=1 y=2" "readonly x=1" \
  "declare x=1" "alias x=true" "/bin/true" "env true" \
  "env FOO=bar" "bash -c true" "sh -ec 'echo hi'" "eval true" \
  'echo "a;make"' "printf x | cat" "command true" \
  "builtin true" "builtin make" "exec true" "timeout 5 true" \
  "nice -n 5 true" "xargs true" "xargs" "sleep 1" "cat file" \
  "ls -la" "test -f x" "[ -f x ]" "[[ -f x ]]" "cd /tmp && pwd" \
  "command -v make" "type make" 'echo $(true)' \
  "false && make" "true || make" "exit 0; make" \
  "if false; then make; fi" "while false; do make; done" \
  "for i in; do make; done" "f() { make; }" \
  "f() { true; }; f" "make() { true; }; make" \
  "alias m=make; m" "make --version" "make -n" \
  "python3 -c pass" "find . -name x" "grep -r foo ." \
  "trap - EXIT" "true > /dev/null" "> file" \
  "bash -euo pipefail -c true" "git status" "jq . file" \
  "docker run --rm alpine true" "uv run true" \
  "xvfb-run true" "python3 -c 'print(1)'"; do
  invalid c-cpp manual "" true "$command"
done
invalid c-cpp manual "" true "cat <<EOF
make
EOF"
# shellcheck disable=SC2016
for command in \
  "make -j4" "env FOO=bar make" "FOO=bar make" "bash -c make" \
  "eval make" "timeout 5 make" "xargs make" "command make" \
  "exec make" "sudo make" "cat file | make" \
  'echo "a;make"; make' 'echo $(make)' \
  "if [ -f Makefile ]; then make; fi" \
  "for d in a b; do make -C \$d; done" \
  "case \$OS in Linux) make;; *) true;; esac" \
  "f() { make; }; f" "trap 'make' EXIT" "./build.sh" \
  "cargo build" "cmake --build build" "false || make" \
  "bash -euo pipefail -c make" "docker run --rm alpine make" \
  "uv run pytest"; do
  valid c-cpp manual "" true "$command"
done
valid c-cpp manual "" true "bash <<EOF
make
EOF"
invalid c-cpp autobuild "" true "make"
invalid c-cpp none "" true "make"
# Malformed queries and category.
invalid rust none "security-extended," true
invalid rust none ",security-extended" true
invalid rust none "security-extended,,security-and-quality" true
invalid rust none "" true "" "language:rust"
invalid rust none "" true "" "/language: rust"

echo "codeql validate tests passed"
