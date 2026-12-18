#!/usr/bin/env bash
# Tests for validate.sh.
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)

valid() {
  INPUT_LANGUAGE="$1" INPUT_BUILD_MODE="$2" INPUT_QUERIES="$3" \
    INPUT_UPLOAD="$4" bash "$script_dir/validate.sh"
}
invalid() {
  if valid "$@" 2> /dev/null; then
    echo "FAIL: accepted language=$1 build-mode=$2 queries=$3 upload=$4" >&2
    exit 1
  fi
}

valid rust none security-and-quality true
valid actions none "" false
valid javascript-typescript autobuild security-extended true
invalid "" none security-and-quality true
invalid cobol none security-and-quality true
invalid rust sometimes security-and-quality true
invalid rust none "security and quality" true
invalid rust none security-and-quality yes

echo "codeql validate tests passed"
