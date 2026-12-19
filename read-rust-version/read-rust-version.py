#!/usr/bin/env python3
"""Read rust-version from a Cargo manifest.

The value comes from package.rust-version or
workspace.package.rust-version. A package value of
{ workspace = true } resolves to the workspace value, following
Cargo workspace discovery: the same manifest when it holds a
[workspace] table, the package.workspace root when the package
names one, or an ancestor workspace root that lists the package
as a member, by members entry or by a path dependency inside
the workspace root. Exclude entries are literal paths, not
globs: an entry naming the package or a parent of it excludes
it, and a glob-shaped entry excludes nothing. An ancestor
workspace that does not list
the package is not its workspace, an excluded package keeps
searching above it, and a ** in a members or exclude pattern
is the error Cargo reports, not a recursive glob. Both values
present in one manifest and different is an error: one version is
the source of truth. The shape is validated because the manifest
is pull-request-controlled and later steps use the value as a
toolchain name and write it to the step output and environment
files, where a newline in the value would inject extra entries.
"""

import fnmatch
import glob
import os
import re
import sys
import tomllib
from pathlib import Path

# X.Y[.Z] with no leading zeros; fullmatch, so a trailing newline
# in the value is part of the value and fails.
VERSION = re.compile(
    r"(0|[1-9][0-9]{0,3})\.(0|[1-9][0-9]{0,3})"
    r"(\.(0|[1-9][0-9]{0,3}))?"
)


def fail(message):
    # A workflow annotation puts the failure on the run summary.
    # The message can carry manifest-controlled text, so the
    # workflow-command escapes keep it one annotation.
    if os.environ.get("GITHUB_ACTIONS"):
        escaped = (
            message.replace("%", "%25")
            .replace("\r", "%0D")
            .replace("\n", "%0A")
        )
        print("::error::" + escaped, file=sys.stderr)
    else:
        print(message, file=sys.stderr)
    return 2


class ManifestError(Exception):
    pass


def load_manifest(path):
    try:
        with open(path, "rb") as handle:
            return tomllib.load(handle)
    except FileNotFoundError:
        raise ManifestError(f"manifest not found: {path}") from None
    except (OSError, UnicodeDecodeError) as error:
        raise ManifestError(
            f"manifest cannot be read: {path}: {error}"
        ) from None
    except tomllib.TOMLDecodeError as error:
        raise ManifestError(
            f"manifest is not valid TOML: {path}: {error}"
        ) from None


def table(data, key, path):
    value = data.get(key, {})
    if not isinstance(value, dict):
        raise ManifestError(f"invalid [{key}] table in {path}: {value!r}")
    return value


def checked_version(label, value, path):
    if value is None:
        return None
    if not isinstance(value, str) or value == "":
        raise ManifestError(
            f"invalid {label} rust-version in {path}: {value!r}"
        )
    return value


def workspace_version(data, path):
    workspace = table(data, "workspace", path)
    package = table(workspace, "package", path)
    return checked_version(
        "workspace", package.get("rust-version"), path
    )


def string_list(workspace, key, path):
    value = workspace.get(key)
    if value is None:
        return []
    if not isinstance(value, list) or not all(
        isinstance(entry, str) for entry in value
    ):
        raise ManifestError(
            f"invalid workspace.{key} in {path}: {value!r}"
        )
    return value


def normalize_pattern(pattern):
    pattern = pattern.replace(os.sep, "/").rstrip("/")
    while pattern.startswith("./"):
        pattern = pattern[2:]
    return pattern


def pattern_matches(pattern, relative):
    """Match a members glob against a relative path.

    A * component matches within one path component, as in Cargo
    members globs. A ** in a pattern is rejected before
    matching: Cargo errors on it instead of matching across
    components.
    """
    pattern_parts = normalize_pattern(pattern).split("/")
    relative_parts = relative.split("/")
    if len(pattern_parts) != len(relative_parts):
        return False
    return all(
        fnmatch.fnmatchcase(part, pattern_part)
        for pattern_part, part in zip(pattern_parts, relative_parts)
    )


def checked_patterns(workspace, key, path):
    patterns = string_list(workspace, key, path)
    for pattern in patterns:
        if "**" in pattern:
            raise ManifestError(
                f"invalid workspace.{key} in {path}: {pattern!r} "
                "(Cargo does not accept ** in a pattern)"
            )
    return patterns


def dependency_tables(data):
    for key in ("dependencies", "dev-dependencies", "build-dependencies"):
        value = data.get(key)
        if isinstance(value, dict):
            yield value
    target = data.get("target")
    if isinstance(target, dict):
        for table_value in target.values():
            if isinstance(table_value, dict):
                for key in (
                    "dependencies",
                    "dev-dependencies",
                    "build-dependencies",
                ):
                    value = table_value.get(key)
                    if isinstance(value, dict):
                        yield value


def path_dependency_dirs(directory, data, root_dir, root_data):
    workspace = root_data.get("workspace")
    workspace_deps = (
        workspace.get("dependencies")
        if isinstance(workspace, dict)
        else None
    )
    for dependencies in dependency_tables(data):
        for name, value in dependencies.items():
            if not isinstance(value, dict):
                continue
            base = directory
            if value.get("workspace") is True and isinstance(
                workspace_deps, dict
            ):
                value = workspace_deps.get(name)
                if not isinstance(value, dict):
                    continue
                # A workspace dependency path is root-relative.
                base = root_dir
            path = value.get("path")
            if isinstance(path, str) and path:
                yield (base / path).resolve()


def inside_root(root_dir, directory):
    relative = os.path.relpath(directory, root_dir)
    return relative == "." or not relative.startswith(
        ".." + os.sep
    )


def path_dependency_member(root_dir, root_data, members, member_dir):
    """A path dependency of a workspace member is a member.

    Only inside the workspace root: Cargo does not make a path
    dependency outside the root a member of the workspace.
    """
    if not inside_root(root_dir, member_dir):
        return False
    queue = []
    if "package" in root_data:
        queue.append((root_dir, root_data))
    for pattern in members:
        for match in glob.glob(str(root_dir / pattern)):
            candidate = Path(match)
            if candidate.is_dir():
                queue.append((candidate.resolve(), None))
    visited = set()
    while queue:
        directory, data = queue.pop()
        if directory in visited:
            continue
        visited.add(directory)
        if data is None:
            manifest = directory / "Cargo.toml"
            if not manifest.is_file():
                continue
            try:
                data = load_manifest(manifest)
            except ManifestError:
                continue
        for dependency_dir in path_dependency_dirs(
            directory, data, root_dir, root_data
        ):
            if not inside_root(root_dir, dependency_dir):
                continue
            if dependency_dir == member_dir:
                return True
            if dependency_dir not in visited:
                queue.append((dependency_dir, None))
    return False


def member_status(root_dir, root_data, member_dir):
    """member, excluded, or unrelated, as Cargo discovery reads it."""
    root_manifest = root_dir / "Cargo.toml"
    workspace = table(root_data, "workspace", root_manifest)
    members = checked_patterns(workspace, "members", root_manifest)
    exclude = checked_patterns(workspace, "exclude", root_manifest)
    relative = os.path.relpath(member_dir, root_dir).replace(os.sep, "/")
    if relative == ".":
        return "member"
    # An explicit members entry wins over exclude; exclude wins
    # over a glob members entry and over path-dependency
    # membership, and an excluded package keeps searching above.
    for pattern in members:
        if not any(char in pattern for char in "*?[") and (
            normalize_pattern(pattern) == relative
        ):
            return "member"
    # An exclude entry naming the package or a parent of it
    # excludes the package: the glob under it expands to
    # nothing. Entries are literal paths, not globs, so a
    # glob-shaped entry matches no prefix.
    prefixes = {
        "/".join(relative.split("/")[:index])
        for index in range(1, len(relative.split("/")) + 1)
    }
    excluded = any(
        normalize_pattern(entry) in prefixes for entry in exclude
    )
    if excluded:
        return "excluded"
    if any(pattern_matches(pattern, relative) for pattern in members):
        return "member"
    if path_dependency_member(root_dir, root_data, members, member_dir):
        return "member"
    return "unrelated"


def root_version(root_dir, root_data):
    candidate = root_dir / "Cargo.toml"
    version = workspace_version(root_data, candidate)
    if version is None:
        raise ManifestError(
            "package rust-version inherits from the workspace, "
            f"but {candidate} defines no "
            "workspace.package.rust-version"
        )
    return version


def inherited_version(manifest, data, package_table):
    """Resolve { workspace = true } by Cargo workspace discovery."""
    member_dir = Path(manifest).resolve().parent
    explicit = package_table.get("workspace")
    if explicit is not None:
        root_dir = (member_dir / explicit).resolve()
        candidate = root_dir / "Cargo.toml"
        if not candidate.is_file():
            raise ManifestError(
                "package rust-version inherits from the workspace, "
                f"but package.workspace names no manifest: {candidate}"
            )
        root_data = load_manifest(candidate)
        if "workspace" not in root_data:
            raise ManifestError(
                "package rust-version inherits from the workspace, "
                f"but {candidate} holds no [workspace] table"
            )
        if member_status(root_dir, root_data, member_dir) != "member":
            raise ManifestError(
                "package rust-version inherits from the workspace, "
                f"but {manifest} is not a member of the workspace "
                f"at {candidate}"
            )
        return root_version(root_dir, root_data)
    if "workspace" in data:
        return root_version(member_dir, data)
    directory = member_dir.parent
    while True:
        candidate = directory / "Cargo.toml"
        if candidate.is_file():
            root_data = load_manifest(candidate)
            if "workspace" in root_data:
                status = member_status(directory, root_data, member_dir)
                if status == "member":
                    return root_version(directory, root_data)
                if status == "unrelated":
                    raise ManifestError(
                        "package rust-version inherits from the "
                        f"workspace, but {manifest} is not a member "
                        f"of the workspace at {candidate}"
                    )
        if directory.parent == directory:
            raise ManifestError(
                "package rust-version inherits from the workspace, "
                f"but no workspace root manifest sits above {manifest}"
            )
        directory = directory.parent


def read_version(manifest):
    data = load_manifest(manifest)
    package_table = table(data, "package", manifest)
    package = package_table.get("rust-version")
    workspace = workspace_version(data, manifest)
    explicit = package_table.get("workspace")
    if explicit is not None and (
        not isinstance(explicit, str) or explicit == ""
    ):
        raise ManifestError(
            f"invalid package.workspace in {manifest}: {explicit!r}"
        )
    if explicit is not None and "workspace" in data:
        raise ManifestError(
            f"both package.workspace and [workspace] in {manifest}"
        )
    if isinstance(package, dict):
        # The value is the boolean true; 1 and 1.0 compare equal
        # to True in Python and are not the Cargo shape.
        if set(package) == {"workspace"} and package["workspace"] is True:
            return inherited_version(manifest, data, package_table)
        raise ManifestError(
            f"invalid rust-version in {manifest}: {package!r}"
        )
    package = checked_version("package", package, manifest)
    if package and workspace and package != workspace:
        raise ManifestError(
            f"rust-version differs in {manifest}: "
            f"package {package}, workspace {workspace}"
        )
    version = package or workspace
    if not version:
        raise ManifestError(f"rust-version not found in {manifest}")
    return version


def main():
    manifest = os.environ.get("INPUT_MANIFEST", "Cargo.toml")
    export = os.environ.get("INPUT_EXPORT_RUSTUP_TOOLCHAIN", "true")
    if export not in ("true", "false"):
        return fail(
            f"invalid export-rustup-toolchain input: {export} "
            "(want true or false)"
        )
    if not manifest:
        return fail("manifest input is empty")
    try:
        version = read_version(manifest)
    except ManifestError as error:
        return fail(str(error))
    if not VERSION.fullmatch(version):
        return fail(f"invalid rust-version: {version}")

    print(version)
    try:
        output = os.environ.get("GITHUB_OUTPUT")
        if output:
            with open(output, "a", encoding="utf-8") as handle:
                handle.write(f"value={version}\n")
        if export == "true":
            env_file = os.environ.get("GITHUB_ENV")
            if env_file:
                with open(env_file, "a", encoding="utf-8") as handle:
                    handle.write(f"RUSTUP_TOOLCHAIN={version}\n")
    except OSError as error:
        return fail(f"cannot write step output: {error}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
