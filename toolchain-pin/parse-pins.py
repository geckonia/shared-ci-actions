#!/usr/bin/env python3
"""Print the dtolnay/rust-toolchain refs used by workflow files.

Only `uses:` values count: a commented-out pin, a mention in a
run script, or another action's name contributes nothing. The
owner and repository match case-insensitively, as GitHub resolves
them, and a quoted uses value parses without its quotes. A file
that cannot be read as UTF-8 text exits 2 naming the file: an
unreadable workflow file is unchecked, never skipped.
"""

import re
import sys

USES = re.compile(r"^\s*-?\s*uses\s*:\s*(.+?)\s*$")
PIN = re.compile(
    r"dtolnay/rust-toolchain(?:/[^@\s]+)?@(\S+)$", re.IGNORECASE
)


def uses_value(raw):
    raw = raw.strip()
    if raw[:1] in ("'", '"'):
        quote = raw[0]
        end = raw.find(quote, 1)
        if end == -1:
            return raw[1:]
        return raw[1:end]
    # An unquoted value ends at a comment.
    return raw.split(" #", 1)[0].strip()


def main(argv):
    refs = []
    for path in argv[1:]:
        try:
            with open(path, encoding="utf-8") as handle:
                lines = handle.readlines()
        except (OSError, UnicodeDecodeError) as error:
            print(f"cannot read workflow file {path}: {error}",
                  file=sys.stderr)
            return 2
        for line in lines:
            match = USES.match(line)
            if not match:
                continue
            pin = PIN.match(uses_value(match.group(1)))
            if pin:
                refs.append(pin.group(1))
    for ref in sorted(set(refs)):
        print(ref)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
