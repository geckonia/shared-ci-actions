import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("read-rust-version.py")


class ReadRustVersionTest(unittest.TestCase):
    def run_script(self, manifest_text, export="true"):
        with tempfile.TemporaryDirectory() as tmp:
            manifest = Path(tmp) / "Cargo.toml"
            if manifest_text is not None:
                manifest.write_text(manifest_text, encoding="utf-8")
            output = Path(tmp) / "output"
            env_file = Path(tmp) / "env"
            env = {
                **os.environ,
                "INPUT_MANIFEST": str(manifest),
                "INPUT_EXPORT_RUSTUP_TOOLCHAIN": export,
                "GITHUB_OUTPUT": str(output),
                "GITHUB_ENV": str(env_file),
            }
            result = subprocess.run(
                [sys.executable, str(SCRIPT)],
                capture_output=True,
                text=True,
                env=env,
                check=False,
            )
            output_text = (
                output.read_text(encoding="utf-8") if output.exists() else ""
            )
            env_text = (
                env_file.read_text(encoding="utf-8")
                if env_file.exists()
                else ""
            )
            return result, output_text, env_text

    def test_package_version(self):
        result, output, env = self.run_script(
            '[package]\nname = "x"\nrust-version = "1.99.1"\n'
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "1.99.1")
        self.assertEqual(output, "value=1.99.1\n")
        self.assertEqual(env, "RUSTUP_TOOLCHAIN=1.99.1\n")

    def test_workspace_version(self):
        result, _, _ = self.run_script(
            '[workspace.package]\nrust-version = "1.85"\n'
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "1.85")

    def test_workspace_inheritance(self):
        result, _, _ = self.run_script(
            "[package]\nrust-version = { workspace = true }\n"
            '[workspace.package]\nrust-version = "1.90.0"\n'
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "1.90.0")

    def test_export_disabled(self):
        result, output, env = self.run_script(
            '[package]\nrust-version = "1.99.1"\n', export="false"
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(output, "value=1.99.1\n")
        self.assertEqual(env, "")

    def test_differing_versions_fail(self):
        result, _, _ = self.run_script(
            '[package]\nrust-version = "1.99.1"\n'
            '[workspace.package]\nrust-version = "1.85.0"\n'
        )
        self.assertEqual(result.returncode, 2)

    def test_missing_version_fails(self):
        result, _, _ = self.run_script('[package]\nname = "x"\n')
        self.assertEqual(result.returncode, 2)

    def test_missing_manifest_fails(self):
        result, _, _ = self.run_script(None)
        self.assertEqual(result.returncode, 2)

    def test_invalid_shape_fails(self):
        result, _, _ = self.run_script(
            '[package]\nrust-version = "stable"\n'
        )
        self.assertEqual(result.returncode, 2)

    def test_invalid_export_flag_fails(self):
        result, _, _ = self.run_script(
            '[package]\nrust-version = "1.99.1"\n', export="yes"
        )
        self.assertEqual(result.returncode, 2)


if __name__ == "__main__":
    unittest.main()
