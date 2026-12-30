"""Evasion fixtures for the parser-based YAML guards.

Each fixture spells the guarded key or value in a form a
plain-spelling grep misses: quoted, spaced before the colon,
flow mapping, anchored or merged, block scalar. The checker
must reject every one, and accept the plain legitimate shape.
"""

import os
import subprocess
import sys
import tempfile
import unittest

CHECK = os.path.join(
    os.path.dirname(__file__), "..", "check.py"
)


class CheckTest(unittest.TestCase):
    def run_check(self, text, *args, env=None):
        with tempfile.NamedTemporaryFile(
            "w", suffix=".yml", delete=False
        ) as handle:
            handle.write(text)
            path = handle.name
        self.addCleanup(os.unlink, path)
        argv = [sys.executable, CHECK]
        argv += [arg.replace("{file}", path) for arg in args]
        return subprocess.run(
            argv, capture_output=True, text=True, env=env
        )

    def assert_rejected(self, text, *args):
        result = self.run_check(text, *args)
        self.assertEqual(result.returncode, 1, result.stderr)

    def assert_accepted(self, text, *args):
        result = self.run_check(text, *args)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_trigger_paths_every_spelling(self):
        for spelling in (
            "    paths: ['**.md']\n",
            '    "paths": ["**.md"]\n',
            "    'paths-ignore' : ['**.md']\n",
            "    paths : ['**.md']\n",
        ):
            text = "on:\n  pull_request:\n" + spelling
            text += "jobs: {}\n"
            self.assert_rejected(text, "no-trigger-paths", "{file}")
        flow = (
            "on: {pull_request: {paths: ['**.md']}}\njobs: {}\n"
        )
        self.assert_rejected(flow, "no-trigger-paths", "{file}")
        anchored = (
            "x-filter: &filter\n  paths: ['**.md']\n"
            "on:\n  pull_request: *filter\njobs: {}\n"
        )
        self.assert_rejected(anchored, "no-trigger-paths", "{file}")
        merged = (
            "x-filter: &filter\n  paths: ['**.md']\n"
            "on:\n  pull_request:\n    <<: *filter\njobs: {}\n"
        )
        self.assert_rejected(merged, "no-trigger-paths", "{file}")
        self.assert_accepted(
            "on:\n  pull_request:\njobs: {}\n",
            "no-trigger-paths",
            "{file}",
        )
        self.assert_accepted(
            "on:\n  pull_request:\n"
            "    types: [opened, synchronize, reopened,"
            " ready_for_review]\njobs: {}\n",
            "no-trigger-paths",
            "{file}",
        )
        self.assert_accepted(
            "on:\n  pull_request:\n"
            "    types: ['ready_for_review', opened,"
            " synchronize, reopened]\njobs: {}\n",
            "no-trigger-paths",
            "{file}",
        )
        for types in ("[opened]", "[opened, synchronize,"
                      " reopened, labeled]", "", "[]"):
            self.assert_rejected(
                "on:\n  pull_request:\n    types: "
                + types + "\njobs: {}\n",
                "no-trigger-paths",
                "{file}",
            )

    def test_triggers_flow_and_quoted(self):
        result = self.run_check(
            "on: [schedule, workflow_dispatch]\njobs: {}\n",
            "triggers",
            "{file}",
        )
        self.assertEqual(result.stdout.strip(),
                         "schedule,workflow_dispatch")
        result = self.run_check(
            "'on':\n  'schedule':\n  workflow_dispatch:\njobs: {}\n",
            "triggers",
            "{file}",
        )
        self.assertEqual(result.stdout.strip(),
                         "schedule,workflow_dispatch")

    def test_false_if_every_spelling(self):
        shapes = (
            "    if: false\n",
            "    'if': false\n",
            '    "if" : false\n',
            "    if: 'false'\n",
            "    if: >-\n      false\n",
            "    if: |\n      false\n",
            "    if: ${{ false }}\n",
            "    if: >-\n      ${{ false }}\n",
        )
        for shape in shapes:
            text = "jobs:\n  rust-macos:\n" + shape
            text += "    runs-on: macos-latest\n"
            self.assert_rejected(text, "no-false-if", "{file}")
        flow = "jobs: {rust-macos: {if: false}}\n"
        self.assert_rejected(flow, "no-false-if", "{file}")
        step = (
            "jobs:\n  test:\n    steps:\n"
            "      - if: false\n        run: 'true'\n"
        )
        self.assert_rejected(step, "no-false-if", "{file}")
        self.assert_accepted(
            "jobs:\n  test:\n    if: always()\n",
            "no-false-if",
            "{file}",
        )

    def test_coe_only_allowed_job(self):
        allowed = (
            "jobs:\n  rust-macos:\n"
            "    continue-on-error: true\n"
            "    steps:\n      - run: 'true'\n"
        )
        self.assert_accepted(
            allowed, "coe", "{file}", "--allow-job", "rust-macos"
        )
        step_coe = allowed.replace(
            "- run: 'true'",
            "- 'continue-on-error' : true\n        run: 'true'",
        )
        self.assert_rejected(
            step_coe, "coe", "{file}", "--allow-job", "rust-macos"
        )
        other_job = (
            "jobs:\n  test: {continue-on-error: true}\n"
        )
        self.assert_rejected(other_job, "coe", "{file}")
        composite = (
            "runs:\n  using: composite\n  steps:\n"
            "    - shell: bash\n"
            "      \"continue-on-error\": true\n"
            "      run: 'true'\n"
        )
        self.assert_rejected(composite, "coe", "{file}")
        anchored = (
            "x-coe: &coe\n  continue-on-error: true\n"
            "jobs:\n  test:\n    <<: *coe\n"
        )
        self.assert_rejected(anchored, "coe", "{file}")

    def test_coe_allow_job_and_steps_exact(self):
        text = (
            "jobs:\n"
            "  macos-tests:\n"
            "    continue-on-error: true\n"
            "    steps:\n      - run: 'true'\n"
            "  fixtures:\n"
            "    steps:\n"
            "      - id: designed-failure\n"
            "        continue-on-error: true\n"
            "        run: 'false'\n"
        )
        self.assert_accepted(
            text, "coe", "{file}",
            "--allow-job", "macos-tests",
            "--allow-step", "fixtures:designed-failure",
        )
        # An unlisted step, a missing listed step, the same
        # step id under another job, and a non-true value all
        # fail the enumeration.
        self.assert_rejected(
            text, "coe", "{file}", "--allow-job", "macos-tests",
        )
        self.assert_rejected(
            text, "coe", "{file}",
            "--allow-job", "macos-tests",
            "--allow-step", "fixtures:designed-failure",
            "--allow-step", "fixtures:absent",
        )
        self.assert_rejected(
            text.replace("  fixtures:", "  other:"),
            "coe", "{file}",
            "--allow-job", "macos-tests",
            "--allow-step", "fixtures:designed-failure",
        )
        self.assert_rejected(
            text.replace(
                "        continue-on-error: true",
                "        continue-on-error: false",
            ),
            "coe", "{file}",
            "--allow-job", "macos-tests",
            "--allow-step", "fixtures:designed-failure",
        )

    def test_coe_duplicate_step_id_rejected(self):
        # A second step reusing an enumerated id is a second
        # continue-on-error step, in both enumeration modes.
        text = (
            "jobs:\n  fixtures:\n    steps:\n"
            "      - id: flagged\n"
            "        continue-on-error: true\n"
            "        run: 'false'\n"
            "      - id: flagged\n"
            "        continue-on-error: true\n"
            "        run: 'false'\n"
        )
        self.assert_rejected(
            text, "coe", "{file}",
            "--allow-step", "fixtures:flagged",
        )
        composite = (
            "runs:\n  using: composite\n  steps:\n"
            "    - id: validate\n"
            "      continue-on-error: true\n"
            "      shell: bash\n      run: 'false'\n"
            "    - id: validate\n"
            "      continue-on-error: true\n"
            "      shell: bash\n      run: 'false'\n"
        )
        self.assert_rejected(
            composite, "coe-allow-steps", "{file}", "validate",
        )

    def test_trigger_config_exact_every_spelling(self):
        want = "pull_request=;push={branches=[main]}"
        for text in (
            "on:\n  push:\n    branches: [main]\n"
            "  pull_request:\njobs: {}\n",
            "on: {push: {branches: [main]}, pull_request: null}\n"
            "jobs: {}\n",
            "'on':\n  'push':\n    'branches' : ['main']\n"
            "  pull_request:\njobs: {}\n",
        ):
            result = self.run_check(text, "trigger-config", "{file}")
            self.assertEqual(result.stdout.strip(), want)
        for text in (
            "on:\n  push:\n    branches: [release]\n"
            "  pull_request:\njobs: {}\n",
            "on:\n  push:\n    branches-ignore: [main]\n"
            "  pull_request:\njobs: {}\n",
            "on:\n  push:\n    tags: ['v*']\n"
            "  pull_request:\njobs: {}\n",
            "on:\n  push:\n    branches: [main]\n"
            "    tags-ignore: ['v*']\n"
            "  pull_request:\njobs: {}\n",
        ):
            result = self.run_check(text, "trigger-config", "{file}")
            self.assertNotEqual(result.stdout.strip(), want)

    def test_if_and_needs_exact(self):
        text = (
            "jobs:\n"
            "  verdict:\n"
            "    if: always()\n"
            "    needs: [leg, macos]\n"
            "    steps:\n"
            "      - id: outcome\n"
            "        if: ${{ always() }}\n"
            "        run: 'true'\n"
            "  leg:\n    steps:\n      - run: 'true'\n"
        )
        self.assert_accepted(
            text, "if-exact", "{file}",
            "job:verdict=always()",
            "step:verdict:outcome=always()",
        )
        self.assert_accepted(
            text, "needs-exact", "{file}",
            "verdict=leg,macos",
        )
        conditional = text.replace(
            "  leg:\n",
            "  leg:\n    if: github.event_name == 'push'\n",
        )
        self.assert_rejected(
            conditional, "if-exact", "{file}",
            "job:verdict=always()",
            "step:verdict:outcome=always()",
        )
        narrowed = text.replace(
            "if: always()", "if: always() && false", 1,
        )
        self.assert_rejected(
            narrowed, "if-exact", "{file}",
            "job:verdict=always()",
            "step:verdict:outcome=always()",
        )
        self.assert_rejected(
            text.replace("needs: [leg, macos]", "needs: [leg]"),
            "needs-exact", "{file}", "verdict=leg,macos",
        )
        self.assert_rejected(
            text.replace(
                "  leg:\n", "  leg:\n    needs: macos\n",
            ),
            "needs-exact", "{file}", "verdict=leg,macos",
        )

    def test_input_defaults_every_spelling(self):
        text = (
            "inputs:\n"
            "  results: {required: true, 'default' : success}\n"
            "  infra-results: {required: false, default: ''}\n"
        )
        self.assert_rejected(
            text, "input", "{file}", "results",
            "required=true", "default=none",
        )
        self.assert_rejected(
            text, "no-other-defaults", "{file}", "infra-results"
        )
        good = (
            "inputs:\n"
            "  results: {required: true}\n"
            "  infra-results: {required: false, default: ''}\n"
        )
        self.assert_accepted(
            good, "input", "{file}", "results",
            "required=true", "default=none",
        )
        self.assert_accepted(
            good, "input", "{file}", "infra-results",
            "required=false", "default=",
        )
        self.assert_accepted(
            good, "no-other-defaults", "{file}", "infra-results"
        )

    def test_workflow_call_input_and_secret(self):
        text = (
            "on:\n  workflow_call:\n"
            "    inputs:\n"
            "      enable-scan: {required: false, "
            "type: boolean, default: true}\n"
            "    secrets:\n"
            "      automation-token: {required: true}\n"
            "jobs: {}\n"
        )
        self.assert_accepted(
            text, "input", "{file}", "enable-scan",
            "required=false", "default=true",
        )
        self.assert_rejected(
            text, "input", "{file}", "enable-scan",
            "required=false", "default=false",
        )
        self.assert_accepted(
            text, "secret", "{file}", "automation-token",
            "required=true",
        )
        self.assert_rejected(
            text, "secret", "{file}", "automation-token",
            "required=false",
        )
        self.assert_rejected(
            text, "secret", "{file}", "other-token",
            "required=true",
        )
        malformed = (
            "on:\n  workflow_call:\n"
            "    inputs: {enable-scan: true}\n"
            "jobs: {}\n"
        )
        result = self.run_check(
            malformed, "input", "{file}", "enable-scan",
            "required=false",
        )
        self.assertEqual(result.returncode, 2, result.stderr)

    def test_concurrency_queue_every_spelling(self):
        good = (
            "concurrency:\n"
            "  group: weekly\n"
            "  cancel-in-progress: false\n"
            "  queue: max\n"
            "jobs:\n"
            "  refresh:\n"
            "    concurrency: {group: branch-x, "
            "'cancel-in-progress' : false, queue: max}\n"
            "    steps: []\n"
        )
        self.assert_accepted(
            good, "concurrency", "{file}", "weekly"
        )
        self.assert_accepted(
            good, "concurrency", "{file}", "refresh",
            "branch-x",
        )
        anchored = (
            "x-queue: &queue\n"
            "  cancel-in-progress: false\n"
            "  queue: max\n"
            "concurrency:\n"
            "  <<: *queue\n"
            "  group: weekly\n"
            "jobs: {}\n"
        )
        self.assert_accepted(
            anchored, "concurrency", "{file}", "weekly"
        )
        for bad in (
            # queue dropped: a newer run replaces a pending one.
            good.replace("  queue: max\n", ""),
            good.replace(
                "cancel-in-progress: false",
                "cancel-in-progress: true",
            ),
            good.replace("group: weekly", "group: other"),
            good.replace(
                "  queue: max\n",
                "  queue: max\n  extra: true\n",
            ),
            "concurrency: weekly\njobs: {}\n",
            "jobs: {}\n",
        ):
            self.assert_rejected(
                bad, "concurrency", "{file}", "weekly"
            )
        self.assert_rejected(
            good, "concurrency", "{file}", "missing", "weekly"
        )
        self.assert_rejected(
            good.replace(", queue: max}", "}"),
            "concurrency", "{file}", "refresh", "branch-x",
        )

    def test_with_key_and_counts(self):
        text = (
            "jobs:\n  scan:\n    steps:\n"
            "      - uses: geckonia/shared-ci-actions/codeql@x\n"
            "        with: {language: rust, 'upload' : 'false',"
            " queries: security-and-quality}\n"
            "      - uses: geckonia/shared-ci-actions/codeql@x\n"
            "        with:\n"
            "          queries: security-and-quality\n"
        )
        self.assert_rejected(text, "no-with-key", "{file}", "upload")
        result = self.run_check(
            text, "with-count", "{file}", "queries",
            "security-and-quality",
        )
        self.assertEqual(result.stdout.strip(), "2")
        result = self.run_check(
            text, "template-inputs", "{file}"
        )
        self.assertIn("codeql upload", result.stdout)

    def test_uses_refs_quoted_and_flow(self):
        text = (
            "jobs:\n  test:\n    steps:\n"
            "      - {'uses': 'crate-ci/typos@v1'}\n"
            "      - \"uses\" : crate-ci/typos@"
            + "a" * 40
            + "\n"
        )
        result = self.run_check(
            text, "uses-refs", "crate-ci/typos", "{file}"
        )
        self.assertEqual(
            result.stdout.splitlines(), ["v1", "a" * 40]
        )
        self.assert_rejected(text, "no-uses-sha", "{file}")

    def test_tool_and_env_values_quoted(self):
        text = (
            "runs:\n  using: composite\n  steps:\n"
            "    - uses: taiki-e/install-action@x\n"
            "      with: {'tool': 'cargo-audit@1.0'}\n"
            "      env: {'ACTIONLINT_VERSION': '1.2.3'}\n"
        )
        result = self.run_check(
            text, "tool-values", "cargo-audit", "{file}"
        )
        self.assertEqual(result.stdout.strip(), "1.0")
        result = self.run_check(
            text, "env-values", "ACTIONLINT_VERSION", "{file}"
        )
        self.assertEqual(result.stdout.strip(), "1.2.3")
        result = self.run_check(
            text, "env-count", "{file}",
            "ACTIONLINT_VERSION", "1.2.3",
        )
        self.assertEqual(result.stdout.strip(), "1")

    def test_duplicate_key_rejected(self):
        text = (
            "jobs:\n  test:\n    if: always()\n"
            "    'if': false\n"
        )
        result = self.run_check(text, "parse", "{file}")
        self.assertEqual(result.returncode, 2, result.stderr)

    def test_missing_pyyaml_fails_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            with open(os.path.join(tmp, "yaml.py"), "w") as handle:
                handle.write("raise ImportError('no yaml')\n")
            env = dict(os.environ, PYTHONPATH=tmp)
            result = self.run_check(
                "jobs: {}\n", "parse", "{file}", env=env
            )
        self.assertEqual(result.returncode, 2, result.stderr)

    def test_no_job_key_and_cache(self):
        text = (
            "jobs:\n  changes:\n    'needs' : [lint]\n"
            "    steps:\n"
            "      - uses: geckonia/shared-ci-actions/rust-checks@x\n"
            "        with: {'cache-save-if-main': 'true'}\n"
        )
        self.assert_rejected(
            text, "no-job-key", "{file}", "changes", "needs"
        )
        self.assert_rejected(
            text, "no-cache-job", "{file}", "changes"
        )
        self.assert_rejected(
            text, "no-step-with", "{file}", "changes",
            "rust-checks@", "cache-save-if-main",
        )

    def test_case_variant_and_refless_copies_count(self):
        text = (
            "jobs:\n  test:\n    steps:\n"
            "      - uses: Crate-CI/Typos@v1\n"
            "      - uses: crate-ci/typos\n"
            "      - uses: crate-ci/typos@\n"
            "      - uses: taiki-e/install-action@x\n"
            "        with: {Tool: sccache}\n"
            "      - shell: bash\n"
            "        env: {'ACTIONLINT_VERSION': ''}\n"
            "        run: 'true'\n"
        )
        result = self.run_check(
            text, "uses-refs", "crate-ci/typos", "{file}"
        )
        self.assertEqual(
            result.stdout.splitlines(), ["v1", "<none>", "<none>"]
        )
        result = self.run_check(
            text, "tool-values", "sccache", "{file}"
        )
        self.assertEqual(result.stdout.splitlines(), ["<none>"])
        result = self.run_check(
            text, "env-values", "ACTIONLINT_VERSION", "{file}"
        )
        self.assertEqual(result.stdout.splitlines(), ["<none>"])

    def test_case_variant_absence_guards(self):
        text = (
            "jobs:\n  scan:\n    steps:\n"
            "      - uses: Geckonia/Shared-CI-Actions/gate@v3\n"
            "        with: {Upload: 'false'}\n"
        )
        self.assert_rejected(
            text, "no-uses", "{file}", "shared-ci-actions/gate@"
        )
        self.assert_rejected(text, "no-with-key", "{file}", "upload")
        result = self.run_check(
            text, "template-inputs", "{file}"
        )
        self.assertIn("gate upload", result.stdout)

    def test_duplicate_on_quoted_and_plain(self):
        text = (
            "on:\n  pull_request: {paths: ['**.md']}\n"
            "'on': [push]\njobs: {}\n"
        )
        result = self.run_check(
            text, "no-trigger-paths", "{file}"
        )
        self.assertEqual(result.returncode, 2, result.stderr)

    def test_duplicate_step_id_all_checked(self):
        text = (
            "runs:\n  using: composite\n  steps:\n"
            "    - id: validate\n      run: 'true'\n"
            "    - id: validate\n      if: false\n"
            "      run: 'true'\n"
        )
        self.assert_rejected(
            text, "step", "{file}", "validate", "if=none"
        )

    def test_install_lines_spellings(self):
        text = (
            "runs:\n  using: composite\n  steps:\n"
            "    - shell: bash\n"
            "      env: {INSTALL: 'apt-get install -y gcc'}\n"
            "      run: |\n"
            "        sudo apt install -y gcc\n"
            "        sudo apt-get \\\n"
            "          install -y -qq lld\n"
        )
        result = self.run_check(text, "install-lines", "{file}")
        lines = result.stdout.splitlines()
        self.assertEqual(len(lines), 3, lines)
        self.assertIn("sudo apt-get install -y -qq lld", lines)

    def test_case_variant_duplicate_key(self):
        text = (
            "jobs:\n  test:\n    if: always()\n"
            "    IF: false\n"
        )
        result = self.run_check(text, "parse", "{file}")
        self.assertEqual(result.returncode, 2, result.stderr)

    def test_bool_named_jobs_both_kept(self):
        text = (
            "jobs:\n  on:\n    continue-on-error: true\n"
            "  true:\n    runs-on: ubuntu-latest\n"
        )
        self.assert_rejected(text, "coe", "{file}")
        text = "on: [pull_request_target]\ntrue: [push]\njobs: {}\n"
        result = self.run_check(text, "triggers", "{file}")
        self.assertEqual(result.stdout.strip(), "pull_request_target")

    def test_install_options_before_install(self):
        text = (
            "runs:\n  using: composite\n  steps:\n"
            "    - shell: bash\n      run: |\n"
            "        sudo apt-get -y install gcc\n"
            "        sudo apt --yes install gcc\n"
        )
        result = self.run_check(text, "install-lines", "{file}")
        self.assertEqual(len(result.stdout.splitlines()), 2)

    def test_job_level_with_and_no_ref_template_input(self):
        text = (
            "jobs:\n  scan:\n"
            "    uses: geckonia/shared-ci-actions/gate\n"
            "    with: {upload: 'false', bogus: x}\n"
        )
        self.assert_rejected(text, "no-with-key", "{file}", "upload")
        result = self.run_check(text, "template-inputs", "{file}")
        self.assertIn("gate bogus", result.stdout)

    def test_false_expressions(self):
        for expr in ("${{ !true }}", "${{ 0 }}", "${{ null }}"):
            text = (
                "jobs:\n  test:\n    steps:\n"
                f"      - if: {expr}\n        run: 'true'\n"
            )
            self.assert_rejected(text, "no-false-if", "{file}")

    def test_install_option_arguments_and_with_carrier(self):
        text = (
            "runs:\n  using: composite\n  steps:\n"
            "    - shell: bash\n"
            "      with: {script: 'apt-get install -y gcc'}\n"
            "      run: |\n"
            "        sudo apt-get -t bookworm-backports install gcc\n"
            "        sudo apt-get -o Dpkg::Options::=x install gcc\n"
        )
        result = self.run_check(text, "install-lines", "{file}")
        self.assertEqual(len(result.stdout.splitlines()), 3)


if __name__ == "__main__":
    unittest.main()
