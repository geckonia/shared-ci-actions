#!/usr/bin/env python3
"""Reject output-directory entries outside the asset directories.

Usage: check-output-entries.py <output-dir> <base-name>...

The generator writes each asset directory under its base name in
the output directory. Any other entry is generated output nobody
committed or compared, or a supplied output directory holding
files the comparison does not cover.
"""

import os
import sys


def main(argv):
    output_dir, base_names = argv[1], set(argv[2:])
    problems = [
        entry
        for entry in sorted(os.listdir(output_dir))
        if entry not in base_names
    ]
    for entry in problems:
        print(
            "output directory entry outside the asset "
            f"directories: {entry}",
            file=sys.stderr,
        )
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
