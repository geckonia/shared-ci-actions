"""Integration tests for narration-check/scripts/check-narration-comments.py.

Each test builds a scratch git repository and runs the checker as a
subprocess, so exit codes and output match command-line use.
"""

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

CHECKER = (
    Path(__file__).resolve().parent.parent
    / "scripts"
    / "check-narration-comments.py"
)

FLAGGED_RUST = "// Interim shim for now.\nfn main() {}\n"
CLEAN_RUST = "// Entry point.\nfn main() {}\n"


def git(repo, *args):
    subprocess.run(
        ["git", "-C", str(repo), *args],
        check=True,
        capture_output=True,
        text=True,
    )


class NarrationCheckTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.repo = Path(self.tmp.name) / "repo"
        self.repo.mkdir()
        git(self.repo, "init", "-b", "main", "-q")
        git(self.repo, "config", "user.name", "Test")
        git(self.repo, "config", "user.email", "test@example.invalid")
        self.write("README.md", "# Fixture\n")
        self.commit("base")
        self.base = self.head()

    def write(self, relpath, content):
        target = self.repo / relpath
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content)

    def commit(self, message):
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-q", "-m", message)

    def head(self):
        result = subprocess.run(
            ["git", "-C", str(self.repo), "rev-parse", "HEAD"],
            check=True,
            capture_output=True,
            text=True,
        )
        return result.stdout.strip()

    def check(self, *args, cwd=None):
        env = dict(os.environ)
        env.pop("GIT_DIR", None)
        env.pop("GIT_WORK_TREE", None)
        return subprocess.run(
            [sys.executable, str(CHECKER), *args],
            cwd=cwd or self.repo,
            capture_output=True,
            text=True,
            env=env,
        )

    def test_self_test(self):
        result = self.check("--self-test")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("all as expected", result.stdout)

    def test_flagged_diff_exits_1(self):
        self.write("src/lib.rs", FLAGGED_RUST)
        self.commit("add lib")
        result = self.check("--base", self.base)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("src/lib.rs:1:", result.stdout)

    def test_clean_diff_exits_0(self):
        self.write("src/lib.rs", CLEAN_RUST)
        self.commit("add lib")
        result = self.check("--base", self.base)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("clean", result.stdout)

    def test_string_literal_stays_clean_markdown_flags(self):
        self.write("src/lib.rs", 'fn main() { let s = "// for now"; }\n')
        self.write("notes.md", "The tuple is NOT-PROVEN.\n")
        self.commit("add files")
        result = self.check("--base", self.base)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("notes.md:1:", result.stdout)
        self.assertNotIn("src/lib.rs", result.stdout)

    def test_info_string_line_does_not_close_fence(self):
        # A fence line carrying an info string inside a block is
        # content, not the closing fence; the prose after the real
        # closing fence stays visible to the scan.
        self.write(
            "notes.md",
            "```\n```rust\nNOT-PROVEN\n```\n"
            "The daemon is not yet implemented.\n",
        )
        self.write(
            "quoted.md",
            "```\n> ```\nNOT-PROVEN\n```\n"
            "The daemon is not yet implemented.\n",
        )
        self.write(
            "tilde.md",
            "~~~\n~~~rust\nNOT-PROVEN\n~~~~  \n"
            "The daemon is not yet implemented.\n",
        )
        self.commit("add notes")
        result = self.check("--base", self.base)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("notes.md:5:", result.stdout)
        self.assertNotIn("notes.md:3:", result.stdout)
        self.assertIn("quoted.md:5:", result.stdout)
        self.assertNotIn("quoted.md:3:", result.stdout)
        self.assertIn("tilde.md:5:", result.stdout)
        self.assertNotIn("tilde.md:3:", result.stdout)

    def test_all_scans_tracked_tree(self):
        self.write("src/lib.rs", FLAGGED_RUST)
        self.commit("add lib")
        result = self.check("--all")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("src/lib.rs:1:", result.stdout)

    def test_path_directory_scopes_scan(self):
        self.write("src/lib.rs", FLAGGED_RUST)
        self.write("other/lib.rs", FLAGGED_RUST)
        self.write("docs/guide.md", "Interim shim for now.\n")
        self.commit("add libs")
        scoped = self.check("--all", "--path", "src")
        self.assertEqual(scoped.returncode, 1, scoped.stdout + scoped.stderr)
        self.assertIn("src/lib.rs:1:", scoped.stdout)
        self.assertNotIn("other/lib.rs", scoped.stdout)
        docs = self.check("--all", "--path", "docs")
        self.assertEqual(docs.returncode, 1, docs.stdout + docs.stderr)
        self.assertIn("docs/guide.md:1:", docs.stdout)

    def test_path_entry_matching_nothing_exits_2(self):
        self.write("src/lib.rs", CLEAN_RUST)
        self.commit("add lib")
        for entry in ("src-typo", "nomatch-*.rs", "# comment only", "[s]rc"):
            with self.subTest(entry=entry):
                result = self.check("--all", "--path", entry)
                self.assertEqual(
                    result.returncode, 2, result.stdout + result.stderr
                )
                self.assertIn("matches no file", result.stderr)
        result = self.check("--base", self.base, "--path", "src-typo")
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)

    def test_path_glob_scopes_scan(self):
        self.write("src/tool.py", "# Interim shim for now.\n")
        self.write("src/lib.rs", FLAGGED_RUST)
        self.commit("add files")
        result = self.check("--all", "--path", "*.py")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("src/tool.py:1:", result.stdout)
        self.assertNotIn("src/lib.rs", result.stdout)

    def test_allowlist_skips_exact_path(self):
        self.write("fixtures/upstream.conf", "# Interim shim for now.\n")
        self.write("src/lib.rs", FLAGGED_RUST)
        self.write(
            ".narration-allowlist",
            "# Verbatim text from elsewhere.\n\nfixtures/upstream.conf\n",
        )
        self.commit("add files")
        result = self.check("--all", "--allowlist-file", ".narration-allowlist")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("src/lib.rs:1:", result.stdout)
        self.assertNotIn("fixtures/upstream.conf", result.stdout)
        scoped = self.check(
            "--all",
            "--path",
            "fixtures",
            "--allowlist-file",
            ".narration-allowlist",
        )
        self.assertEqual(scoped.returncode, 0, scoped.stdout + scoped.stderr)

    def test_missing_allowlist_exits_2(self):
        result = self.check("--all", "--allowlist-file", "missing.txt")
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn("allowlist file not read", result.stderr)

    def test_invalid_allowlist_entry_exits_2(self):
        self.write(".narration-allowlist", "../outside.conf\n")
        self.commit("add allowlist")
        result = self.check("--all", "--allowlist-file", ".narration-allowlist")
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn("invalid allowlist entry", result.stderr)

    def test_invalid_path_entry_exits_2(self):
        for entry in ("../src", "/src"):
            with self.subTest(entry=entry):
                result = self.check("--all", "--path", entry)
                self.assertEqual(
                    result.returncode, 2, result.stdout + result.stderr
                )
                self.assertIn("invalid --path entry", result.stderr)

    def test_unresolvable_base_exits_2(self):
        result = self.check("--base", "no-such-ref")
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn("does not resolve", result.stderr)

    def test_no_base_without_origin_main_exits_2(self):
        result = self.check()
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn("origin/main does not resolve", result.stderr)

    def test_path_scope_applies_to_diff(self):
        self.write("src/lib.rs", FLAGGED_RUST)
        self.write("other/lib.rs", FLAGGED_RUST)
        self.commit("add libs")
        result = self.check("--base", self.base, "--path", "other")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("other/lib.rs:1:", result.stdout)
        self.assertNotIn("src/lib.rs", result.stdout)

    def test_path_entry_components_normalize(self):
        self.write("src/lib.rs", FLAGGED_RUST)
        self.commit("add lib")
        for entry in ("./src", "src/", "src//lib.rs", "src/./lib.rs", "."):
            with self.subTest(entry=entry):
                result = self.check("--all", "--path", entry)
                self.assertEqual(
                    result.returncode, 1, result.stdout + result.stderr
                )
                self.assertIn("src/lib.rs:1:", result.stdout)

    def test_allowlist_entry_components_normalize(self):
        self.write("fixtures/upstream.conf", "# Interim shim for now.\n")
        self.write(".narration-allowlist", "./fixtures//upstream.conf\n")
        self.commit("add fixture")
        result = self.check("--all", "--allowlist-file", ".narration-allowlist")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_backslash_and_dot_entries_exit_2(self):
        result = self.check("--all", "--path", "src\\lib.rs")
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.write(".narration-allowlist", ".\n")
        self.commit("add allowlist")
        result = self.check("--all", "--allowlist-file", ".narration-allowlist")
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn("invalid allowlist entry", result.stderr)

    def test_diff_attribute_does_not_suppress_scan(self):
        self.write(".gitattributes", "*.rs -diff\n")
        self.write("src/lib.rs", FLAGGED_RUST)
        self.commit("add lib")
        result = self.check("--base", self.base)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("src/lib.rs:1:", result.stdout)

    def test_all_zero_base_scans_whole_tree(self):
        self.write("src/lib.rs", FLAGGED_RUST)
        self.commit("add lib")
        self.write("src/other.rs", CLEAN_RUST)
        self.commit("add other")
        result = self.check("--base", "0" * 40)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("src/lib.rs:1:", result.stdout)

    def test_subdir_run_scans_from_repo_root(self):
        self.write("src/lib.rs", FLAGGED_RUST)
        self.write("sub/keep.txt", "keep\n")
        self.commit("add lib")
        result = self.check("--all", cwd=self.repo / "sub")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("src/lib.rs:1:", result.stdout)
        scoped = self.check(
            "--all", "--path", "src", cwd=self.repo / "sub"
        )
        self.assertEqual(scoped.returncode, 1, scoped.stdout + scoped.stderr)

    def test_allowlist_file_outside_repo_exits_2(self):
        for entry in ("/etc/hosts", "../allowlist", "docs/../allowlist"):
            with self.subTest(entry=entry):
                result = self.check("--all", "--allowlist-file", entry)
                self.assertEqual(
                    result.returncode, 2, result.stdout + result.stderr
                )
                self.assertIn("invalid --allowlist-file entry", result.stderr)

    def test_allowlist_bom_and_never_match_entry(self):
        self.write("fixtures/upstream.conf", "# Interim shim for now.\n")
        self.write(
            ".narration-allowlist",
            "\ufefffixtures/upstream.conf\nmissing/upstream.conf\n",
        )
        self.commit("add fixture")
        result = self.check("--all", "--allowlist-file", ".narration-allowlist")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(
            "allowlist entry matches no file: missing/upstream.conf",
            result.stderr,
        )

    def test_containerfile_completion_and_quadlet_scan(self):
        self.write("Containerfile.dev", "# Interim shim for now.\n")
        self.write(
            "completions/_buildcrab",
            "#compdef buildcrab\n# Interim shim for now.\n",
        )
        self.write(
            "contrib/quadlet/app.container", "# Interim shim for now.\n"
        )
        self.commit("add files")
        result = self.check("--all")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("Containerfile.dev:1:", result.stdout)
        self.assertIn("completions/_buildcrab:2:", result.stdout)
        self.assertIn("contrib/quadlet/app.container:1:", result.stdout)

    def test_self_test_rejects_scan_filters(self):
        result = self.check("--self-test", "--path", "src")
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
