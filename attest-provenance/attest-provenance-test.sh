#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
digest=sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
run() { SUBJECT_PATH="$1" SUBJECT_NAME="$2" SUBJECT_DIGEST="$3" PUSH_TO_REGISTRY="$4" bash "$here/validate.sh"; }
run "dist/*.tar.gz" "" "" false
run "" "ghcr.io/geckonia/tool" "$digest" true
if run "dist/*.tar.gz" "ghcr.io/geckonia/tool" "$digest" false 2>/dev/null; then echo "FAIL: both subjects" >&2; exit 1; fi
if run "dist/*.tar.gz" "" "" true 2>/dev/null; then echo "FAIL: push with path" >&2; exit 1; fi
if run "" "ghcr.io/geckonia/tool" "sha256:nothex" false 2>/dev/null; then echo "FAIL: bad digest" >&2; exit 1; fi
if run "" "ghcr.io/geckonia/tool" "sha256:0123" false 2>/dev/null; then echo "FAIL: short digest" >&2; exit 1; fi
if run "" "" "" false 2>/dev/null; then echo "FAIL: no subject" >&2; exit 1; fi
if run "dist/*.tar.gz" "" "" maybe 2>/dev/null; then echo "FAIL: bad push flag" >&2; exit 1; fi
if run "dist/*.tar.gz" "" "" "" 2>/dev/null; then echo "FAIL: empty push flag" >&2; exit 1; fi
echo "attest-provenance tests passed"
