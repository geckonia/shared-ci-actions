#!/usr/bin/env python3
"""Classify a diff as docs-only or code for job gating.

Changed files come from `git diff --name-status -z` against the
merge base of the base ref and HEAD; both sides of a rename or
copy classify. Every changed path matching an ignore pattern
makes the diff docs-only; one unmatched path makes it code. An
empty diff and an all-zero base classify as code, so heavy jobs
run instead of skipping on a gating mistake. An option-like or
unresolvable base fails. Inputs arrive in the environment:
INPUT_BASE, EVENT_BASE_SHA, INPUT_IGNORE_PATTERNS.
Outputs: docs-only, code, changed-count (changed entries; a
rename or copy is one entry classifying by both paths).
"""

import fnmatch
import functools
import os
import subprocess
import sys

# Known documentation files only. A directory name alone
# never classifies: src/docs/mod.rs is source, not documentation,
# so no directory-wide pattern belongs in this set. An
# unlisted file type under docs/ classifies as code and the
# gated job runs.
DEFAULT_PATTERNS = [
    "*.md",
    "*.rst",
    "LICENSE",
    "LICENSE.md",
    "LICENSE.txt",
    "LICENSE-*.md",
    "LICENSE-*.txt",
    "LICENSE-MIT",
    "LICENSE-APACHE",
    "LICENSE-BSD",
    "LICENSE-GPL",
    "LICENSE-LGPL",
    "LICENSE-MPL",
    "LICENSE-ISC",
    "COPYING",
    "COPYING.md",
    "COPYING.txt",
    "COPYING.LESSER",
    "NOTICE",
    "NOTICE.md",
    "NOTICE.txt",
    ".github/ISSUE_TEMPLATE/*.yml",
    ".github/ISSUE_TEMPLATE/*.yaml",
    ".github/PULL_REQUEST_TEMPLATE",
]


def matches(path: str, pattern: str) -> bool:
    # A pattern without a slash matches the file name at any
    # depth. Otherwise matching is by path segment: a "**"
    # segment matches zero or more whole segments, and every
    # other segment matches one segment, so "**/docs/**"
    # covers a docs directory at the root and nested, and
    # never a segment that merely contains the name.
    if "/" not in pattern:
        return fnmatch.fnmatchcase(path.rsplit("/", 1)[-1], pattern)
    return _match_segments(tuple(path.split("/")),
                           tuple(pattern.split("/")))


@functools.lru_cache(maxsize=None)
def _match_segments(path: tuple[str, ...],
                    pattern: tuple[str, ...]) -> bool:
    if not pattern:
        return not path
    head, rest = pattern[0], pattern[1:]
    if head == "**":
        return any(
            _match_segments(path[index:], rest)
            for index in range(len(path) + 1)
        )
    if not path:
        return False
    return fnmatch.fnmatchcase(path[0], head) and _match_segments(
        path[1:], rest
    )


def emit(docs_only: bool, changed: int) -> None:
    print(f"docs-only={str(docs_only).lower()} code={str(not docs_only).lower()} "
          f"changed={changed}")
    output = os.environ.get("GITHUB_OUTPUT", "")
    if output:
        with open(output, "a", encoding="utf-8") as handle:
            handle.write(f"docs-only={str(docs_only).lower()}\n")
            handle.write(f"code={str(not docs_only).lower()}\n")
            handle.write(f"changed-count={changed}\n")


def changed_entries(base_commit: str) -> list[list[str]] | None:
    result = subprocess.run(
        ["git", "-c", "color.ui=never", "diff", "--no-color",
         "--no-ext-diff", "--no-textconv", "--name-status", "-z",
         "-M", "-C", "--find-copies-harder", "--end-of-options",
         f"{base_commit}...HEAD"],
        capture_output=True,
        check=False,
    )
    if result.returncode != 0:
        print("cannot diff against base "
              f"{base_commit}: {result.stderr.decode(errors='replace').strip()}",
              file=sys.stderr)
        return None
    fields = result.stdout.decode(errors="surrogateescape").split("\0")
    entries: list[list[str]] = []
    index = 0
    while index < len(fields):
        status = fields[index]
        index += 1
        if not status:
            continue
        if status[0] in "RC":
            entries.append(fields[index:index + 2])
            index += 2
        else:
            entries.append(fields[index:index + 1])
            index += 1
    if any(not entry or not all(entry) for entry in entries):
        print("cannot parse diff name-status output", file=sys.stderr)
        return None
    return entries


def main() -> int:
    base = os.environ.get("INPUT_BASE", "") or os.environ.get(
        "EVENT_BASE_SHA", ""
    )
    if not base:
        base = "origin/main"
    if set(base) == {"0"}:
        emit(False, 0)
        return 0
    if base.startswith("-"):
        print(f"invalid base input: {base}", file=sys.stderr)
        return 2
    resolved = subprocess.run(
        ["git", "rev-parse", "--verify", "--quiet", "--end-of-options",
         f"{base}^{{commit}}"],
        capture_output=True,
        text=True,
        check=False,
    )
    if resolved.returncode != 0 or not resolved.stdout.strip():
        print(f"base input does not resolve to a commit: {base}",
              file=sys.stderr)
        return 2
    patterns = [
        line.strip()
        for line in os.environ.get("INPUT_IGNORE_PATTERNS", "").splitlines()
        if line.strip()
    ] or DEFAULT_PATTERNS
    entries = changed_entries(resolved.stdout.strip())
    if entries is None:
        return 2
    paths = [path for entry in entries for path in entry]
    docs_only = bool(entries) and all(
        any(matches(path, pattern) for pattern in patterns)
        for path in paths
    )
    emit(docs_only, len(entries))
    return 0


if __name__ == "__main__":
    sys.exit(main())
