#!/usr/bin/env python3
"""Validate dependency-review license and package URL inputs.

License entries are SPDX license expressions: license identifiers
and LicenseRef and DocumentRef forms joined by AND and OR, with
WITH naming an exception, parentheses grouping, and a trailing +
on a license identifier. An unbalanced parenthesis or a trailing
operator is not an expression and fails. Package URL entries are
pkg:type/name values with an optional version, qualifiers, and
subpath; a version or qualifier value may hold a colon, as in a
docker sha256 digest or a repository_url qualifier.
"""

import os
import re
import sys

IDENTIFIER = re.compile(r"[A-Za-z0-9.:-]+")
LICENSE_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9.-]*")
EXCEPTION_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9.-]*")
IDSTRING = r"[A-Za-z0-9.-]+"
LICENSE_REF = re.compile(rf"LicenseRef-{IDSTRING}")
DOCUMENT_REF = re.compile(
    rf"DocumentRef-{IDSTRING}:LicenseRef-{IDSTRING}"
)
PURL_TYPE = re.compile(r"[A-Za-z][A-Za-z0-9.+-]*")
PURL_SEGMENT = re.compile(r"[A-Za-z0-9._~%@+:-]+")
PURL_VERSION = re.compile(r"[A-Za-z0-9._~%+:-]+")
QUALIFIER_KEY = re.compile(r"[A-Za-z][A-Za-z0-9._-]*")
QUALIFIER_VALUE = re.compile(r"[A-Za-z0-9._~%+:/@=?-]+")
OPERATORS = ("AND", "OR", "WITH")


class ExpressionError(Exception):
    pass


def tokenize(expression):
    tokens = []
    index = 0
    while index < len(expression):
        char = expression[index]
        if char.isspace():
            index += 1
        elif char in "()+":
            tokens.append((char, index, index + 1))
            index += 1
        else:
            match = IDENTIFIER.match(expression, index)
            if not match:
                raise ExpressionError(expression)
            tokens.append((match.group(), index, match.end()))
            index = match.end()
    return tokens


class Parser:
    def __init__(self, tokens):
        self.tokens = tokens
        self.index = 0

    def peek(self):
        if self.index < len(self.tokens):
            return self.tokens[self.index][0]
        return None

    def take(self):
        token = self.peek()
        self.index += 1
        return token

    def parse(self):
        self.parse_or(0)
        if self.peek() is not None:
            raise ExpressionError(self.peek())

    def parse_or(self, depth):
        self.parse_and(depth)
        while self.peek() == "OR":
            self.take()
            self.parse_and(depth)

    def parse_and(self, depth):
        self.parse_with(depth)
        while self.peek() == "AND":
            self.take()
            self.parse_with(depth)

    def parse_with(self, depth):
        grouped = self.parse_primary(depth)
        if self.peek() == "WITH":
            if grouped:
                raise ExpressionError("WITH")
            self.take()
            exception = self.take()
            if (
                exception is None
                or exception in OPERATORS
                or not EXCEPTION_ID.fullmatch(exception)
            ):
                raise ExpressionError(str(exception))

    def parse_primary(self, depth):
        start = (
            self.tokens[self.index][1]
            if self.index < len(self.tokens)
            else None
        )
        token = self.take()
        if token == "(":
            if depth >= 100:
                raise ExpressionError("(")
            self.parse_or(depth + 1)
            if self.take() != ")":
                raise ExpressionError(")")
            return True
        if token is None or token in OPERATORS or token in "()+":
            raise ExpressionError(str(token))
        if DOCUMENT_REF.fullmatch(token) or LICENSE_REF.fullmatch(token):
            return False
        if not LICENSE_ID.fullmatch(token):
            raise ExpressionError(token)
        if self.peek() == "+":
            # The + attaches to the identifier: MIT+ is an
            # expression, MIT + is not.
            if self.tokens[self.index][1] != start + len(token):
                raise ExpressionError("+")
            self.take()
        return False


def valid_license_expression(entry):
    try:
        Parser(tokenize(entry)).parse()
    except ExpressionError:
        return False
    return True


def valid_purl(entry):
    if any(char.isspace() for char in entry):
        return False
    if not entry.startswith("pkg:"):
        return False
    rest = entry[4:]
    if "#" in rest:
        rest, subpath = rest.split("#", 1)
        if not subpath or any(
            segment in ("", ".", "..")
            or not PURL_SEGMENT.fullmatch(segment)
            for segment in subpath.split("/")
        ):
            return False
    if "?" in rest:
        rest, qualifiers = rest.split("?", 1)
        if not qualifiers:
            return False
        keys = set()
        for qualifier in qualifiers.split("&"):
            key, separator, value = qualifier.partition("=")
            if (
                not separator
                or not QUALIFIER_KEY.fullmatch(key)
                or not QUALIFIER_VALUE.fullmatch(value)
                or key.lower() in keys
            ):
                return False
            keys.add(key.lower())
    if "/" not in rest:
        return False
    purl_type, path = rest.split("/", 1)
    if not PURL_TYPE.fullmatch(purl_type):
        return False
    if "@" in path:
        name, _, version = path.rpartition("@")
        if "/" not in version:
            if not name or not PURL_VERSION.fullmatch(version):
                return False
            path = name
    return bool(path) and all(
        segment not in ("", ".", "..")
        and PURL_SEGMENT.fullmatch(segment)
        for segment in path.split("/")
    )


def entries(value):
    return [entry.strip() for entry in value.split(",")]


def main():
    allow_licenses = os.environ.get("INPUT_ALLOW_LICENSES", "")
    if allow_licenses:
        for entry in entries(allow_licenses):
            if not entry:
                print(
                    "invalid allow-licenses input: "
                    f"{allow_licenses} (empty entry)",
                    file=sys.stderr,
                )
                return 2
            if not valid_license_expression(entry):
                print(
                    f"invalid allow-licenses entry: {entry}",
                    file=sys.stderr,
                )
                return 2
    allow_dependencies = os.environ.get(
        "INPUT_ALLOW_DEPENDENCIES_LICENSES", ""
    )
    if allow_dependencies:
        for entry in entries(allow_dependencies):
            if not entry:
                print(
                    "invalid allow-dependencies-licenses input: "
                    f"{allow_dependencies} (empty entry)",
                    file=sys.stderr,
                )
                return 2
            if not valid_purl(entry):
                print(
                    "invalid allow-dependencies-licenses entry: "
                    f"{entry} (want a package URL)",
                    file=sys.stderr,
                )
                return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
