#!/usr/bin/env python3
"""Classify a diff as docs-only or code for job gating.

Changed files come from `git diff --name-only <base>...HEAD`.
Every changed file matching an ignore pattern makes the diff
docs-only; one unmatched file makes it code. An all-zero base
names no diff and classifies as code, so heavy jobs run. An
unresolvable base fails. Inputs arrive in the environment:
INPUT_BASE, EVENT_BASE_SHA, INPUT_IGNORE_PATTERNS.
Outputs: docs-only, code, changed-count.
"""

import fnmatch
import os
import subprocess
import sys

DEFAULT_PATTERNS = [
    "*.md",
    "*.rst",
    "docs/**",
    "LICENSE",
    "LICENSE-*",
    "COPYING",
    "COPYING-*",
    "NOTICE",
    "NOTICE-*",
    ".github/ISSUE_TEMPLATE/**",
    ".github/PULL_REQUEST_TEMPLATE",
    ".github/PULL_REQUEST_TEMPLATE.md",
]


def matches(path: str, pattern: str) -> bool:
    if pattern.endswith("/**"):
        prefix = pattern[:-3]
        return path == prefix or path.startswith(prefix + "/")
    if pattern.startswith("**/"):
        return fnmatch.fnmatch(path, pattern[3:]) or fnmatch.fnmatch(
            path, "*/" + pattern[3:]
        )
    if "/" not in pattern:
        return fnmatch.fnmatch(path.rsplit("/", 1)[-1], pattern)
    return fnmatch.fnmatch(path, pattern)


def emit(docs_only: bool, changed: int) -> None:
    print(f"docs-only={str(docs_only).lower()} code={str(not docs_only).lower()} "
          f"changed={changed}")
    output = os.environ.get("GITHUB_OUTPUT", "")
    if output:
        with open(output, "a", encoding="utf-8") as handle:
            handle.write(f"docs-only={str(docs_only).lower()}\n")
            handle.write(f"code={str(not docs_only).lower()}\n")
            handle.write(f"changed-count={changed}\n")


def main() -> int:
    base = os.environ.get("INPUT_BASE", "") or os.environ.get(
        "EVENT_BASE_SHA", ""
    )
    if not base:
        base = "origin/main"
    if set(base) == {"0"}:
        emit(False, 0)
        return 0
    patterns = [
        line.strip()
        for line in os.environ.get("INPUT_IGNORE_PATTERNS", "").splitlines()
        if line.strip()
    ] or DEFAULT_PATTERNS
    result = subprocess.run(
        ["git", "diff", "--name-only", f"{base}...HEAD"],
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        print(f"cannot diff against base {base}: {result.stderr.strip()}",
              file=sys.stderr)
        return 2
    changed = [line for line in result.stdout.splitlines() if line]
    docs_only = all(
        any(matches(path, pattern) for pattern in patterns)
        for path in changed
    )
    emit(docs_only, len(changed))
    return 0


if __name__ == "__main__":
    sys.exit(main())
