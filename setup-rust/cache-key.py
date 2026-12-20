#!/usr/bin/env python3
"""Print a cache-key fragment for a cargo argument set.

The fragment names the inputs that change dependency
compilation: feature selection, profile, target triple,
--config overrides, and unstable -Z flags.
Check names, package scope, and target selection stay out, so
clippy, test, and assets jobs with the same scope and features
share one cache generation. Argument strings arrive one per
line in CACHE_KEY_INPUTS; a bare feature list arrives in
CACHE_KEY_FEATURES.
"""

import hashlib
import os
import re
import sys

VALUE_FLAGS = {
    "--features": "features",
    "-F": "features",
    "--package": "skip",
    "-p": "skip",
    "--profile": "profile",
    "--cargo-profile": "profile",
    "--target": "target",
    "--config": "config",
    "-Z": "unstable",
    # Value flags naming no compilation scope: consuming the
    # value keeps a flag-shaped value out of the fragment.
    "--manifest-path": "skip",
    "--exclude": "skip",
    "--jobs": "skip",
    "-j": "skip",
    "--build-jobs": "skip",
    "--message-format": "skip",
    "--color": "skip",
    "--target-dir": "skip",
    "--bin": "skip",
    "--test": "skip",
    "--bench": "skip",
    "--example": "skip",
}
BOOL_FLAGS = {
    "--all-features": "all-features",
    "--no-default-features": "no-default-features",
    "--workspace": "skip",
    "--all": "skip",
    "--release": "profile=release",
}
# Short clusters spell the same scope: -qr is --release and
# -qFgen names the gen feature. A value letter takes the
# cluster remainder, a leading = stripped, or the next word
# when the remainder is empty.
SHORT_BOOL = {"q": "skip", "v": "skip", "r": "profile=release"}
SHORT_VALUE = {"F": "features", "Z": "unstable", "p": "skip", "j": "skip"}


def collect() -> set[str]:
    tokens: set[str] = set()
    features: set[str] = set()

    def add(kind: str, value: str) -> None:
        if kind == "features":
            # A bare feature list separates on any whitespace or
            # comma, matching the assets-drift features input.
            for feature in re.split(r"[\s,]+", value):
                if feature:
                    features.add(feature)
        elif value and kind != "skip":
            tokens.add(f"{kind}={value}")

    for line in os.environ.get("CACHE_KEY_INPUTS", "").splitlines():
        words = line.split()
        index = 0
        while index < len(words):
            word = words[index]
            if word == "--":
                break
            name, eq, attached = word.partition("=")
            if eq and name in VALUE_FLAGS:
                add(VALUE_FLAGS[name], attached)
            elif word in VALUE_FLAGS:
                if index + 1 < len(words):
                    add(VALUE_FLAGS[word], words[index + 1])
                    index += 1
            elif word in BOOL_FLAGS and BOOL_FLAGS[word] != "skip":
                tokens.add(BOOL_FLAGS[word])
            elif word.startswith("-") and not word.startswith("--") \
                    and len(word) > 1:
                cluster = word[1:]
                pos = 0
                while pos < len(cluster):
                    letter = cluster[pos]
                    if letter in SHORT_BOOL:
                        if SHORT_BOOL[letter] != "skip":
                            tokens.add(SHORT_BOOL[letter])
                        pos += 1
                    elif letter in SHORT_VALUE:
                        rest = cluster[pos + 1:].removeprefix("=")
                        if rest:
                            add(SHORT_VALUE[letter], rest)
                        elif index + 1 < len(words):
                            add(SHORT_VALUE[letter], words[index + 1])
                            index += 1
                        break
                    else:
                        # An unknown short flag names no scope;
                        # the remainder is its value, not a cluster.
                        break
            index += 1
    add("features", os.environ.get("CACHE_KEY_FEATURES", ""))
    # Package scope stays out: a generator package inside the
    # workspace shares the workspace dependency generation.
    if features:
        tokens.add("features=" + ",".join(sorted(features)))
    return tokens


def main() -> int:
    tokens = sorted(collect())
    if not tokens:
        print("default")
        return 0
    digest = hashlib.sha256("\n".join(tokens).encode()).hexdigest()
    print(digest[:16])
    return 0


if __name__ == "__main__":
    sys.exit(main())
