#!/usr/bin/env python3
"""Print a cache-key fragment for a cargo argument set.

The fragment names the inputs that change dependency
compilation: feature selection, profile, and target triple.
Check names, package scope, and target selection stay out, so
clippy, test, and assets jobs with the same scope and features
share one cache generation. Argument strings arrive one per
line in CACHE_KEY_INPUTS; a bare feature list arrives in
CACHE_KEY_FEATURES.
"""

import hashlib
import os
import sys

VALUE_FLAGS = {
    "--features": "features",
    "-F": "features",
    "--package": "skip",
    "-p": "skip",
    "--profile": "profile",
    "--target": "target",
}
BOOL_FLAGS = {
    "--all-features": "all-features",
    "--no-default-features": "no-default-features",
    "--workspace": "skip",
    "--all": "skip",
    "--release": "profile=release",
}


def collect() -> set[str]:
    tokens: set[str] = set()
    features: set[str] = set()

    def add(kind: str, value: str) -> None:
        if kind == "features":
            for feature in value.replace(" ", ",").split(","):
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
            elif word.startswith("-p") and len(word) > 2:
                pass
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
