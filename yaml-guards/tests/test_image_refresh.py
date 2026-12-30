"""Fixtures for the image-refresh rebuild decision.

The decision block and the facts jq program are extracted
from the workflow itself, so the fixtures judge the shipped
logic rather than a copy.
"""

import json
import os
import pathlib
import re
import subprocess
import unittest

WORKFLOW = (
    pathlib.Path(__file__).resolve().parents[2]
    / ".github"
    / "workflows"
    / "image-refresh.yml"
)


def decision_source():
    text = WORKFLOW.read_text()
    marker = text.index("# refresh-decision")
    match = re.search(r"python3 - <<'PY'\n(.*?)\n          PY\n", text[marker:], re.S)
    assert match, "refresh-decision block not found"
    return "\n".join(
        line[10:] if line.startswith(" " * 10) else line
        for line in match.group(1).splitlines()
    )


def facts_program():
    text = WORKFLOW.read_text()
    match = re.search(r"facts\(\) \{.*?jq -r '(\".*?\")' \\\n", text, re.S)
    assert match, "facts jq program not found"
    return match.group(1)


BASE_ENV = {
    "PUBLISHED": "base@sha256:aaa",
    "RESOLVED": "base@sha256:aaa",
    "EXPECTED": "2",
    "CHILDREN": "2",
    "WANT_PLATFORMS": "linux/amd64,linux/arm64",
    "VPLATFORMS": "linux/amd64,linux/arm64",
    "VATTEST": "2",
    "ATTEST_OK": "true",
    "LATEST": "true",
    "LATEST_LABELS": "base@sha256:aaa",
    "LDIGEST": "sha256:img",
    "VDIGEST": "sha256:img",
}


def decide(**overrides):
    env = {**os.environ, **BASE_ENV, **overrides}
    result = subprocess.run(
        ["python3", "-c", decision_source()],
        env=env,
        capture_output=True,
        text=True,
        check=True,
    )
    return result.stdout.strip()


class DecisionTest(unittest.TestCase):
    def test_exact_index_match_is_noop(self):
        self.assertEqual(decide(), "false")

    def test_missing_embedded_attestation_descriptors_rebuilds(self):
        # Repair: matching label/platforms/attestation, but the
        # index carries no embedded provenance descriptors.
        self.assertEqual(decide(VATTEST="0"), "true")

    def test_single_platform_exact_match_is_noop(self):
        self.assertEqual(
            decide(
                EXPECTED="1",
                CHILDREN="1",
                WANT_PLATFORMS="linux/amd64",
                VPLATFORMS="single:linux/amd64",
                VATTEST="0",
            ),
            "false",
        )

    def test_single_platform_against_two_entry_matrix_rebuilds(self):
        self.assertEqual(decide(VPLATFORMS="single:linux/amd64", VATTEST="0"), "true")

    def test_single_platform_mismatch_rebuilds(self):
        self.assertEqual(
            decide(
                EXPECTED="1",
                CHILDREN="1",
                WANT_PLATFORMS="linux/amd64",
                VPLATFORMS="single:linux/arm64",
                VATTEST="0",
            ),
            "true",
        )

    def test_single_platform_unknown_rebuilds(self):
        self.assertEqual(
            decide(
                EXPECTED="1",
                CHILDREN="1",
                WANT_PLATFORMS="linux/amd64",
                VPLATFORMS="single:unknown",
                VATTEST="0",
            ),
            "true",
        )

    def test_base_digest_change_rebuilds(self):
        self.assertEqual(decide(RESOLVED="base@sha256:bbb"), "true")

    def test_missing_label_rebuilds(self):
        self.assertEqual(
            decide(PUBLISHED="none", LATEST_LABELS="none"), "true"
        )

    def test_latest_mismatch_rebuilds(self):
        self.assertEqual(decide(LDIGEST="sha256:other"), "true")

    def test_unverified_attestation_rebuilds(self):
        self.assertEqual(decide(ATTEST_OK="false"), "true")


def platform_program():
    text = WORKFLOW.read_text()
    match = re.search(
        r"jq -r \\\n\s+'(if \.os and \.architecture then.*?)' \|\| echo unknown",
        text,
        re.S,
    )
    assert match, "platform jq program not found"
    return match.group(1)


class PlatformTest(unittest.TestCase):
    def platform(self, config):
        result = subprocess.run(
            ["jq", "-r", platform_program()],
            input=json.dumps(config),
            capture_output=True,
            text=True,
            check=True,
        )
        return result.stdout.strip()

    def test_amd64(self):
        self.assertEqual(
            self.platform({"os": "linux", "architecture": "amd64"}),
            "linux/amd64",
        )

    def test_arm64_default_variant_normalized(self):
        self.assertEqual(
            self.platform(
                {"os": "linux", "architecture": "arm64", "variant": "v8"}
            ),
            "linux/arm64",
        )

    def test_arm64_without_variant(self):
        self.assertEqual(
            self.platform({"os": "linux", "architecture": "arm64"}),
            "linux/arm64",
        )

    def test_unknown_config(self):
        self.assertEqual(self.platform({}), "unknown")


class FactsTest(unittest.TestCase):
    def facts(self, manifest):
        result = subprocess.run(
            ["jq", "-r", facts_program()],
            input=json.dumps(manifest),
            capture_output=True,
            text=True,
            check=True,
        )
        return result.stdout.strip()

    def test_index_with_attestation_descriptors(self):
        manifest = {
            "digest": "sha256:img",
            "manifests": [
                {"platform": {"os": "linux", "architecture": "amd64"}},
                {"platform": {"os": "linux", "architecture": "arm64"}},
                {
                    "platform": {"os": "unknown", "architecture": "unknown"},
                    "annotations": {
                        "vnd.docker.reference.type": "attestation-manifest"
                    },
                },
                {
                    "platform": {"os": "unknown", "architecture": "unknown"},
                    "annotations": {
                        "vnd.docker.reference.type": "attestation-manifest"
                    },
                },
            ],
        }
        self.assertEqual(
            self.facts(manifest), "sha256:img linux/amd64,linux/arm64 2"
        )

    def test_index_without_attestation_descriptors(self):
        manifest = {
            "digest": "sha256:img",
            "manifests": [
                {"platform": {"os": "linux", "architecture": "amd64"}},
                {"platform": {"os": "linux", "architecture": "arm64"}},
            ],
        }
        self.assertEqual(
            self.facts(manifest), "sha256:img linux/amd64,linux/arm64 0"
        )

    def test_single_platform_manifest(self):
        manifest = {"digest": "sha256:img", "layers": []}
        self.assertEqual(self.facts(manifest), "sha256:img single 0")


if __name__ == "__main__":
    unittest.main()
