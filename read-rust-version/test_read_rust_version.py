import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("read-rust-version.py")


class ReadRustVersionTest(unittest.TestCase):
    def run_script(
        self, manifest_text, export="true", extra_env=None,
        manifest_rel="Cargo.toml", extra_files=None,
    ):
        with tempfile.TemporaryDirectory() as tmp:
            manifest = Path(tmp) / manifest_rel
            manifest.parent.mkdir(parents=True, exist_ok=True)
            if manifest_text is not None:
                manifest.write_text(manifest_text, encoding="utf-8")
            for rel, text in (extra_files or {}).items():
                path = Path(tmp) / rel
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text, encoding="utf-8")
            output = Path(tmp) / "output"
            env_file = Path(tmp) / "env"
            env = {
                **os.environ,
                "INPUT_MANIFEST": str(manifest),
                "INPUT_EXPORT_RUSTUP_TOOLCHAIN": export,
                "GITHUB_OUTPUT": str(output),
                "GITHUB_ENV": str(env_file),
                **(extra_env or {}),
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

    def test_empty_versions_fail(self):
        for text in (
            '[package]\nrust-version = ""\n',
            '[package]\nrust-version = "1.85"\n'
            '[workspace.package]\nrust-version = ""\n',
            '[package]\nrust-version = ""\n'
            '[workspace.package]\nrust-version = "1.85"\n',
        ):
            result, _, _ = self.run_script(text)
            self.assertEqual(result.returncode, 2, text)

    def test_trailing_newline_version_fails(self):
        result, output, env = self.run_script(
            '[package]\nrust-version = "1.85\\n"\n'
        )
        self.assertEqual(result.returncode, 2)
        self.assertEqual(output, "")
        self.assertEqual(env, "")

    def test_annotation_injection_is_escaped(self):
        result, _, _ = self.run_script(
            '[package]\nrust-version = "1.85\\n::error::injected"\n',
            extra_env={"GITHUB_ACTIONS": "true"},
        )
        self.assertEqual(result.returncode, 2)
        self.assertNotIn("\n::error::injected", result.stderr)
        self.assertIn("%0A::error::injected", result.stderr)

    def test_leading_zero_and_huge_components_fail(self):
        for version in ("01.85", "1.085", "1.85.00", "99999.1"):
            result, _, _ = self.run_script(
                f'[package]\nrust-version = "{version}"\n'
            )
            self.assertEqual(result.returncode, 2, version)

    def test_inheritance_from_workspace_root_above(self):
        result, _, _ = self.run_script(
            "[package]\nrust-version = { workspace = true }\n",
            manifest_rel="crates/tool/Cargo.toml",
            extra_files={
                "Cargo.toml": '[workspace]\nmembers = ["crates/tool"]\n'
                '[workspace.package]\nrust-version = "1.90.0"\n'
            },
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "1.90.0")

    def test_inheritance_without_workspace_version_fails(self):
        result, _, _ = self.run_script(
            "[package]\nrust-version = { workspace = true }\n",
            manifest_rel="crates/tool/Cargo.toml",
            extra_files={
                "Cargo.toml": '[workspace]\nmembers = ["crates/tool"]\n'
            },
        )
        self.assertEqual(result.returncode, 2)

    def test_inheritance_explicit_workspace_root_wins(self):
        result, _, _ = self.run_script(
            "[package]\n"
            'workspace = "../root"\n'
            "rust-version = { workspace = true }\n",
            manifest_rel="member/Cargo.toml",
            extra_files={
                "Cargo.toml": '[workspace]\nmembers = ["member"]\n'
                '[workspace.package]\nrust-version = "1.85"\n',
                "root/Cargo.toml": '[workspace]\n'
                'members = ["../member"]\n'
                '[workspace.package]\nrust-version = "1.70"\n',
            },
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "1.70")

    def test_inheritance_unrelated_ancestor_fails(self):
        for root in (
            '[workspace]\nmembers = ["other"]\n'
            '[workspace.package]\nrust-version = "1.70"\n',
            "[workspace]\n"
            '[workspace.package]\nrust-version = "1.70"\n',
        ):
            result, _, _ = self.run_script(
                "[package]\nrust-version = { workspace = true }\n",
                manifest_rel="sub/Cargo.toml",
                extra_files={"Cargo.toml": root},
            )
            self.assertEqual(result.returncode, 2, root)

    def test_inheritance_glob_member_and_exclude(self):
        result, _, _ = self.run_script(
            "[package]\nrust-version = { workspace = true }\n",
            manifest_rel="crates/tool/Cargo.toml",
            extra_files={
                "Cargo.toml": '[workspace]\nmembers = ["crates/*"]\n'
                '[workspace.package]\nrust-version = "1.90.0"\n'
            },
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "1.90.0")
        result, _, _ = self.run_script(
            "[package]\nrust-version = { workspace = true }\n",
            manifest_rel="crates/tool/Cargo.toml",
            extra_files={
                "Cargo.toml": '[workspace]\nmembers = ["crates/*"]\n'
                'exclude = ["crates/tool"]\n'
                '[workspace.package]\nrust-version = "1.90.0"\n'
            },
        )
        self.assertEqual(result.returncode, 2)

    def test_inheritance_excluded_member_searches_above(self):
        result, _, _ = self.run_script(
            "[package]\nrust-version = { workspace = true }\n",
            manifest_rel="mid/sub/Cargo.toml",
            extra_files={
                "Cargo.toml": '[workspace]\nmembers = ["mid/sub"]\n'
                '[workspace.package]\nrust-version = "1.85"\n',
                "mid/Cargo.toml": "[workspace]\nmembers = []\n"
                'exclude = ["sub"]\n'
                '[workspace.package]\nrust-version = "1.70"\n',
            },
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "1.85")

    def test_inheritance_path_dependency_member(self):
        result, _, _ = self.run_script(
            "[package]\nrust-version = { workspace = true }\n",
            manifest_rel="sub/Cargo.toml",
            extra_files={
                "Cargo.toml": '[package]\nname = "root"\n'
                "[workspace]\n"
                '[workspace.package]\nrust-version = "1.70"\n'
                "[dependencies]\n"
                'sub = { path = "sub" }\n'
            },
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "1.70")

    def test_inheritance_exclude_parent_of_glob_member(self):
        result, _, _ = self.run_script(
            "[package]\nrust-version = { workspace = true }\n",
            manifest_rel="crates/tool/Cargo.toml",
            extra_files={
                "Cargo.toml": '[workspace]\nmembers = ["crates/*"]\n'
                'exclude = ["crates"]\n'
                '[workspace.package]\nrust-version = "1.90.0"\n'
            },
        )
        self.assertEqual(result.returncode, 2)

    def test_inheritance_exclude_glob_shape_excludes_nothing(self):
        # Exclude entries are literal paths: a glob-shaped entry
        # leaves a glob member a member, as Cargo reads it.
        for exclude in ("crates/*", "crates/t*", "*/tool"):
            result, _, _ = self.run_script(
                "[package]\nrust-version = { workspace = true }\n",
                manifest_rel="crates/tool/Cargo.toml",
                extra_files={
                    "Cargo.toml": '[workspace]\nmembers = ["crates/*"]\n'
                    f'exclude = ["{exclude}"]\n'
                    '[workspace.package]\nrust-version = "1.90.0"\n',
                },
            )
            self.assertEqual(result.returncode, 0, exclude)
            self.assertEqual(result.stdout.strip(), "1.90.0")
        result, _, _ = self.run_script(
            "[package]\nrust-version = { workspace = true }\n",
            manifest_rel="crates/tool/sub/Cargo.toml",
            extra_files={
                "Cargo.toml": '[workspace]\nmembers = ["crates/*/*"]\n'
                'exclude = ["crates/*"]\n'
                '[workspace.package]\nrust-version = "1.90.0"\n',
            },
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "1.90.0")

    def test_inheritance_double_star_members_fail(self):
        result, _, _ = self.run_script(
            "[package]\nrust-version = { workspace = true }\n",
            manifest_rel="crates/a/b/Cargo.toml",
            extra_files={
                "Cargo.toml": '[workspace]\n'
                'members = ["crates/**"]\n'
                '[workspace.package]\nrust-version = "1.90.0"\n'
            },
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("**", result.stderr)

    def test_inheritance_outside_root_path_dependency_fails(self):
        result, _, _ = self.run_script(
            "[package]\n"
            'workspace = "../ws"\n'
            "rust-version = { workspace = true }\n",
            manifest_rel="outside/Cargo.toml",
            extra_files={
                "ws/Cargo.toml": "[workspace]\n"
                'members = ["member"]\n'
                "[workspace.package]\n"
                'rust-version = "1.70"\n',
                "ws/member/Cargo.toml": "[package]\n"
                'name = "member"\n'
                "[dependencies]\n"
                'outside = { path = "../../outside" }\n',
            },
        )
        self.assertEqual(result.returncode, 2)

    def test_inheritance_own_workspace_stops_search(self):
        result, _, _ = self.run_script(
            "[package]\nrust-version = { workspace = true }\n"
            "[workspace]\n",
            manifest_rel="sub/Cargo.toml",
            extra_files={
                "Cargo.toml": '[workspace]\nmembers = ["sub"]\n'
                '[workspace.package]\nrust-version = "1.70"\n'
            },
        )
        self.assertEqual(result.returncode, 2)

    def test_package_workspace_invalid_shapes_fail(self):
        for text in (
            "[package]\nworkspace = 1\n"
            "rust-version = { workspace = true }\n",
            '[package]\nworkspace = ""\n'
            "rust-version = { workspace = true }\n",
            '[package]\nworkspace = "../root"\n'
            "rust-version = { workspace = true }\n"
            "[workspace]\n"
            '[workspace.package]\nrust-version = "1.85"\n',
            '[package]\nworkspace = "../missing"\n'
            "rust-version = { workspace = true }\n",
        ):
            result, _, _ = self.run_script(text)
            self.assertEqual(result.returncode, 2, text)

    def test_inheritance_extra_key_fails(self):
        result, _, _ = self.run_script(
            "[package]\n"
            "rust-version = { workspace = true, other = 1 }\n"
            '[workspace.package]\nrust-version = "1.90.0"\n'
        )
        self.assertEqual(result.returncode, 2)

    def test_workspace_inheritance_non_bool_fails(self):
        for value in ("1", "1.0", '"true"'):
            result, _, _ = self.run_script(
                "[package]\n"
                f"rust-version = {{ workspace = {value} }}\n"
                '[workspace.package]\nrust-version = "1.90.0"\n'
            )
            self.assertEqual(result.returncode, 2, value)

    def test_non_table_package_fails_without_traceback(self):
        result, _, _ = self.run_script('package = "x"\n')
        self.assertEqual(result.returncode, 2)
        self.assertNotIn("Traceback", result.stderr)

    def test_directory_manifest_fails_without_traceback(self):
        with tempfile.TemporaryDirectory() as tmp:
            result = subprocess.run(
                [sys.executable, str(SCRIPT)],
                capture_output=True,
                text=True,
                env={**os.environ, "INPUT_MANIFEST": tmp},
                check=False,
            )
        self.assertEqual(result.returncode, 2)
        self.assertNotIn("Traceback", result.stderr)


if __name__ == "__main__":
    unittest.main()
