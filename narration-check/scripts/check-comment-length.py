#!/usr/bin/env python3
"""Flag oversized Rust comment blocks in a diff or a tree.

Caps bind together: line width, block lines, and block words, so
widening lines cannot cheat the line cap. Standalone `//` and
`/* */` comments, trailing `//`/`/* */` comments, and
`#[doc = ".."]` text form blocks, merged across blank lines, so
splitting an essay with a blank line, or moving it right of code,
does not reset the cap. Width counts the whole line, code
included. String and raw-string contents are not comments.

Scope is `.rs` files under the top-level `src`, `crates`, and
`tests` directories, outside any `target` directory. Doc
comments (`///`, never `////`) in a width-exempt path skip the
width cap only: clap help text, where wrapping changes the short
help. The line and word caps still bind them.

Usage:
    narration-check/scripts/check-comment-length.py [--base REF]
        [--path PATH]... [--allowlist-file FILE]
        [--max-width N] [--max-lines N] [--max-words N]
        [--width-exempt-path PATH]...
    narration-check/scripts/check-comment-length.py --all [...]
    narration-check/scripts/check-comment-length.py --self-test

--path limits the scan to a repo-relative path, directory, or
fnmatch glob; repeat it for several entries. Without --path every
in-scope path is scanned. An entry matching no tracked,
untracked, or changed path exits 2. --allowlist-file names a
repo-relative file listing exact repo-relative paths to skip,
one per line; blank lines and lines starting with # are ignored.
A missing allowlist file, an absolute or .. entry, or an entry
with a backslash exits 2. An allowlist entry matching no file is
reported on stderr. --width-exempt-path names one exact
repo-relative path; repeat it for several. Caps are positive
integers. The scan runs from the repository root, whatever
directory it starts in.

Without --base, the scan covers origin/main...HEAD plus
uncommitted and untracked changes; an unresolvable origin/main
fails closed, like an unresolvable --base. An all-zero --base
covers the whole tree at HEAD. Diff mode scans the whole
current content of each changed in-scope file: a block cap is a
whole-block property, so added lines alone cannot judge it.
With --all, every tracked in-scope file is scanned. A path that
cannot be read as a regular file (a symlink, an unreadable file)
is reported on stderr and skipped. Invalid UTF-8 scans with
replacement characters. Exit status is 1 when a finding is
reported, 0 when clean, 2 on a usage or git error.
"""

import argparse
import fnmatch
import os
import stat
import subprocess
import sys

DEFAULT_MAX_WIDTH = 100
DEFAULT_MAX_LINES = 40
DEFAULT_MAX_WORDS = 300
SCOPE_DIRS = ("src", "crates", "tests")

ALLOWLIST_PATHS = set()
PATH_FILTERS = []

# Scan states: ("code",), ("str",), ("raw", hashes), or
# ("block", depth), carried across lines so `//` inside a
# multiline or raw string is never read as a comment.
CODE = ("code",)
STR = ("str",)


def comment_words(line):
    text = line.lstrip().lstrip("/").lstrip("!/*")
    return len(text.rstrip("/").rstrip("*").split())


def _hash_run(line, start):
    count = 0
    while start + count < len(line) and line[start + count] == "#":
        count += 1
    return count


def _char_literal_end(line, start):
    """Index just past the char literal opening at start, or None.

    Plain, escaped, hex, and unicode forms consume whole,
    byte char included (it reaches here at the quote), so an
    escaped quote never opens a string that hides the
    comments after it. A lifetime is not a literal and
    returns None.
    """
    size = len(line)
    if start + 1 >= size:
        return None
    if line[start + 1] == "\\":
        index = start + 2
        if index >= size:
            return None
        if line[index] == "u" and line[index + 1:index + 2] == "{":
            close = line.find("}", index + 2)
            if close < 0:
                return None
            index = close + 1
        elif line[index] == "x":
            # Two hex digits follow the x.
            index += 3
        else:
            index += 1
        if index < size and line[index] == "'":
            return index + 1
        return None
    if start + 2 < size and line[start + 2] == "'":
        return start + 3
    return None


def trailing_comment(line, state):
    """The trailing comment on a code line, if any, and new state.

    A line that starts inside a block comment is comment text
    whole. `//` and `/* */` comments both count.
    """
    size = len(line)
    index = 0
    comment_start = 0 if state[0] == "block" else None
    while index < size:
        kind = state[0]
        if kind == "str":
            if line[index] == "\\":
                index += 1
            elif line[index] == '"':
                state = CODE
            index += 1
        elif kind == "raw":
            hashes = state[1]
            if (
                line[index] == '"'
                and all(c == "#" for c in line[index + 1:index + 1 + hashes])
                and index + hashes < size
            ):
                state = CODE
                index += hashes
            index += 1
        elif kind == "block":
            depth = state[1]
            if line[index] == "/" and line[index + 1:index + 2] == "*":
                state = ("block", depth + 1)
                index += 1
            elif line[index] == "*" and line[index + 1:index + 2] == "/":
                state = CODE if depth == 1 else ("block", depth - 1)
                index += 1
            index += 1
        elif line[index] == '"':
            state = STR
            index += 1
        elif line[index] == "r" and (
            line[index + 1:index + 2] == '"'
            or (
                line[index + 1:index + 2] == "#"
                and line[index + 1 + _hash_run(line, index + 1):
                         index + 2 + _hash_run(line, index + 1)] == '"'
            )
        ):
            hashes = _hash_run(line, index + 1)
            state = ("raw", hashes)
            index += hashes + 2
        elif line[index] == "'":
            end = _char_literal_end(line, index)
            index = end if end is not None else index + 1
        elif line[index] == "/" and line[index + 1:index + 2] == "/":
            start = comment_start if comment_start is not None else index
            return line[start:], state
        elif line[index] == "/" and line[index + 1:index + 2] == "*":
            if comment_start is None:
                comment_start = index
            state = ("block", 1)
            index += 2
        else:
            index += 1
    if comment_start is not None:
        return line[comment_start:], state
    return None, state


def _string_end(line, start):
    """Index just past the string literal opening at start.

    A plain string skips escaped quotes; a raw string
    (`r".."`, `r#".."#`) ends at its closing quote and hash
    run. An unterminated literal runs to the end of the line.
    """
    if line[start] == "r":
        hashes = _hash_run(line, start + 1)
        closing = '"' + "#" * hashes
        at = line.find(closing, start + 2 + hashes)
        return len(line) if at < 0 else at + len(closing)
    index = start + 1
    while index < len(line):
        if line[index] == "\\":
            index += 1
        elif line[index] == '"':
            return index + 1
        index += 1
    return len(line)


def _raw_string_at(line, start):
    """True when a raw string literal opens at start."""
    if line[start] != "r":
        return False
    rest = line[start + 1:]
    return rest.startswith('"') or (
        rest.startswith("#")
        and rest[_hash_run(line, start + 1):].startswith('"')
    )


def doc_attribute(line):
    """The text of a doc attribute line, if any.

    `#[doc = ".."]`, `#![doc = ".."]`, raw-string, and
    `cfg_attr` spellings all count. The search continues past
    a `doc` that is only a cfg predicate, part of a quoted
    feature name, or a non-assignment attribute such as
    `doc(hidden)`, until the actual `doc = ".."` assignment;
    string and char literals are skipped whole, so a quoted
    `doc = ".."` inside a predicate is never the assignment
    and an escaped quote in a char literal never opens a
    string that hides it.
    """
    trimmed = line.lstrip()
    if not trimmed.startswith("#[") and not trimmed.startswith("#!["):
        return None
    index = 0
    while index < len(trimmed):
        before_ok = index == 0 or (
            not (trimmed[index - 1].isascii()
                 and trimmed[index - 1].isalnum())
            and trimmed[index - 1] != "_"
        )
        if trimmed[index] == '"':
            index = _string_end(trimmed, index)
            continue
        if trimmed[index] == "'":
            end = _char_literal_end(trimmed, index)
            if end is not None:
                index = end
                continue
        if before_ok and _raw_string_at(trimmed, index):
            index = _string_end(trimmed, index)
            continue
        if not (before_ok and trimmed.startswith("doc", index)):
            index += 1
            continue
        after = trimmed[index + 3] if index + 3 < len(trimmed) else None
        after_ok = after is None or (
            not (after.isascii() and after.isalnum()) and after != "_"
        )
        if not after_ok:
            index += 3
            continue
        rest = trimmed[index + 3:].lstrip()
        if not rest.startswith("=") or rest.startswith("=="):
            index += 3
            continue
        value = rest[1:].lstrip()
        if value and _raw_string_at(value, 0):
            hashes = _hash_run(value, 1)
            return value[2 + hashes:]
        if value.startswith('"'):
            return value[1:]
        index += 3
    return None


def violations(path, text, max_width, max_lines, max_words,
               width_exempt_paths):
    """Findings as (path, line, kind, value, cap) for one file."""
    width_exempt = path in width_exempt_paths
    bad = []

    def check(block):
        if not block:
            return
        start = block[0][0]
        if len(block) > max_lines:
            bad.append((path, start, "lines", len(block), max_lines))
        words = sum(comment_words(entry[2]) for entry in block)
        if words > max_words:
            bad.append((path, start, "words", words, max_words))
        for number, line, _ in block:
            trimmed = line.lstrip()
            exempt = (
                width_exempt
                and trimmed.startswith("///")
                and not trimmed.startswith("////")
            )
            if not exempt and len(line) > max_width:
                bad.append((path, number, "width", len(line), max_width))

    block = []
    scan = CODE
    for index, raw in enumerate(text.split("\n")):
        line = raw[:-1] if raw.endswith("\r") else raw
        trimmed = line.lstrip()
        if scan == CODE and trimmed.startswith("//"):
            block.append((index + 1, line, line))
            continue
        if scan == CODE:
            doc_text = doc_attribute(line)
            if doc_text is not None:
                block.append((index + 1, line, doc_text))
                # Keep string/block state current for what
                # follows the attribute on the same line.
                _, scan = trailing_comment(line, scan)
                continue
        comment, scan = trailing_comment(line, scan)
        if comment is not None:
            block.append((index + 1, line, comment))
        elif not line.strip() and block:
            # Blank lines do not split a block.
            continue
        else:
            check(block)
            block = []
    check(block)
    return bad


def _normalize_entry(entry, source):
    """Repo-relative form of a --path or allowlist entry, or exit 2.

    Empty and "." components drop out, so "./src", "src/", and
    "src//lib.rs" name the same path git reports. An absolute
    entry, a ".." component, and a backslash are invalid: each
    names a path the scan would silently miss.
    """
    value = entry.strip()
    if value in (".", "./"):
        return "."
    if not value or value.startswith("/") or "\\" in value:
        print(f"invalid {source} entry: {entry}", file=sys.stderr)
        raise SystemExit(2)
    parts = [part for part in value.split("/") if part not in ("", ".")]
    if not parts or ".." in parts:
        print(f"invalid {source} entry: {entry}", file=sys.stderr)
        raise SystemExit(2)
    return "/".join(parts)


def _in_scope(path):
    """True when a path matches a --path entry, or none is set."""
    if not PATH_FILTERS:
        return True
    for entry in PATH_FILTERS:
        if entry == "." or path == entry or path.startswith(entry + "/"):
            return True
        if fnmatch.fnmatchcase(path, entry):
            return True
    return False


def load_allowlist(path):
    """Exact skip paths from an allowlist file, or exit 2."""
    try:
        with open(path, encoding="utf-8-sig") as handle:
            lines = handle.read().splitlines()
    except OSError as error:
        print(
            f"allowlist file not read: {path}: {error.strerror or error}",
            file=sys.stderr,
        )
        raise SystemExit(2) from None
    entries = set()
    for line in lines:
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        normalized = _normalize_entry(stripped, "allowlist")
        if normalized == ".":
            print(f"invalid allowlist entry: {stripped}", file=sys.stderr)
            raise SystemExit(2)
        entries.add(normalized)
    return entries


def in_scope_rs(path):
    """True for a `.rs` path under src, crates, or tests."""
    parts = path.split("/")
    return (
        len(parts) > 1
        and parts[0] in SCOPE_DIRS
        and "target" not in parts[:-1]
        and parts[-1].endswith(".rs")
        and path not in ALLOWLIST_PATHS
        and _in_scope(path)
    )


def _read_text(path):
    """File text for a regular file, or None.

    Invalid UTF-8 scans with replacement characters; skipping
    the file would report clean on text never checked.
    """
    try:
        if not stat.S_ISREG(os.lstat(path).st_mode):
            return None
        with open(path, encoding="utf-8", errors="replace") as handle:
            return handle.read()
    except OSError:
        return None


def _git(args):
    result = subprocess.run(
        ["git", *args], capture_output=True, text=True, errors="replace"
    )
    if result.returncode != 0:
        print(result.stderr.strip(), file=sys.stderr)
        raise SystemExit(2)
    return result.stdout


def _ls_files(args):
    """Tracked or untracked paths, NUL-split so quoted names survive."""
    return [path for path in _git(["ls-files", "-z", *args]).split("\0")
            if path]


def _changed_files(args):
    """Changed paths for a diff, NUL-split like _ls_files."""
    return [
        path
        for path in _git(
            ["diff", "--name-only", "-z", "--no-color",
             "--text", "--no-ext-diff", "--no-textconv", *args]
        ).split("\0")
        if path
    ]


def resolvable(ref):
    result = subprocess.run(
        ["git", "rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}"],
        capture_output=True,
        text=True,
    )
    return result.returncode == 0


def collect(base, scan_all):
    """Candidate paths: every tracked path, or the changed set."""
    if scan_all:
        return _ls_files([])
    if base:
        if base.startswith("-"):
            print(f"invalid --base ref: {base}", file=sys.stderr)
            raise SystemExit(2)
        if set(base) == {"0"}:
            # An all-zero base names no prior commit; the scan
            # covers the whole tree at HEAD.
            return _ls_files([])
        if not resolvable(base):
            # Fail closed: scanning a narrower diff than asked
            # for would report clean on commits never checked.
            print(f"--base ref does not resolve: {base}", file=sys.stderr)
            raise SystemExit(2)
        return _changed_files([f"{base}...HEAD"])
    if not resolvable("origin/main"):
        # Fail closed, as --base does: scanning only uncommitted
        # changes would report clean on commits never checked.
        print("origin/main does not resolve", file=sys.stderr)
        raise SystemExit(2)
    changed = _changed_files(["origin/main...HEAD"])
    changed += _changed_files(["HEAD"])
    changed += _ls_files(["--others", "--exclude-standard"])
    return changed


def _validate_scope(changed):
    """Exit 2 on a --path entry matching nothing.

    An allowlist entry matching no tracked, untracked, or
    changed path is reported on stderr.
    """
    if not PATH_FILTERS and not ALLOWLIST_PATHS:
        return
    known = set(_ls_files([]))
    known.update(_ls_files(["--others", "--exclude-standard"]))
    known.update(changed)
    for entry in PATH_FILTERS:
        if entry == ".":
            continue
        matched = any(
            path == entry
            or path.startswith(entry + "/")
            or fnmatch.fnmatchcase(path, entry)
            for path in known
        )
        if not matched:
            print(f"--path entry matches no file: {entry}",
                  file=sys.stderr)
            raise SystemExit(2)
    for entry in sorted(ALLOWLIST_PATHS):
        if entry not in known:
            print(f"allowlist entry matches no file: {entry}",
                  file=sys.stderr)


def _enter_repo_root():
    """Scan from the repository root, whatever the start directory."""
    result = subprocess.run(
        ["git", "rev-parse", "--show-toplevel"],
        capture_output=True,
        text=True,
    )
    if result.returncode != 0 or not result.stdout.strip():
        print("not a git checkout", file=sys.stderr)
        raise SystemExit(2)
    os.chdir(result.stdout.strip())


def self_test():
    failures = []
    flagged = 0
    clean = 0

    def expect(name, path, text, want_bad, caps=None, exempt=("src/cli.rs",)):
        nonlocal flagged, clean
        max_width, max_lines, max_words = caps or (
            DEFAULT_MAX_WIDTH, DEFAULT_MAX_LINES, DEFAULT_MAX_WORDS
        )
        got = bool(violations(path, text, max_width, max_lines,
                              max_words, set(exempt)))
        if want_bad:
            flagged += 1
        else:
            clean += 1
        if got != want_bad:
            failures.append(name)

    path = "src/example.rs"
    wide = "// " + "word " * 30 + "\n"
    expect("wide line passes", path, wide, True)
    expect("long block passes", path, "// short\n" * 41, True)
    expect("wordy block passes", path, ("// " + "word " * 16 + "\n") * 20,
           True)
    expect("split block passes", path,
           "// short\n" * 25 + "\n" + "// short\n" * 25, True)
    expect("block comment passes", path,
           "/*\n" + " short\n" * 41 + "*/\n", True)
    expect("nested block comment passes", path,
           "/* /*\n" + " short\n" * 41 + "*/\n*/\n", True)
    expect("wide trailing comment passes", path,
           "let x = 1; // " + "word " * 30 + "\n", True)
    expect("trailing essay passes", path,
           ("let x = 1; // " + "word " * 10 + "\n") * 41, True)
    expect("wide doc attribute passes", path,
           '#[doc = "' + "word " * 30 + '"]\nfn example() {}\n', True)
    expect("wide trailing block comment passes", path,
           "let x = 1; /* " + "word " * 30 + " */\n", True)
    expect("trailing block essay passes", path,
           "let x = 1; /*\n" + " word\n" * 41 + "*/\n", True)
    expect("quote in block comment disables guard", path,
           'let x = 1; /* " */ let y = 2;\nlet z = 3; // '
           + "word " * 30 + "\n", True)
    expect("wide inner doc attribute passes", path,
           '#![doc = "' + "word " * 30 + '"]\n', True)
    expect("cfg_attr doc predicate passes", path,
           '#[cfg_attr(doc, doc = "' + "word " * 30 + '")]\n'
           'fn example() {}\n', True)
    expect("cfg_attr doc feature passes", path,
           '#[cfg_attr(feature = "doc-tests", doc = "'
           + "word " * 30 + '")]\nfn example() {}\n', True)
    expect("cfg_attr unix predicate passes", path,
           '#[cfg_attr(unix, doc = "' + "word " * 30 + '")]\n'
           'fn example() {}\n', True)
    expect("nested cfg_attr doc predicate passes", path,
           '#[cfg_attr(doc, cfg_attr(unix, doc = "'
           + "word " * 30 + '"))]\nfn example() {}\n', True)
    expect("cfg_attr quoted doc assignment passes", path,
           '#[cfg_attr(feature = "doc = \\"short\\"", doc = "'
           + "word " * 30 + '")]\nfn example() {}\n', True,
           caps=(1000, DEFAULT_MAX_LINES, 10))
    expect("cfg_attr raw doc feature passes", path,
           '#[cfg_attr(feature = r#"doc"#, doc = r#"'
           + "word " * 30 + '"#)]\nfn example() {}\n', True)
    expect("doc hidden attribute flagged", path,
           '#[cfg_attr(doc, doc(hidden))]\nfn example() {}\n',
           False)
    expect("escaped quote char passes", path,
           "let c = '\\\"';\n" + wide, True)
    expect("escaped quote byte char passes", path,
           "let c = b'\\\"';\n" + wide, True)
    expect("escaped quote char trailing passes", path,
           "let c = '\\\"'; " + wide, True)
    expect("escaped single quote char passes", path,
           "let c = '\\'';\n" + wide, True)
    expect("escaped backslash char passes", path,
           "let c = '\\\\';\n" + wide, True)
    expect("escaped newline char passes", path,
           "let c = '\\n';\n" + wide, True)
    expect("hex char passes", path,
           "let c = '\\x22';\n" + wide, True)
    expect("unicode char passes", path,
           "let c = '\\u{22}';\n" + wide, True)
    expect("plain quote char passes", path,
           "let c = '\"';\n" + wide, True)
    expect("lifetime passes", path,
           "fn example<'a>(value: &'a str) {}\n" + wide, True)
    expect("char before doc attribute passes", path,
           "#[my_attr('\\\"', doc = \"" + "word " * 30
           + '\")]\nfn example() {}\n', True)
    expect("escaped quote char flagged", path,
           "let c = '\\\"';\nfn example() {}\n", False)
    expect("url string flagged", path,
           'let u = "https://example.com/a//b";\n', False)
    expect("concise block fails", path,
           "// One invariant, stated once.\nfn example() {}\n", False)
    expect("raw string flagged", path,
           'let s = r#"// not a comment"#;\nfn example() {}\n', False)
    cli = "src/cli.rs"
    expect("cli help width fails", cli, "/// " + "word " * 30 + "\n", False)
    expect("cli plain wide passes", cli, wide, True)
    expect("cli wordy passes", cli, ("/// " + "word " * 16 + "\n") * 20,
           True)
    expect("cli //// exempt", cli, "//// " + "word " * 30 + "\n", True)
    expect("cli //! exempt", cli, "//! " + "word " * 30 + "\n", True)
    expect("nested cli exempt", "crates/example/src/cli.rs",
           "/// " + "word " * 30 + "\n", True)
    expect("custom exempt path ignored", "src/cli_remote.rs",
           "/// " + "word " * 30 + "\n", False,
           exempt=("src/cli.rs", "src/cli_remote.rs"))
    expect("custom width cap ignored", path, "// short words here\n", True,
           caps=(10, DEFAULT_MAX_LINES, DEFAULT_MAX_WORDS))
    expect("custom line cap ignored", path, "// short\n" * 3, True,
           caps=(DEFAULT_MAX_WIDTH, 2, DEFAULT_MAX_WORDS))
    expect("custom word cap ignored", path, "// one two three\n", True,
           caps=(DEFAULT_MAX_WIDTH, DEFAULT_MAX_LINES, 2))
    if failures:
        for failure in failures:
            print(f"self-test: {failure}", file=sys.stderr)
        return 1
    print(f"self-test: {flagged} flagged, {clean} clean, all as expected")
    return 0


def _positive_int(value):
    number = int(value)
    if number <= 0:
        raise argparse.ArgumentTypeError(
            f"cap must be a positive integer: {value}"
        )
    return number


def main(argv=None):
    global ALLOWLIST_PATHS, PATH_FILTERS
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", help="diff base ref; scans BASE...HEAD")
    parser.add_argument(
        "--all",
        action="store_true",
        help="scan every tracked in-scope Rust file",
    )
    parser.add_argument(
        "--path",
        action="append",
        default=[],
        metavar="PATH",
        help="limit the scan to a repo-relative path, directory, or "
        "glob; repeatable",
    )
    parser.add_argument(
        "--allowlist-file",
        metavar="FILE",
        help="file listing exact paths to skip, one per line",
    )
    # Cap defaults stay None until after the --self-test
    # check, so an explicitly named cap is told apart from
    # an absent one and rejected beside --self-test instead
    # of silently ignored.
    parser.add_argument("--max-width", type=_positive_int,
                        help="comment line width cap "
                        f"(default {DEFAULT_MAX_WIDTH})")
    parser.add_argument("--max-lines", type=_positive_int,
                        help="comment block line cap "
                        f"(default {DEFAULT_MAX_LINES})")
    parser.add_argument("--max-words", type=_positive_int,
                        help="comment block word cap "
                        f"(default {DEFAULT_MAX_WORDS})")
    parser.add_argument(
        "--width-exempt-path",
        action="append",
        default=[],
        metavar="PATH",
        help="exact path whose doc comments skip the width cap; "
        "repeatable",
    )
    parser.add_argument("--self-test", action="store_true",
                        help="run sample checks")
    args = parser.parse_args(argv)
    if args.all and args.base:
        parser.error("--all and --base are mutually exclusive")
    if args.self_test and (args.all or args.base or args.path
                           or args.allowlist_file
                           or args.max_width is not None
                           or args.max_lines is not None
                           or args.max_words is not None
                           or args.width_exempt_path):
        parser.error(
            "--self-test scans nothing; combine it with no scan "
            "mode, filter, cap, or width exemption"
        )
    if args.self_test:
        return self_test()
    if args.max_width is None:
        args.max_width = DEFAULT_MAX_WIDTH
    if args.max_lines is None:
        args.max_lines = DEFAULT_MAX_LINES
    if args.max_words is None:
        args.max_words = DEFAULT_MAX_WORDS
    _enter_repo_root()
    PATH_FILTERS = [_normalize_entry(entry, "--path") for entry in args.path]
    if args.allowlist_file:
        allowlist_file = _normalize_entry(
            args.allowlist_file, "--allowlist-file"
        )
        if allowlist_file == ".":
            print(
                f"invalid --allowlist-file entry: {args.allowlist_file}",
                file=sys.stderr,
            )
            raise SystemExit(2)
        ALLOWLIST_PATHS = load_allowlist(allowlist_file)
    exempt = {
        _normalize_entry(entry, "--width-exempt-path")
        for entry in args.width_exempt_path
    }
    if "." in exempt:
        print("invalid --width-exempt-path entry: .", file=sys.stderr)
        raise SystemExit(2)
    candidates = collect(args.base, args.all)
    _validate_scope(candidates)
    findings = []
    for path in sorted(set(candidates)):
        if not in_scope_rs(path):
            continue
        text = _read_text(path)
        if text is None:
            # A deleted changed path has no current content to
            # scan; a present path that is not a regular file
            # is named, never silently clean.
            if os.path.lexists(path):
                print(f"not scanned (symlink or unreadable): {path}",
                      file=sys.stderr)
            continue
        findings.extend(
            violations(path, text, args.max_width, args.max_lines,
                       args.max_words, exempt)
        )
    for path, line_no, kind, value, cap in findings:
        print(f"{path}:{line_no}: comment length ({kind} {value} > {cap})")
    if findings:
        print(
            "Comment blocks stay concise: state the invariant or "
            "why once, in short form.",
            file=sys.stderr,
        )
        return 1
    print("comment length: clean")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
