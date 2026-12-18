#!/usr/bin/env python3
"""Print the dtolnay/rust-toolchain refs used by workflow files.

The files parse as YAML with PyYAML: the `uses:` value of every
job and every step counts, in flow mapping, quoted-key, folded
scalar, anchored, and job-level shapes alike, in a workflow
`jobs:` mapping and in a composite action `runs:` steps list. A
`uses:` key anywhere else is an input or environment value, not
an action reference, and contributes nothing; a commented-out pin
or a mention in a run script contributes nothing either. The
owner and repository match case-insensitively, as GitHub resolves
them, and a full-SHA ref prints lowercase, so the same SHA in
upper and lower case is one pin.

A file that cannot be read as UTF-8 text, is not valid YAML, is
nested past the parser recursion limit, has a duplicate mapping
key, or has a non-string job or step uses value exits 2 naming
the file: an unreadable workflow file is unchecked, never
skipped. A dtolnay/rust-toolchain uses value with no ref exits 2:
it names the default branch, not a pin. PyYAML missing exits 2.
"""

import re
import sys

try:
    import yaml
except ImportError:
    print(
        "PyYAML is required to parse workflow files: "
        "python3 cannot import yaml",
        file=sys.stderr,
    )
    sys.exit(2)

PIN = re.compile(
    r"dtolnay/rust-toolchain(?:/[^@\s]+)?@(\S+)", re.IGNORECASE
)
REPO = re.compile(r"dtolnay/rust-toolchain(?:/[^@\s]+)?", re.IGNORECASE)
SHA = re.compile(r"[0-9a-fA-F]{40}")


class DuplicateKeyError(yaml.YAMLError):
    pass


class Loader(yaml.SafeLoader):
    pass


def construct_mapping(loader, node, deep=False):
    # Duplicate keys are checked on the written mapping, before
    # merge keys flatten: an explicit key overriding a merged key
    # is valid YAML, a repeated written key is not a pin shape
    # GitHub and PyYAML read the same way.
    keys = set()
    for key_node, _value_node in node.value:
        if key_node.tag == "tag:yaml.org,2002:merge":
            continue
        key = loader.construct_object(key_node, deep=deep)
        try:
            duplicate = key in keys
        except TypeError:
            raise DuplicateKeyError(
                f"unhashable mapping key: {key!r}"
            ) from None
        if duplicate:
            raise DuplicateKeyError(f"duplicate mapping key: {key!r}")
        keys.add(key)
    return yaml.SafeLoader.construct_mapping(loader, node, deep=deep)


Loader.add_constructor(
    yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, construct_mapping
)


class PinError(Exception):
    pass


def record_uses(value, refs):
    if not isinstance(value, str):
        raise PinError(f"uses value is not a string: {value!r}")
    uses = value.strip()
    pin = PIN.fullmatch(uses)
    if pin:
        ref = pin.group(1)
        if SHA.fullmatch(ref):
            ref = ref.lower()
        refs.add(ref)
    elif REPO.fullmatch(uses):
        raise PinError(
            f"dtolnay/rust-toolchain uses value has no ref: {uses}"
        )


def collect_steps(steps, refs):
    if isinstance(steps, list):
        for step in steps:
            if isinstance(step, dict) and "uses" in step:
                record_uses(step["uses"], refs)


def collect(document, refs):
    # Only a job or step uses value names an action. Anchored and
    # merged job and step mappings arrive here already flattened
    # by the parser, so their uses values count in place.
    if not isinstance(document, dict):
        return
    jobs = document.get("jobs")
    if isinstance(jobs, dict):
        for job in jobs.values():
            if isinstance(job, dict):
                if "uses" in job:
                    record_uses(job["uses"], refs)
                collect_steps(job.get("steps"), refs)
    runs = document.get("runs")
    if isinstance(runs, dict):
        collect_steps(runs.get("steps"), refs)


def main(argv):
    refs = set()
    for path in argv[1:]:
        try:
            with open(path, encoding="utf-8") as handle:
                text = handle.read()
        except (OSError, UnicodeDecodeError) as error:
            print(f"cannot read workflow file {path}: {error}",
                  file=sys.stderr)
            return 2
        try:
            documents = list(yaml.load_all(text, Loader=Loader))
        except yaml.YAMLError as error:
            print(f"cannot parse workflow file {path}: {error}",
                  file=sys.stderr)
            return 2
        except RecursionError:
            print(
                f"cannot parse workflow file {path}: "
                "YAML nesting past the parser recursion limit",
                file=sys.stderr,
            )
            return 2
        try:
            for document in documents:
                collect(document, refs)
        except PinError as error:
            print(f"{path}: {error}", file=sys.stderr)
            return 2
    for ref in sorted(refs):
        print(ref)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
