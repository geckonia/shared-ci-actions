#!/usr/bin/env python3
"""Read rust-version from a Cargo manifest.

The value comes from package.rust-version or
workspace.package.rust-version. A package value of
{ workspace = true } resolves to the workspace value, in the same
manifest or in the workspace root manifest above it. Both values
present in one manifest and different is an error: one version is
the source of truth. The shape is validated because the manifest
is pull-request-controlled and later steps use the value as a
toolchain name and write it to the step output and environment
files, where a newline in the value would inject extra entries.
"""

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


def inherited_version(manifest):
    """Resolve { workspace = true } from the workspace root above."""
    directory = Path(manifest).resolve().parent.parent
    while True:
        candidate = directory / "Cargo.toml"
        if candidate.is_file():
            data = load_manifest(candidate)
            if "workspace" in data:
                version = workspace_version(data, candidate)
                if version is None:
                    raise ManifestError(
                        "package rust-version inherits from the "
                        f"workspace, but {candidate} defines no "
                        "workspace.package.rust-version"
                    )
                return version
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
    if isinstance(package, dict):
        # The value is the boolean true; 1 and 1.0 compare equal
        # to True in Python and are not the Cargo shape.
        if set(package) == {"workspace"} and package["workspace"] is True:
            if workspace is not None:
                return workspace
            return inherited_version(manifest)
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
