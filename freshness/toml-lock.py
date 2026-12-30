#!/usr/bin/env python3
"""Check or align own-crate requirements against Cargo.lock.

A plain X.Y.Z requirement (optional ^ or = prefix) on a Geckonia
own crate in any Cargo.toml under the project directory must name
the single version of that crate in Cargo.lock: cargo update moves
the lockfile alone, so the requirement floor otherwise stays
behind the locked version. Every other requirement shape on an
own crate fails closed, as do a missing Cargo.lock or manifest,
malformed TOML, and a missing or repeated own-crate lock entry.
Requirements on other crates are not judged here.

check reports each divergence and exits non-zero. rewrite aligns
each diverged requirement to the lock version in place, by
bounded textual replacement of the version inside the string
form, an inline table version, or a dependency table version
line; a shape outside those forms (a multiline inline table
included) fails closed. [patch] requirements are not judged and
symlinked directories are not descended. check reads a symlinked
manifest through the link; rewrite refuses a symlinked or
hardlinked manifest instead of replacing the link. Every
replacement is staged before any manifest is renamed, so a
validation or staging failure writes nothing; a rename failure
names the manifests already replaced.

alignment-diff OLD NEW MANIFEST... verifies that each named
Cargo.toml change from OLD to NEW is exactly the rewrite output
for the Cargo.lock in NEW, and nothing else.

python3.11+ with tomllib is required.
"""

import os
import re
import stat
import sys
import tempfile
from pathlib import Path

try:
    import tomllib
except ModuleNotFoundError:
    print("python3.11+ with tomllib is required", file=sys.stderr)
    sys.exit(2)

OWN_CRATES = frozenset(
    {
        "geectl",
        "opensuse-spec-model",
        "opensuse-source-validator",
        "rpmcrab",
        "rpmcrab-core",
        "bugwarden",
        "bugwarden-core",
        "freshcrab",
        "freshcrab-api",
        "freshcrab-ui",
        "buildcrab",
        "buildcrab-core",
        "buildcrab-backends",
        "ruprogress-mcp",
        "redmine-client",
    }
)

DEPENDENCY_TABLES = ("dependencies", "dev-dependencies", "build-dependencies")

_COMPONENT = r"(?:0|[1-9][0-9]*)"
PLAIN_REQUIREMENT = re.compile(
    r"\A(\s*[\^=]?\s*)("
    + _COMPONENT
    + r"\."
    + _COMPONENT
    + r"\."
    + _COMPONENT
    + r")(\s*)\Z"
)
PLAIN_VERSION = re.compile(
    r"\A" + _COMPONENT + r"\." + _COMPONENT + r"\." + _COMPONENT + r"\Z"
)
BARE_KEY = re.compile(r"\A[A-Za-z0-9_-]+\Z")
HEADER = re.compile(r"\A\s*(\[\[?)\s*(.+?)\s*(\]\]?)\s*(?:#.*)?\Z")
STRING_VALUE = re.compile(r"""\A(["'])((?:(?!\1).)*)\1(.*)\Z""")
INLINE_VERSION = re.compile(
    r"""(?<![A-Za-z0-9_-])(?:version|"version"|'version')"""
    r"""\s*=\s*(["'])((?:(?!\1).)*)\1"""
)


def report(errors):
    for message in errors:
        if os.environ.get("GITHUB_ACTIONS"):
            # The message can carry manifest-controlled text, so
            # the workflow-command escapes keep it one annotation.
            escaped = (
                message.replace("%", "%25")
                .replace("\r", "%0D")
                .replace("\n", "%0A")
            )
            print("::error::" + escaped, file=sys.stderr)
        else:
            print(message, file=sys.stderr)
    return 2


class Entry:
    def __init__(self, manifest, relative, section, key, crate, requirement):
        self.manifest = manifest
        self.relative = relative
        self.section = section
        self.key = key
        self.crate = crate
        self.requirement = requirement
        self.lock_version = None

    def label(self):
        return f"{self.relative}: {'.'.join(self.section)}.{self.key}"


def load_toml(path, relative, errors):
    try:
        with open(path, "rb") as handle:
            return tomllib.load(handle)
    except FileNotFoundError:
        errors.append(f"{relative} is missing")
    except (OSError, UnicodeDecodeError) as error:
        errors.append(f"{relative} cannot be read: {error}")
    except tomllib.TOMLDecodeError as error:
        errors.append(f"{relative} is not valid TOML: {error}")
    return None


def lock_versions(root, errors):
    """Own-crate name to its Cargo.lock versions, in lock order."""
    try:
        info = os.stat(root / "Cargo.lock")
    except FileNotFoundError:
        info = None
    except OSError as error:
        errors.append(f"Cargo.lock cannot be read: {error}")
        return {}
    if info is not None and not stat.S_ISREG(info.st_mode):
        errors.append("Cargo.lock is not a regular file")
        return {}
    data = load_toml(root / "Cargo.lock", "Cargo.lock", errors)
    versions = {}
    if data is None:
        return versions
    packages = data.get("package")
    if not isinstance(packages, list):
        errors.append("Cargo.lock holds no [[package]] entries")
        return versions
    for package in packages:
        if (
            not isinstance(package, dict)
            or not isinstance(package.get("name"), str)
            or not isinstance(package.get("version"), str)
        ):
            errors.append(
                f"Cargo.lock holds a malformed [[package]] entry: "
                f"{package!r}"
            )
            continue
        if package["name"] in OWN_CRATES:
            versions.setdefault(package["name"], []).append(
                package["version"]
            )
    return versions


def manifest_paths(root, errors):
    paths = []
    root_seen = False

    def walk_error(error):
        errors.append(f"{error.filename} cannot be read: {error}")

    for directory, subdirectories, files in os.walk(
        root, onerror=walk_error
    ):
        subdirectories[:] = sorted(
            name
            for name in subdirectories
            if name not in ("target", ".git")
        )
        if "Cargo.toml" in subdirectories:
            # A directory or a link to one named Cargo.toml is not
            # a manifest to skip or descend into.
            subdirectories.remove("Cargo.toml")
            relative = (Path(directory) / "Cargo.toml").relative_to(
                root
            ).as_posix()
            root_seen = root_seen or relative == "Cargo.toml"
            errors.append(f"{relative} is not a regular file")
        if "Cargo.toml" in files:
            path = Path(directory) / "Cargo.toml"
            relative = path.relative_to(root).as_posix()
            root_seen = root_seen or relative == "Cargo.toml"
            try:
                info = os.stat(path)
            except OSError as error:
                errors.append(f"{relative} cannot be read: {error}")
                continue
            if not stat.S_ISREG(info.st_mode):
                errors.append(f"{relative} is not a regular file")
                continue
            paths.append(path)
    paths.sort(key=lambda path: path.relative_to(root).as_posix())
    if not root_seen:
        errors.append(f"no Cargo.toml in {root}")
    return paths


def dependency_sections(data, relative, errors):
    """(section path, dependency table) pairs in a fixed order."""
    sections = []

    def add(section, table):
        if table is None:
            return
        if not isinstance(table, dict):
            errors.append(
                f"{relative}: {'.'.join(section)} is not a table: "
                f"{table!r}"
            )
            return
        sections.append((section, table))

    workspace = data.get("workspace")
    if workspace is not None and not isinstance(workspace, dict):
        errors.append(
            f"{relative}: workspace is not a table: {workspace!r}"
        )
    elif isinstance(workspace, dict):
        add(("workspace", "dependencies"), workspace.get("dependencies"))
    for name in DEPENDENCY_TABLES:
        add((name,), data.get(name))
    target = data.get("target")
    if target is not None and not isinstance(target, dict):
        errors.append(f"{relative}: target is not a table: {target!r}")
    elif isinstance(target, dict):
        for cfg in sorted(target):
            table = target[cfg]
            if not isinstance(table, dict):
                errors.append(
                    f"{relative}: target.{cfg} is not a table: {table!r}"
                )
                continue
            for name in DEPENDENCY_TABLES:
                add(("target", cfg, name), table.get(name))
    return sections


def collect(root, errors):
    """Own-crate requirement entries and inherited own-crate sites."""
    entries = []
    inherited = []
    workspace_keys = set()
    for manifest in manifest_paths(root, errors):
        relative = manifest.relative_to(root).as_posix()
        data = load_toml(manifest, relative, errors)
        if data is None:
            continue
        for section, table in dependency_sections(data, relative, errors):
            if section == ("workspace", "dependencies"):
                workspace_keys.update(table)
            for key, value in table.items():
                collect_entry(
                    manifest,
                    relative,
                    section,
                    key,
                    value,
                    entries,
                    inherited,
                    errors,
                )
    for relative, section, key in inherited:
        if key not in workspace_keys:
            errors.append(
                f"{relative}: {'.'.join(section)}.{key} inherits "
                f"from workspace.dependencies, which defines no "
                f"{key} entry"
            )
    return entries


def collect_entry(
    manifest, relative, section, key, value, entries, inherited, errors
):
    label = f"{relative}: {'.'.join(section)}.{key}"
    if isinstance(value, str):
        if key in OWN_CRATES:
            entries.append(
                Entry(manifest, relative, section, key, key, value)
            )
        return
    if not isinstance(value, dict):
        if key in OWN_CRATES:
            errors.append(
                f"{label} is not a version string or table: {value!r}"
            )
        return
    package = value.get("package")
    if package is not None and (not isinstance(package, str) or not package):
        # A malformed package name can hide an own crate behind
        # the dependency key, so the entry is not skipped.
        errors.append(f"{label} holds a malformed package name: {package!r}")
        return
    crate = package or key
    workspace = value.get("workspace")
    if workspace is True:
        if "version" in value:
            errors.append(
                f"{label} names a version beside workspace = true"
            )
        elif key in OWN_CRATES:
            # The workspace.dependencies entry carries the
            # requirement and is judged at its definition.
            inherited.append((relative, section, key))
        return
    if workspace is not None and not isinstance(workspace, bool):
        if crate in OWN_CRATES:
            errors.append(
                f"{label} holds a malformed workspace value: "
                f"{workspace!r}"
            )
        return
    if crate not in OWN_CRATES:
        return
    if "version" not in value:
        if "path" in value and not isinstance(value["path"], str):
            errors.append(
                f"{label} ({crate}) path is not a string: "
                f"{value['path']!r}"
            )
        elif "path" not in value:
            errors.append(
                f"{label} ({crate}) names no version requirement"
            )
        # A path-only own-crate dependency names no floor to align.
        return
    requirement = value["version"]
    if not isinstance(requirement, str):
        errors.append(
            f"{label} ({crate}) version is not a string: "
            f"{requirement!r}"
        )
        return
    entries.append(
        Entry(manifest, relative, section, key, crate, requirement)
    )


def judge(entries, versions, errors):
    """Split entries into aligned and diverged; errors fail closed."""
    diverged = []
    for entry in entries:
        match = PLAIN_REQUIREMENT.match(entry.requirement)
        if match is None:
            errors.append(
                f"{entry.label()} ({entry.crate}) requirement "
                f"{entry.requirement!r} is not a plain X.Y.Z "
                f"requirement"
            )
            continue
        locked = versions.get(entry.crate, [])
        if not locked:
            errors.append(
                f"{entry.label()} ({entry.crate}) has no "
                f"Cargo.lock entry"
            )
            continue
        if len(locked) > 1:
            errors.append(
                f"{entry.label()} ({entry.crate}) has "
                f"{len(locked)} Cargo.lock entries: "
                f"{', '.join(locked)}"
            )
            continue
        entry.lock_version = locked[0]
        if PLAIN_VERSION.match(entry.lock_version) is None:
            errors.append(
                f"{entry.label()} ({entry.crate}) Cargo.lock "
                f"version {entry.lock_version!r} is not a plain "
                f"X.Y.Z version"
            )
            continue
        if match.group(2) != entry.lock_version:
            diverged.append(entry)
    return diverged


def split_key_path(text):
    """Dotted TOML key components, or None outside the bounded shape."""
    parts = []
    current = []
    quote = None
    index = 0
    while index < len(text):
        char = text[index]
        if quote == '"':
            current.append(char)
            if char == "\\" and index + 1 < len(text):
                current.append(text[index + 1])
                index += 1
            elif char == '"':
                quote = None
        elif quote == "'":
            current.append(char)
            if char == "'":
                quote = None
        elif char in "\"'":
            quote = char
            current.append(char)
        elif char == ".":
            parts.append("".join(current))
            current = []
        else:
            current.append(char)
        index += 1
    if quote is not None:
        return None
    parts.append("".join(current))
    keys = []
    for part in parts:
        part = part.strip()
        if BARE_KEY.match(part):
            keys.append(part)
        elif len(part) >= 2 and part[0] == part[-1] and part[0] in "\"'":
            inner = part[1:-1]
            if part[0] == '"':
                inner = inner.replace('\\"', '"').replace("\\\\", "\\")
            keys.append(inner)
        else:
            return None
    return keys


def aligned_requirement(entry):
    match = PLAIN_REQUIREMENT.match(entry.requirement)
    return match.group(1) + entry.lock_version + match.group(3)


def string_replacement(line, equals, value, entry):
    match = STRING_VALUE.match(value)
    if match is None or match.group(2) != entry.requirement:
        return None
    trailing = match.group(3)
    if trailing.strip() and not trailing.strip().startswith("#"):
        return None
    quote = match.group(1)
    return (
        line[: equals + 1]
        + line[equals + 1 : len(line) - len(line[equals + 1 :].lstrip())]
        + quote
        + aligned_requirement(entry)
        + quote
        + trailing
    )


def inline_replacement(line, equals, value, entry):
    if not value.startswith("{"):
        return None
    closing = value.rfind("}")
    if closing < 0:
        return None
    trailing = value[closing + 1 :]
    if trailing.strip() and not trailing.strip().startswith("#"):
        return None
    matches = list(INLINE_VERSION.finditer(value[: closing + 1]))
    if len(matches) != 1 or matches[0].group(2) != entry.requirement:
        return None
    match = matches[0]
    new_value = (
        value[: match.start(2)]
        + aligned_requirement(entry)
        + value[match.end(2) :]
    )
    return (
        line[: equals + 1]
        + line[equals + 1 : len(line) - len(line[equals + 1 :].lstrip())]
        + new_value
    )


def replacements(entry, lines):
    """Candidate (line index, new line) pairs for one diverged entry."""
    found = []
    section = ()
    for index, raw_line in enumerate(lines):
        line = raw_line.rstrip("\r\n")
        ending = raw_line[len(line) :]
        header = HEADER.match(line)
        if header is not None and (header.group(1) == "[") == (
            header.group(3) == "]"
        ):
            keys = split_key_path(header.group(2))
            section = tuple(keys) if keys is not None else None
            continue
        if section is None:
            continue
        equals = assignment_equals(line)
        if equals is None:
            continue
        keys = split_key_path(line[:equals])
        if keys is None:
            continue
        full = section + tuple(keys)
        value = line[equals + 1 :].strip()
        new_line = None
        if full == entry.section + (entry.key,):
            new_line = string_replacement(
                line, equals, value, entry
            ) or inline_replacement(line, equals, value, entry)
        elif full == entry.section + (entry.key, "version"):
            new_line = string_replacement(line, equals, value, entry)
        if new_line is not None:
            found.append((index, new_line + ending))
    return found


def assignment_equals(line):
    """Index of the assignment =, outside quoted key components."""
    quote = None
    index = 0
    while index < len(line):
        char = line[index]
        if quote == '"':
            if char == "\\":
                index += 1
            elif char == '"':
                quote = None
        elif quote == "'":
            if char == "'":
                quote = None
        elif char in "\"'":
            quote = char
        elif char == "#":
            return None
        elif char == "=":
            return index
        index += 1
    return None


def verify_rewrite(entry, text):
    """The rewritten manifest parses and the entry names the lock."""
    try:
        data = tomllib.loads(text)
    except tomllib.TOMLDecodeError:
        return False
    table = data
    for component in entry.section:
        if not isinstance(table, dict):
            return False
        table = table.get(component)
    if not isinstance(table, dict):
        return False
    value = table.get(entry.key)
    if isinstance(value, str):
        requirement = value
    elif isinstance(value, dict):
        requirement = value.get("version")
    else:
        return False
    if not isinstance(requirement, str):
        return False
    match = PLAIN_REQUIREMENT.match(requirement)
    return match is not None and match.group(2) == entry.lock_version


def rewrite(diverged, errors):
    by_manifest = {}
    for entry in diverged:
        by_manifest.setdefault(entry.manifest, []).append(entry)
    new_texts = {}
    for manifest, manifest_entries in by_manifest.items():
        relative = manifest_entries[0].relative
        try:
            info = os.lstat(manifest)
        except OSError as error:
            errors.append(f"{relative} cannot be read: {error}")
            continue
        if stat.S_ISLNK(info.st_mode):
            errors.append(
                f"{relative} is a symlink; refusing to rewrite it, "
                f"align it by hand"
            )
            continue
        if not stat.S_ISREG(info.st_mode):
            errors.append(f"{relative} is not a regular file")
            continue
        if info.st_nlink > 1:
            errors.append(
                f"{relative} is a hard link; refusing to rewrite "
                f"it, align it by hand"
            )
            continue
        try:
            with open(manifest, encoding="utf-8", newline="") as handle:
                text = handle.read()
        except (OSError, UnicodeDecodeError) as error:
            errors.append(f"{relative} cannot be read: {error}")
            continue
        lines = text.splitlines(keepends=True)
        claimed = {}
        for entry in manifest_entries:
            found = replacements(entry, lines)
            if len(found) != 1:
                errors.append(
                    f"{entry.label()} ({entry.crate}) requirement "
                    f"{entry.requirement!r} is not in a rewritable "
                    f"shape; align it to {entry.lock_version} by hand"
                )
                continue
            index, new_line = found[0]
            if index in claimed:
                errors.append(
                    f"{entry.label()} ({entry.crate}) shares a "
                    f"rewritten line with another entry; align it "
                    f"to {entry.lock_version} by hand"
                )
                continue
            claimed[index] = new_line
        if errors:
            continue
        for index, new_line in claimed.items():
            lines[index] = new_line
        new_text = "".join(lines)
        for entry in manifest_entries:
            if not verify_rewrite(entry, new_text):
                errors.append(
                    f"{entry.label()} ({entry.crate}) rewrite does "
                    f"not parse back to {entry.lock_version}; "
                    f"align it by hand"
                )
        new_texts[manifest] = new_text
    if errors:
        return None
    return new_texts


def write_texts(new_texts, errors):
    """Stage every replacement, then rename each into place.

    A staging failure writes nothing. A rename failure can leave
    earlier manifests replaced; the error names them.
    """
    staged = []

    def discard(pairs):
        for _manifest, temporary in pairs:
            try:
                os.unlink(temporary)
            except OSError:
                pass

    manifest = None
    try:
        for manifest, text in new_texts.items():
            info = os.lstat(manifest)
            if not stat.S_ISREG(info.st_mode) or info.st_nlink > 1:
                raise OSError(
                    "not a regular file with a single link"
                )
            handle, temporary = tempfile.mkstemp(
                dir=manifest.parent, prefix=".Cargo.toml."
            )
            staged.append((manifest, temporary))
            with os.fdopen(
                handle, "w", encoding="utf-8", newline=""
            ) as out:
                out.write(text)
            os.chmod(temporary, stat.S_IMODE(info.st_mode))
    except OSError as error:
        errors.append(f"{manifest} cannot be written: {error}")
        discard(staged)
        return False
    replaced = []
    for index, (manifest, temporary) in enumerate(staged):
        try:
            os.replace(temporary, manifest)
        except OSError as error:
            message = f"{manifest} cannot be written: {error}"
            if replaced:
                message += "; already replaced: " + ", ".join(
                    str(path) for path in replaced
                )
            errors.append(message)
            discard(staged[index:])
            return False
        replaced.append(manifest)
    return True


def alignment_diff(old_root, new_root, relatives, errors):
    """Each named manifest change is the rewrite output only."""
    versions = lock_versions(new_root, errors)
    if errors:
        return False
    seen = set()
    for relative in relatives:
        parts = Path(relative).parts
        if (
            relative in seen
            or Path(relative).is_absolute()
            or not parts
            or parts[-1] != "Cargo.toml"
            or any(part in ("", ".", "..", "target", ".git")
                   for part in parts)
        ):
            errors.append(
                f"{relative}: change is not own-crate requirement "
                f"alignment only"
            )
            continue
        seen.add(relative)
        error_count = len(errors)
        old_manifest = old_root / relative
        new_manifest = new_root / relative
        try:
            with open(
                old_manifest, encoding="utf-8", newline=""
            ) as handle:
                old_text = handle.read()
            with open(
                new_manifest, encoding="utf-8", newline=""
            ) as handle:
                new_text = handle.read()
        except (OSError, UnicodeDecodeError) as error:
            errors.append(f"{relative} cannot be read: {error}")
            continue
        try:
            data = tomllib.loads(old_text)
        except tomllib.TOMLDecodeError as error:
            errors.append(f"{relative} is not valid TOML: {error}")
            continue
        entries = []
        inherited = []
        for section, table in dependency_sections(
            data, relative, errors
        ):
            for key, value in table.items():
                collect_entry(
                    old_manifest,
                    relative,
                    section,
                    key,
                    value,
                    entries,
                    inherited,
                    errors,
                )
        diverged = judge(entries, versions, errors)
        if len(errors) != error_count:
            continue
        expected = old_text
        if diverged:
            new_texts = rewrite(diverged, errors)
            if new_texts is None:
                continue
            expected = new_texts[old_manifest]
        if new_text != expected:
            errors.append(
                f"{relative}: change is not own-crate requirement "
                f"alignment only"
            )
    return not errors


def main(argv):
    if len(argv) >= 2 and argv[1] == "alignment-diff":
        if len(argv) < 5:
            return report(
                [
                    "usage: toml-lock.py alignment-diff "
                    "OLD NEW MANIFEST..."
                ]
            )
        old_root = Path(argv[2])
        new_root = Path(argv[3])
        for root in (old_root, new_root):
            if not root.is_dir():
                return report([f"{root} is not a directory"])
        errors = []
        if not alignment_diff(old_root, new_root, argv[4:], errors):
            return report(errors)
        print(
            "Cargo.toml changes are own-crate alignment only "
            f"({len(argv) - 4} checked)"
        )
        return 0
    if len(argv) not in (2, 3) or argv[1] not in ("check", "rewrite"):
        return report(["usage: toml-lock.py check|rewrite [directory]"])
    mode = argv[1]
    root = Path(argv[2]) if len(argv) == 3 else Path(".")
    if not root.is_dir():
        return report([f"{root} is not a directory"])
    errors = []
    versions = lock_versions(root, errors)
    entries = collect(root, errors)
    diverged = judge(entries, versions, errors)
    if mode == "check":
        for entry in diverged:
            errors.append(
                f"{entry.label()} requires {entry.crate} "
                f"{entry.requirement}, Cargo.lock has "
                f"{entry.lock_version}"
            )
        if errors:
            return report(errors)
        print(
            f"own-crate requirements match Cargo.lock "
            f"({len(entries)} checked)"
        )
        return 0
    if errors:
        return report(errors)
    if not diverged:
        print(
            f"own-crate requirements match Cargo.lock "
            f"({len(entries)} checked)"
        )
        return 0
    new_texts = rewrite(diverged, errors)
    if new_texts is None or not write_texts(new_texts, errors):
        return report(errors)
    for entry in diverged:
        print(
            f"{entry.label()}: {entry.crate} "
            f"{entry.requirement} -> {aligned_requirement(entry)}"
        )
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
