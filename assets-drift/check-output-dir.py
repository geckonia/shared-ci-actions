#!/usr/bin/env python3
"""Reject an assets-drift output directory overlapping the assets.

Usage: check-output-dir.py <output-dir> <asset-dir>...

Paths compare after symlink and dot-segment resolution. The
output directory must not equal, contain, or sit inside a
committed asset directory: an ancestor output directory makes
the generator overwrite the committed assets and compare them
against themselves.
"""

import os
import sys


def contains(parent, child):
    return child == parent or child.startswith(parent + os.sep)


def main(argv):
    output = os.path.realpath(argv[1])
    for asset in argv[2:]:
        asset_path = os.path.realpath(asset)
        if contains(output, asset_path) or contains(asset_path, output):
            print(
                f"output-dir input overlaps a committed asset "
                f"directory: {argv[1]} vs {asset}",
                file=sys.stderr,
            )
            return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
