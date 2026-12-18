#!/usr/bin/env python3
"""Read rust-version from a Cargo manifest.

The value comes from package.rust-version or
workspace.package.rust-version. A package value of
{ workspace = true } resolves to the workspace value. Both values
present and different is an error: one version is the source of
truth. The shape is validated because the manifest is
pull-request-controlled and later steps use the value as a
toolchain name.
"""

import os
import re
import sys
import tomllib

VERSION = re.compile(r"^[0-9]+\.[0-9]+(\.[0-9]+)?$")


def fail(message):
    # A workflow annotation puts the failure on the run summary.
    prefix = "::error::" if os.environ.get("GITHUB_ACTIONS") else ""
    print(prefix + message, file=sys.stderr)
    return 2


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
        with open(manifest, "rb") as handle:
            data = tomllib.load(handle)
    except FileNotFoundError:
        return fail(f"manifest not found: {manifest}")
    except tomllib.TOMLDecodeError as error:
        return fail(f"manifest is not valid TOML: {manifest}: {error}")

    package = data.get("package", {}).get("rust-version")
    workspace = (
        data.get("workspace", {}).get("package", {}).get("rust-version")
    )
    if isinstance(package, dict):
        if package.get("workspace") is True:
            package = None
        else:
            return fail(f"invalid rust-version in {manifest}: {package!r}")
    for label, value in (("package", package), ("workspace", workspace)):
        if value is not None and not isinstance(value, str):
            return fail(
                f"invalid {label} rust-version in {manifest}: {value!r}"
            )
    if package and workspace and package != workspace:
        return fail(
            f"rust-version differs in {manifest}: "
            f"package {package}, workspace {workspace}"
        )
    version = package or workspace
    if not version:
        return fail(f"rust-version not found in {manifest}")
    if not VERSION.match(version):
        return fail(f"invalid rust-version: {version}")

    print(version)
    output = os.environ.get("GITHUB_OUTPUT")
    if output:
        with open(output, "a", encoding="utf-8") as handle:
            handle.write(f"value={version}\n")
    if export == "true":
        env_file = os.environ.get("GITHUB_ENV")
        if env_file:
            with open(env_file, "a", encoding="utf-8") as handle:
                handle.write(f"RUSTUP_TOOLCHAIN={version}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
