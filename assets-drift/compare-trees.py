#!/usr/bin/env python3
"""Compare a committed asset tree against a generated one.

Usage: compare-trees.py <committed-dir> <generated-dir>

Relative paths, entry types, executable bits, symlink targets,
and file contents must all match. `diff -r` compares contents
only, so a mode change on a committed asset passes it. The
executable bit is the mode git tracks; other permission bits
follow the runner umask and compare equal.
"""

import filecmp
import os
import stat
import sys


def entries(root):
    found = {}
    for dirpath, dirnames, filenames in os.walk(root):
        for name in dirnames + filenames:
            path = os.path.join(dirpath, name)
            found[os.path.relpath(path, root)] = path
    return found


def describe(path):
    mode = os.lstat(path).st_mode
    if stat.S_ISLNK(mode):
        return ("symlink", os.readlink(path))
    if stat.S_ISDIR(mode):
        return ("directory", None)
    if stat.S_ISREG(mode):
        return ("file", bool(mode & 0o111))
    return ("other", stat.S_IMODE(mode))


def main(argv):
    committed_root, generated_root = argv[1], argv[2]
    committed = entries(committed_root)
    generated = entries(generated_root)
    problems = []
    for relative in sorted(set(committed) | set(generated)):
        if relative not in generated:
            problems.append(f"only in committed assets: {relative}")
            continue
        if relative not in committed:
            problems.append(f"only in generated assets: {relative}")
            continue
        committed_desc = describe(committed[relative])
        generated_desc = describe(generated[relative])
        if committed_desc != generated_desc:
            problems.append(
                f"differs: {relative} "
                f"(committed {committed_desc}, generated {generated_desc})"
            )
            continue
        if committed_desc[0] == "file" and not filecmp.cmp(
            committed[relative], generated[relative], shallow=False
        ):
            problems.append(f"contents differ: {relative}")
    for problem in problems:
        print(problem, file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
