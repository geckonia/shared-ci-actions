#!/usr/bin/env python3
"""Parser-based guards for workflow and action YAML.

The test suites assert absence and exact counts over the
templates, the composite actions, and this repository's own
workflows: no paths-filtered trigger, no false condition, no
continue-on-error outside one named job, no extra input
default, one value per repeated pin. A grep for the plain
spelling misses the same key quoted, spaced before the colon,
in flow mapping, behind an anchor or merge key, or with a
block-scalar value, so those guards parse with PyYAML and
assert on the mapping GitHub reads. Anchors and merge keys
arrive flattened in place; a duplicate written key, invalid
YAML, or a missing PyYAML exits 2: an unchecked file never
passes. Positive exact-line greps stay in the suites: a
respelling there fails the test instead of evading it, and
version comments are text only a grep can read, counted
against the parser count so a respelled copy still fails.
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


class DuplicateKeyError(yaml.YAMLError):
    pass


class Loader(yaml.SafeLoader):
    pass


def construct_mapping(loader, node, deep=False):
    # Duplicate keys are checked on the written mapping, before
    # merge keys flatten: an explicit key overriding a merged
    # key is valid YAML, a repeated written key is not a shape
    # GitHub and PyYAML read the same way. Keys compare
    # case-insensitively, as the runner resolves them.
    keys = set()
    for key_node, _value_node in node.value:
        if key_node.tag == "tag:yaml.org,2002:merge":
            continue
        if not isinstance(key_node, yaml.ScalarNode):
            raise DuplicateKeyError(
                f"non-scalar mapping key: {key_node!r}"
            )
        if key_node.value.lower() in keys:
            raise DuplicateKeyError(
                f"duplicate mapping key: {key_node.value!r}"
            )
        keys.add(key_node.value.lower())
    loader.flatten_mapping(node)
    mapping = {}
    loader.constructed_objects[node] = mapping
    for key_node, value_node in node.value:
        if isinstance(key_node, yaml.ScalarNode) and \
                key_node.tag == "tag:yaml.org,2002:bool":
            # GitHub reads on/yes/true as the written strings;
            # PyYAML would collapse them to one True key and
            # lose a job or trigger named with another spelling.
            key = key_node.value
        else:
            key = loader.construct_object(key_node, deep=deep)
        mapping[key] = loader.construct_object(
            value_node, deep=deep
        )
    return mapping


Loader.add_constructor(
    yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, construct_mapping
)


class CheckError(Exception):
    pass


def load(path):
    try:
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
    except (OSError, UnicodeDecodeError) as error:
        raise CheckError(f"cannot read {path}: {error}") from None
    try:
        documents = list(yaml.load_all(text, Loader=Loader))
    except yaml.YAMLError as error:
        raise CheckError(f"cannot parse {path}: {error}") from None
    except RecursionError:
        raise CheckError(
            f"cannot parse {path}: YAML nesting past the "
            "parser recursion limit"
        ) from None
    if len(documents) != 1 or not isinstance(documents[0], dict):
        raise CheckError(f"{path}: not one YAML mapping document")
    document = documents[0]
    for section in ("jobs", "runs", "inputs", "env", "with"):
        value = get_ci(document, section)
        if value is not None and not isinstance(value, dict):
            raise CheckError(
                f"{path}: {section} is not a mapping"
            )
    for name, job in mapping(document, "jobs").items():
        if not isinstance(job, dict):
            raise CheckError(f"{path}: job {name} is not a mapping")
        validate_container(path, job)
    validate_container(path, mapping(document, "runs"))
    trigger = get_ci(document, "on")
    if trigger is not None and not isinstance(
        trigger, (str, list, dict)
    ):
        raise CheckError(f"{path}: on is not a trigger shape")
    if isinstance(trigger, list) and not all(
        isinstance(item, str) for item in trigger
    ):
        raise CheckError(f"{path}: on list holds a non-string")
    if isinstance(trigger, dict):
        for name, config in trigger.items():
            if config is not None and not isinstance(
                config, (dict, list)
            ):
                raise CheckError(
                    f"{path}: trigger {name} is not a mapping"
                )
    for name, spec in mapping(document, "inputs").items():
        if not isinstance(spec, dict):
            raise CheckError(
                f"{path}: input {name} is not a mapping"
            )
    if isinstance(trigger, dict):
        call = get_ci(trigger, "workflow_call")
        if call is not None and not isinstance(call, dict):
            raise CheckError(
                f"{path}: workflow_call is not a mapping"
            )
        if isinstance(call, dict):
            for section in ("inputs", "secrets"):
                value = get_ci(call, section)
                if value is not None and \
                        not isinstance(value, dict):
                    raise CheckError(
                        f"{path}: workflow_call {section} "
                        "is not a mapping"
                    )
                for name, spec in (value or {}).items():
                    if not isinstance(spec, dict):
                        raise CheckError(
                            f"{path}: workflow_call "
                            f"{section[:-1]} {name} "
                            "is not a mapping"
                        )
    return document


def validate_container(path, container):
    for section in ("env", "with"):
        value = get_ci(container, section)
        if value is not None and not isinstance(value, dict):
            raise CheckError(
                f"{path}: {section} is not a mapping"
            )
    validate_steps(path, container)


def validate_steps(path, container):
    steps = get_ci(container, "steps")
    if steps is None:
        return
    if not isinstance(steps, list) or not all(
        isinstance(step, dict) for step in steps
    ):
        raise CheckError(f"{path}: steps is not a list of mappings")
    for step in steps:
        for section in ("env", "with"):
            value = get_ci(step, section)
            if value is not None and not isinstance(value, dict):
                raise CheckError(
                    f"{path}: step {section} is not a mapping"
                )


def key_name(key):
    return str(key)


def get_ci(container, key):
    # Workflow and action keys and input names resolve
    # case-insensitively on the runner.
    for name, value in container.items():
        if key_name(name).lower() == key.lower():
            return value
    return None


def has_ci(container, key):
    return any(
        key_name(name).lower() == key.lower() for name in container
    )


def mapping(document, name):
    value = get_ci(document, name)
    return value if isinstance(value, dict) else {}


def call_mapping(document, section):
    trigger = get_ci(document, "on")
    if not isinstance(trigger, dict):
        return {}
    call = get_ci(trigger, "workflow_call")
    if not isinstance(call, dict):
        return {}
    value = get_ci(call, section)
    return value if isinstance(value, dict) else {}


def inputs_of(document):
    # A composite action carries inputs at the top level; a
    # reusable workflow carries them under workflow_call.
    if has_ci(document, "inputs"):
        return mapping(document, "inputs")
    return call_mapping(document, "inputs")


def jobs(document):
    return {
        key_name(name): job
        for name, job in mapping(document, "jobs").items()
        if isinstance(job, dict)
    }


def steps_of(container):
    steps = get_ci(container, "steps")
    if not isinstance(steps, list):
        return []
    return [step for step in steps if isinstance(step, dict)]


def all_steps(document):
    steps = []
    for job in jobs(document).values():
        steps.extend(steps_of(job))
    steps.extend(steps_of(mapping(document, "runs")))
    return steps


def uses_values(document):
    values = []
    for job in jobs(document).values():
        if has_ci(job, "uses"):
            values.append(get_ci(job, "uses"))
    for step in all_steps(document):
        if has_ci(step, "uses"):
            values.append(get_ci(step, "uses"))
    for value in values:
        if not isinstance(value, str):
            raise CheckError(f"uses value is not a string: {value!r}")
    return [value.strip() for value in values]


def stringify(value):
    if value is True:
        return "true"
    if value is False:
        return "false"
    if value is None:
        return ""
    return str(value)


def env_entries(document):
    entries = []
    containers = [document, *jobs(document).values(), *all_steps(document)]
    for container in containers:
        env = get_ci(container, "env")
        if isinstance(env, dict):
            entries.extend(
                (key_name(key), stringify(value))
                for key, value in env.items()
            )
    return entries


def with_entries(document):
    entries = []
    for job in jobs(document).values():
        with_ = get_ci(job, "with")
        if isinstance(with_, dict):
            entries.extend(
                (key_name(key), value) for key, value in with_.items()
            )
    for step in all_steps(document):
        with_ = get_ci(step, "with")
        if isinstance(with_, dict):
            entries.extend(
                (key_name(key), value) for key, value in with_.items()
            )
    return entries


def walk_strings(node):
    if isinstance(node, str):
        yield node
    elif isinstance(node, dict):
        for value in node.values():
            yield from walk_strings(value)
    elif isinstance(node, list):
        for value in node:
            yield from walk_strings(value)


def triggers(document):
    raw = get_ci(document, "on")
    if isinstance(raw, str):
        return {raw: None}
    if isinstance(raw, list):
        return {key_name(item): None for item in raw}
    if isinstance(raw, dict):
        return {key_name(key): value for key, value in raw.items()}
    return {}


def logical_lines(text):
    return text.replace("\\\n", " ").splitlines()


def fail(message):
    print(f"FAIL: {message}", file=sys.stderr)
    return 1


FALSE_IF = re.compile(
    r"(\$\{\{\s*)?"
    r"(false|!\s*\(?\s*(true|1)\s*\)?|-?0+(\.0+)?|null|'')"
    r"(\s*\}\})?",
    re.IGNORECASE,
)


def is_false_condition(value):
    if value is False or value is None:
        return True
    if isinstance(value, (int, float)) and \
            not isinstance(value, bool):
        return value == 0
    if isinstance(value, str):
        text = value.strip()
        if not text:
            return True
        if FALSE_IF.fullmatch(text):
            return True
        inner = text
        if inner.startswith("${{") and inner.endswith("}}"):
            inner = inner[3:-2].strip()
        if inner in ("''", '""', "~"):
            return True
        try:
            return float(inner) == 0
        except ValueError:
            return False
    return False


def main(argv):
    if len(argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    mode, args = argv[1], argv[2:]
    arity = {
        "triggers": 1, "trigger-config": 1, "no-job-key": 3, "no-job": 2,
        "no-uses": 2, "no-job-uses": 3, "uses-count": 2,
        "with-count": 3, "no-with-key": 2, "no-step-with": 4,
        "no-step-uses-key": 4, "template-inputs": 1,
        "action-inputs": 1, "no-other-defaults": 2,
        "no-step-key": 2, "value-count": 2,
        "no-value-contains": 2, "env-count": 3, "jobs": 1,
    }
    if mode in arity and len(args) != arity[mode]:
        print(f"{mode}: want {arity[mode]} arguments",
              file=sys.stderr)
        return 2
    try:
        return run(mode, args)
    except CheckError as error:
        print(error, file=sys.stderr)
        return 2
    except IndexError:
        print(f"{mode}: missing argument", file=sys.stderr)
        return 2


def expand(paths):
    import glob as glob_module
    from pathlib import Path

    expanded = []
    for pattern in paths:
        if pattern.startswith("**/"):
            # pathlib descends hidden directories; glob does
            # not on every supported python3.
            expanded.extend(
                sorted(
                    str(path)
                    for path in Path(".").rglob(pattern[3:])
                    if ".git" not in path.parts
                )
            )
        elif any(char in pattern for char in "*?["):
            expanded.extend(
                sorted(glob_module.glob(pattern, recursive=True))
            )
        else:
            expanded.append(pattern)
    return expanded


def require_files(paths):
    expanded = expand(paths)
    if not expanded:
        raise CheckError("no files matched")
    return expanded


def parse_want(args, allowed):
    want = {}
    for arg in args:
        key, eq, value = arg.partition("=")
        if not eq or key not in allowed or key in want:
            raise CheckError(f"unknown argument: {arg}")
        want[key] = value
    if not want:
        raise CheckError("no assertions named")
    return want


def run(mode, args):
    if mode == "parse":
        # Glob patterns expand here so a .yaml sibling with no
        # match is not a literal missing file.
        paths = expand(args)
        if not paths:
            print("parse: no files matched", file=sys.stderr)
            return 2
        for path in paths:
            load(path)
        return 0

    if mode == "triggers":
        document = load(args[0])
        print(",".join(sorted(triggers(document))))
        return 0

    if mode == "trigger-config":
        # Canonical trigger config, so a suite can pin the
        # exact shape: a branch, tag, or path filter added
        # under a trigger changes the printed config in any
        # YAML spelling.
        def canonical(value):
            if isinstance(value, dict):
                inner = ",".join(
                    f"{key_name(key).lower()}="
                    f"{canonical(item)}"
                    for key, item in sorted(
                        value.items(),
                        key=lambda pair: key_name(pair[0]).lower(),
                    )
                )
                return "{" + inner + "}"
            if isinstance(value, list):
                return "[" + ",".join(
                    canonical(item) for item in value
                ) + "]"
            return stringify(value)

        document = load(args[0])
        print(";".join(
            f"{name.lower()}={canonical(config)}"
            for name, config in sorted(
                triggers(document).items(),
                key=lambda pair: pair[0].lower(),
            )
        ))
        return 0

    if mode == "no-trigger-paths":
        for path in require_files(args):
            for name, config in triggers(load(path)).items():
                if not isinstance(config, dict):
                    continue
                if has_ci(config, "paths") or \
                        has_ci(config, "paths-ignore"):
                    return fail(
                        f"{path}: trigger {name} is paths-filtered"
                    )
                if name.lower() in (
                    "pull_request", "pull_request_target"
                ) and (
                    has_ci(config, "branches")
                    or has_ci(config, "branches-ignore")
                ):
                    return fail(
                        f"{path}: trigger {name} is filtered"
                    )
                # The default activity types plus
                # ready_for_review only: a types list naming
                # anything else, or dropping a default, can
                # skip the run a merge depends on.
                types = get_ci(config, "types")
                if name.lower() in (
                    "pull_request", "pull_request_target"
                ) and has_ci(config, "types") and (
                    not isinstance(types, list)
                    or sorted(str(t).lower() for t in types)
                    != ["opened", "ready_for_review",
                        "reopened", "synchronize"]
                ):
                    return fail(
                        f"{path}: trigger {name} types filtered"
                    )
        return 0

    if mode == "if-exact":
        # if-exact FILE [job:NAME=COND|step:JOB:ID=COND]...:
        # every job and step condition, exactly as listed
        # (multiset). A conditional guard job or step skips
        # exactly where it is needed; literal-false is only
        # the narrowest spelling of that.
        def condition(value):
            text = stringify(value).strip()
            if text.startswith("${{") and text.endswith("}}"):
                text = text[3:-2].strip()
            return " ".join(text.split())

        path, want = args[0], sorted(args[1:])
        document = load(path)
        seen = []
        for name, job in jobs(document).items():
            if has_ci(job, "if"):
                seen.append(
                    f"job:{name.lower()}="
                    f"{condition(get_ci(job, 'if'))}"
                )
            for step in steps_of(job):
                if has_ci(step, "if"):
                    step_id = stringify(get_ci(step, "id"))
                    seen.append(
                        f"step:{name.lower()}:"
                        f"{step_id.lower()}="
                        f"{condition(get_ci(step, 'if'))}"
                    )
        for step in steps_of(mapping(document, "runs")):
            if has_ci(step, "if"):
                step_id = stringify(get_ci(step, "id"))
                seen.append(
                    f"step:runs:{step_id.lower()}="
                    f"{condition(get_ci(step, 'if'))}"
                )
        if sorted(seen) != want:
            return fail(
                f"{path}: conditions are {sorted(seen)}, "
                f"want {want}"
            )
        return 0

    if mode == "needs-exact":
        # needs-exact FILE [JOB=dep,dep]...: job dependencies
        # exactly as listed; an unlisted needs skips the job
        # when the added dependency does not succeed.
        path = args[0]
        want = {}
        for arg in args[1:]:
            job, eq, deps = arg.partition("=")
            if not eq or not job or job.lower() in want:
                print(f"needs-exact: bad entry {arg}",
                      file=sys.stderr)
                return 2
            want[job.lower()] = sorted(
                dep.lower() for dep in deps.split(",") if dep
            )
        document = load(path)
        seen = {}
        for name, job in jobs(document).items():
            if has_ci(job, "needs"):
                raw = get_ci(job, "needs")
                deps = raw if isinstance(raw, list) else [raw]
                seen[name.lower()] = sorted(
                    stringify(dep).lower() for dep in deps
                )
        if seen != want:
            return fail(
                f"{path}: needs are {seen}, want {want}"
            )
        return 0

    if mode == "no-false-if":
        for path in require_files(args):
            document = load(path)
            containers = [
                (f"job {name}", job)
                for name, job in jobs(document).items()
            ]
            containers += [
                ("step", step) for step in all_steps(document)
            ]
            for where, container in containers:
                if has_ci(container, "if") and is_false_condition(
                    get_ci(container, "if")
                ):
                    return fail(
                        f"{path}: {where} carries a false condition"
                    )
        return 0

    if mode == "coe":
        # coe FILE [--allow-job NAME]... [--allow-step JOB:ID]...:
        # continue-on-error exactly on the named jobs and steps,
        # each with a true value, nowhere else. A file with both
        # forms (this repository's own ci.yml: the macos-tests
        # job plus designed-failure fixture steps) enumerates
        # both; an unlisted or missing entry fails.
        allow_jobs = set()
        allow_steps = set()
        files = []
        index = 0
        while index < len(args):
            arg = args[index]
            if arg in ("--allow-job", "--allow-step"):
                if index + 1 >= len(args):
                    print(f"coe: {arg} takes one name",
                          file=sys.stderr)
                    return 2
                value = args[index + 1]
                target = allow_jobs if arg == "--allow-job" \
                    else allow_steps
                if not value or (arg == "--allow-step" and
                        (value.count(":") != 1 or
                         not all(value.split(":")))):
                    print(f"coe: --allow-step wants JOB:ID: {value}",
                          file=sys.stderr)
                    return 2
                if value.lower() in target:
                    print(f"coe: repeated {arg} {value}",
                          file=sys.stderr)
                    return 2
                target.add(value.lower())
                index += 2
            elif arg.startswith("--"):
                print(f"coe: unknown option {arg}", file=sys.stderr)
                return 2
            else:
                files.append(arg)
                index += 1
        files = require_files(files)
        if len(files) > 1:
            if allow_jobs or allow_steps:
                print("coe: allow lists name one file",
                      file=sys.stderr)
                return 2
            for path in files:
                result = run("coe", [path])
                if result:
                    return result
            return 0
        document = load(files[0])
        seen_jobs = set()
        seen_steps = []
        for name, job in jobs(document).items():
            if has_ci(job, "continue-on-error"):
                if get_ci(job, "continue-on-error") is not True:
                    return fail(
                        f"{files[0]}: job {name} "
                        "continue-on-error is not true"
                    )
                seen_jobs.add(name.lower())
            for step in steps_of(job):
                if has_ci(step, "continue-on-error"):
                    if get_ci(step, "continue-on-error") is not True:
                        return fail(
                            f"{files[0]}: a step in job {name} "
                            "continue-on-error is not true"
                        )
                    step_id = stringify(get_ci(step, "id"))
                    seen_steps.append(f"{name}:{step_id}".lower())
        for step in steps_of(mapping(document, "runs")):
            if has_ci(step, "continue-on-error"):
                return fail(
                    f"{files[0]}: a step is continue-on-error"
                )
        if seen_jobs != allow_jobs:
            return fail(
                f"{files[0]}: continue-on-error jobs are "
                f"{sorted(seen_jobs)}, want {sorted(allow_jobs)}"
            )
        # Multiset, not set: a second step reusing an allowed
        # id is a second continue-on-error step, not the
        # enumerated one.
        if sorted(seen_steps) != sorted(allow_steps):
            return fail(
                f"{files[0]}: continue-on-error steps are "
                f"{sorted(seen_steps)}, want {sorted(allow_steps)}"
            )
        return 0

    if mode == "coe-allow-steps":
        path, allowed = args[0], {arg.lower() for arg in args[1:]}
        document = load(path)
        for name, job in jobs(document).items():
            if has_ci(job, "continue-on-error"):
                return fail(f"{path}: job {name} is continue-on-error")
        seen = []
        for step in all_steps(document):
            if has_ci(step, "continue-on-error"):
                if get_ci(step, "continue-on-error") is not True:
                    return fail(
                        f"{path}: a step continue-on-error "
                        "is not true"
                    )
                step_id = stringify(get_ci(step, "id")).lower()
                if step_id not in allowed:
                    return fail(
                        f"{path}: step {step_id} is "
                        "continue-on-error"
                    )
                seen.append(step_id)
        if sorted(seen) != sorted(allowed):
            return fail(
                f"{path}: continue-on-error steps are "
                f"{sorted(seen)}, want {sorted(allowed)}"
            )
        return 0

    if mode == "jobs":
        print(",".join(sorted(jobs(load(args[0])))))
        return 0

    if mode == "template-uses":
        # Every template uses value is the release placeholder
        # or a local path: a mutable third-party pin copied
        # into a consuming repository goes stale silently.
        for path in require_files(args):
            for value in uses_values(load(path)):
                if value.startswith("./"):
                    continue
                if not value.endswith("@<full-commit-sha>"):
                    return fail(
                        f"{path}: uses is not the placeholder: "
                        f"{value}"
                    )
        return 0

    if mode == "no-job-key":
        path, job_name, key = args
        job = jobs(load(path)).get(job_name)
        if job is None:
            return fail(f"{path}: no job {job_name}")
        if has_ci(job, key):
            return fail(f"{path}: job {job_name} carries {key}")
        return 0

    if mode == "no-job":
        path, job_name = args
        if any(
            name.lower() == job_name.lower()
            for name in jobs(load(path))
        ):
            return fail(f"{path}: carries a {job_name} job")
        return 0

    if mode == "no-uses":
        path, needle = args
        if any(
            needle.lower() in value.lower()
            for value in uses_values(load(path))
        ):
            return fail(f"{path}: a uses value names {needle}")
        return 0

    if mode == "no-job-uses":
        path, job_name, needle = args
        job = jobs(load(path)).get(job_name)
        if job is None:
            return fail(f"{path}: no job {job_name}")
        values = [get_ci(job, "uses") or ""]
        values += [
            get_ci(step, "uses") or "" for step in steps_of(job)
        ]
        if any(
            isinstance(value, str)
            and needle.lower() in value.lower()
            for value in values
        ):
            return fail(
                f"{path}: job {job_name} uses {needle}"
            )
        return 0

    if mode == "no-uses-sha":
        for path in require_files(args):
            for value in uses_values(load(path)):
                if re.search(r"@[0-9a-fA-F]{40}$", value):
                    return fail(
                        f"{path}: uses carries a real pin SHA "
                        f"instead of the placeholder: {value}"
                    )
        return 0

    if mode == "uses-count":
        path, exact = args
        print(
            sum(
                1
                for value in uses_values(load(path))
                if value == exact
            )
        )
        return 0

    if mode == "uses-refs":
        prefix, paths = args[0], require_files(args[1:])
        for path in paths:
            for value in uses_values(load(path)):
                head, _at, ref = value.partition("@")
                # Owner/repo resolve case-insensitively, and a
                # copy with no ref or an empty ref is still an
                # occurrence: it prints a marker so counts see
                # it and complete-form counts reject it.
                if head.lower() == prefix.lower() or \
                        head.lower().startswith(prefix.lower() + "/"):
                    print(ref or "<none>")
        return 0

    if mode == "tool-values":
        tool, paths = args[0], require_files(args[1:])
        for path in paths:
            for key, value in with_entries(load(path)):
                if key.lower() != "tool":
                    continue
                if not isinstance(value, str):
                    print("<none>")
                    continue
                head, _at, ref = value.strip().partition("@")
                if head.strip().lower() == tool.lower():
                    print(ref.strip() or "<none>")
        return 0

    if mode == "env-values":
        key, paths = args[0], require_files(args[1:])
        for path in paths:
            for name, value in env_entries(load(path)):
                if name.lower() == key.lower():
                    print(value or "<none>")
        return 0

    if mode == "env-count":
        path, key, value = args
        print(
            sum(
                1
                for name, entry in env_entries(load(path))
                if name.lower() == key.lower() and entry == value
            )
        )
        return 0

    if mode == "with-count":
        path, key, value = args
        print(
            sum(
                1
                for name, entry in with_entries(load(path))
                if name.lower() == key.lower()
                and stringify(entry) == value
            )
        )
        return 0

    if mode == "no-with-key":
        path, key = args
        if any(
            name.lower() == key.lower()
            for name, _ in with_entries(load(path))
        ):
            return fail(f"{path}: a step sets with {key}")
        return 0

    if mode == "no-step-with":
        path, job_name, needle, key = args
        job = jobs(load(path)).get(job_name)
        if job is None:
            return fail(f"{path}: no job {job_name}")
        for step in steps_of(job):
            uses = get_ci(step, "uses") or ""
            if isinstance(uses, str) and \
                    needle.lower() in uses.lower():
                with_ = get_ci(step, "with")
                if isinstance(with_, dict) and has_ci(with_, key):
                    return fail(
                        f"{path}: job {job_name} step sets {key}"
                    )
        return 0

    if mode == "no-step-uses-key":
        path, job_name, needle, key = args
        job = jobs(load(path)).get(job_name)
        if job is None:
            return fail(f"{path}: no job {job_name}")
        for step in steps_of(job):
            uses = get_ci(step, "uses") or ""
            if isinstance(uses, str) and \
                    needle.lower() in uses.lower() \
                    and has_ci(step, key):
                return fail(
                    f"{path}: job {job_name} step carries {key}"
                )
        return 0

    if mode == "no-cache-job":
        if len(args) < 2:
            print("no-cache-job: want file and job names",
                  file=sys.stderr)
            return 2
        path, job_names = args[0], args[1:]
        document = load(path)
        for job_name in job_names:
            job = jobs(document).get(job_name)
            if job is None:
                return fail(f"{path}: no job {job_name}")
            for container in [job, *steps_of(job)]:
                uses = get_ci(container, "uses") or ""
                if isinstance(uses, str) and \
                        "cache" in uses.lower():
                    return fail(
                        f"{path}: job {job_name} sets cache inputs"
                    )
                with_ = get_ci(container, "with")
                if isinstance(with_, dict) and any(
                    "cache" in key_name(key).lower()
                    for key in with_
                ):
                    return fail(
                        f"{path}: job {job_name} sets cache inputs"
                    )
                env = get_ci(container, "env")
                if isinstance(env, dict) and any(
                    "cache" in key_name(key).lower() for key in env
                ):
                    return fail(
                        f"{path}: job {job_name} sets cache inputs"
                    )
        return 0

    if mode == "template-inputs":
        document = load(args[0])
        containers = [
            *jobs(document).values(), *all_steps(document)
        ]
        for container in containers:
            uses = get_ci(container, "uses") or ""
            if not isinstance(uses, str):
                continue
            match = re.match(
                r"geckonia/shared-ci-actions/([^@/]+)(@|$)",
                uses.strip(),
                re.IGNORECASE,
            )
            if not match:
                continue
            with_ = get_ci(container, "with")
            if isinstance(with_, dict):
                for key in with_:
                    print(
                        match.group(1).lower(),
                        key_name(key).lower(),
                    )
        return 0

    if mode == "action-inputs":
        document = load(args[0])
        for key in inputs_of(document):
            print(key_name(key))
        return 0

    if mode in ("input", "secret"):
        # input FILE NAME required=true|false default=VALUE|none
        # secret FILE NAME required=true|false
        path, name = args[0], args[1]
        allowed = {"required", "default"} \
            if mode == "input" else {"required"}
        want = parse_want(args[2:], allowed)
        document = load(path)
        specs = inputs_of(document) if mode == "input" \
            else call_mapping(document, "secrets")
        spec = get_ci(specs, name)
        if not isinstance(spec, dict):
            return fail(f"{path}: no {mode} {name}")
        if "required" in want:
            got = stringify(get_ci(spec, "required"))
            if got != want["required"]:
                return fail(
                    f"{path}: {mode} {name} required is {got}, "
                    f"want {want['required']}"
                )
        if "default" in want:
            if want["default"] == "none":
                if has_ci(spec, "default"):
                    return fail(
                        f"{path}: {mode} {name} carries a default"
                    )
            elif stringify(get_ci(spec, "default")) \
                    != want["default"] \
                    or not has_ci(spec, "default"):
                return fail(
                    f"{path}: {mode} {name} default is "
                    f"{get_ci(spec, 'default')!r}, "
                    f"want {want['default']!r}"
                )
        return 0

    if mode == "no-other-defaults":
        path, allowed = args
        for name, spec in inputs_of(load(path)).items():
            if key_name(name) != allowed and isinstance(spec, dict) \
                    and has_ci(spec, "default"):
                return fail(
                    f"{path}: input {key_name(name)} carries a "
                    "default"
                )
        return 0

    if mode == "step":
        # step FILE ID if=VALUE|none coe=true|none no-key=KEY
        # Every step carrying the id or name must satisfy: a
        # duplicate id is a second step, not a shadow.
        path, step_id = args[0], args[1]
        want = parse_want(args[2:], {"if", "coe", "no-key"})
        document = load(path)
        steps = [
            candidate
            for candidate in all_steps(document)
            if step_id.lower() in (
                stringify(get_ci(candidate, "id")).lower(),
                stringify(get_ci(candidate, "name")).lower(),
            )
        ]
        if not steps:
            return fail(f"{path}: no step id {step_id}")
        for step in steps:
            if "if" in want:
                if want["if"] == "none":
                    if has_ci(step, "if"):
                        return fail(
                            f"{path}: step {step_id} has a condition"
                        )
                elif stringify(get_ci(step, "if")) != want["if"]:
                    return fail(
                        f"{path}: step {step_id} condition is "
                        f"{get_ci(step, 'if')!r}, want {want['if']!r}"
                    )
            if "coe" in want:
                if want["coe"] == "none":
                    if has_ci(step, "continue-on-error"):
                        return fail(
                            f"{path}: step {step_id} is "
                            "continue-on-error"
                        )
                elif stringify(
                    get_ci(step, "continue-on-error")
                ) != want["coe"]:
                    return fail(
                        f"{path}: step {step_id} continue-on-error "
                        f"is {get_ci(step, 'continue-on-error')!r}"
                    )
            if "no-key" in want and has_ci(step, want["no-key"]):
                return fail(
                    f"{path}: step {step_id} carries "
                    f"{want['no-key']}"
                )
        return 0

    if mode == "no-step-key":
        path, key = args
        if any(
            has_ci(step, key) for step in all_steps(load(path))
        ):
            return fail(f"{path}: a step carries {key}")
        return 0

    if mode == "value-count":
        path, needle = args
        print(
            sum(
                value.count(needle)
                for value in walk_strings(load(path))
            )
        )
        return 0

    if mode == "no-value-contains":
        path, needle = args
        # Whitespace and case respellings are the same
        # expression to the runner.
        def normalize(text):
            return "".join(text.split()).lower()

        if any(
            normalize(needle) in normalize(value)
            for value in walk_strings(load(path))
        ):
            return fail(f"{path}: a value contains {needle}")
        return 0

    if mode == "install-lines":
        # apt/apt-get install lines from every string value
        # (run, env, with), continuations joined, options
        # with arguments included: the command is the same
        # however it is spelled or carried into the shell.
        for path in require_files(args):
            for value in walk_strings(load(path)):
                for line in logical_lines(value):
                    if re.search(
                        r"\bapt(-get)?"
                        r"(\s+--?[A-Za-z][\w-]*(=\S+)?"
                        r"(\s+(?!install\b)[^-\s]\S*)?)*"
                        r"\s+install\b",
                        line,
                    ):
                        print(" ".join(line.split()))
        return 0

    if mode == "concurrency":
        # concurrency FILE [JOB] GROUP: the named container
        # (the workflow, or one job) queues behind a pending
        # run in exactly this group instead of replacing it.
        if len(args) not in (2, 3):
            print(
                "concurrency: want FILE [JOB] GROUP",
                file=sys.stderr,
            )
            return 2
        path, group = args[0], args[-1]
        document = load(path)
        container = document
        label = path
        if len(args) == 3:
            job = args[1]
            container = next(
                (
                    spec
                    for name, spec in jobs(document).items()
                    if name.lower() == job.lower()
                ),
                None,
            )
            label = f"{path} job {job}"
            if container is None:
                return fail(f"{label}: no such job")
        concurrency = get_ci(container, "concurrency")
        if not isinstance(concurrency, dict):
            return fail(
                f"{label}: concurrency is not a mapping: "
                f"{concurrency!r}"
            )
        keys = {
            key_name(key).lower() for key in concurrency
        }
        if keys != {"group", "cancel-in-progress", "queue"}:
            return fail(
                f"{label}: concurrency keys are "
                f"{sorted(keys)}, want group, "
                f"cancel-in-progress, and queue"
            )
        if get_ci(concurrency, "group") != group:
            return fail(
                f"{label}: concurrency group is "
                f"{get_ci(concurrency, 'group')!r}, "
                f"want {group!r}"
            )
        if stringify(
            get_ci(concurrency, "cancel-in-progress")
        ).lower() != "false":
            return fail(
                f"{label}: cancel-in-progress is "
                f"{get_ci(concurrency, 'cancel-in-progress')!r}, "
                f"want false"
            )
        if stringify(get_ci(concurrency, "queue")) != "max":
            return fail(
                f"{label}: queue is "
                f"{get_ci(concurrency, 'queue')!r}, want max"
            )
        return 0

    print(f"unknown mode: {mode}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
