"""Integration tests for narration-check/scripts/check-comment-length.py.

Each test builds a scratch git repository and runs the checker
as a subprocess, so exit codes and output match command-line
use.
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
    / "check-comment-length.py"
)

WIDE_RUST = "// " + "word " * 30 + "\nfn main() {}\n"
CLEAN_RUST = "// Entry point.\nfn main() {}\n"
EXEMPT = ["--width-exempt-path", "src/cli.rs"]


def git(repo, *args):
    subprocess.run(
        ["git", "-C", str(repo), *args],
        check=True,
        capture_output=True,
        text=True,
    )


class CommentLengthTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.repo = Path(self.tmp.name) / "repo"
        self.repo.mkdir()
        git(self.repo, "init", "-b", "main", "-q")
        git(self.repo, "config", "user.name", "Test")
        git(self.repo, "config", "user.email", "test@example.invalid")
        self.write("src/lib.rs", CLEAN_RUST)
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

    def test_self_test_rejects_caps_and_exemptions(self):
        # The self-test runs fixed samples at fixed caps, so a
        # named cap or exemption beside it would be silently
        # ignored; each is a usage error instead, even at the
        # default value or with an invalid exemption.
        for args in (
            ("--max-width", "100"),
            ("--max-lines", "12"),
            ("--max-words", "34"),
            ("--width-exempt-path", "../bad.rs"),
        ):
            with self.subTest(args=args):
                result = self.check("--self-test", *args)
                self.assertEqual(result.returncode, 2)
                self.assertIn("--self-test scans nothing",
                              result.stderr)

    def test_all_clean(self):
        result = self.check("--all", *EXEMPT)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("comment length: clean", result.stdout)

    def test_all_flags_wide_block(self):
        self.write("src/lib.rs", WIDE_RUST)
        self.commit("wide")
        result = self.check("--all", *EXEMPT)
        self.assertEqual(result.returncode, 1)
        self.assertIn("src/lib.rs:1: comment length (width", result.stdout)

    def test_all_ignores_out_of_scope_rust(self):
        self.write("benches/hot.rs", WIDE_RUST)
        self.write("src/target/gen.rs", WIDE_RUST)
        self.write("tools/tool.rs", WIDE_RUST)
        self.commit("out of scope")
        result = self.check("--all", *EXEMPT)
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_diff_scans_changed_file_whole(self):
        self.write("src/lib.rs", WIDE_RUST)
        self.write("src/other.rs", WIDE_RUST)
        self.commit("wide")
        # Touch one file again; the diff against the base still
        # names both, and each is judged whole.
        result = self.check("--base", self.base, *EXEMPT)
        self.assertEqual(result.returncode, 1)
        self.assertIn("src/lib.rs:1:", result.stdout)
        self.assertIn("src/other.rs:1:", result.stdout)

    def test_diff_skips_unchanged_file(self):
        self.write("src/lib.rs", WIDE_RUST)
        self.commit("wide")
        base = self.head()
        self.write("src/other.rs", CLEAN_RUST)
        self.commit("clean")
        result = self.check("--base", base, *EXEMPT)
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_no_base_covers_uncommitted_and_untracked(self):
        git(self.repo, "update-ref", "refs/remotes/origin/main", self.base)
        self.write("src/lib.rs", WIDE_RUST)
        self.write("tests/new.rs", WIDE_RUST)
        result = self.check(*EXEMPT)
        self.assertEqual(result.returncode, 1)
        self.assertIn("src/lib.rs:1:", result.stdout)
        self.assertIn("tests/new.rs:1:", result.stdout)

    def test_no_base_without_origin_main_fails_closed(self):
        result = self.check(*EXEMPT)
        self.assertEqual(result.returncode, 2)
        self.assertIn("origin/main does not resolve", result.stderr)

    def test_all_zero_base_scans_tree(self):
        self.write("src/lib.rs", WIDE_RUST)
        self.commit("wide")
        result = self.check("--base", "0" * 40, *EXEMPT)
        self.assertEqual(result.returncode, 1)
        self.assertIn("src/lib.rs:1:", result.stdout)

    def test_unresolvable_base_fails_closed(self):
        result = self.check("--base", "no-such-ref", *EXEMPT)
        self.assertEqual(result.returncode, 2)
        self.assertIn("does not resolve", result.stderr)

    def test_allowlist_skips_exact_path(self):
        self.write("src/lib.rs", WIDE_RUST)
        self.write(".narration-allowlist", "# Generated.\nsrc/lib.rs\n")
        self.commit("wide")
        result = self.check(
            "--all", "--allowlist-file", ".narration-allowlist", *EXEMPT
        )
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_allowlist_entry_matching_nothing_is_reported(self):
        self.write(".narration-allowlist", "src/missing.rs\n")
        self.commit("allowlist")
        result = self.check(
            "--all", "--allowlist-file", ".narration-allowlist", *EXEMPT
        )
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("allowlist entry matches no file", result.stderr)

    def test_missing_allowlist_exits_2(self):
        result = self.check(
            "--all", "--allowlist-file", ".nope", *EXEMPT
        )
        self.assertEqual(result.returncode, 2)

    def test_path_filter_narrows_scan(self):
        self.write("src/lib.rs", WIDE_RUST)
        self.write("crates/a/src/lib.rs", WIDE_RUST)
        self.commit("wide")
        result = self.check("--all", "--path", "crates", *EXEMPT)
        self.assertEqual(result.returncode, 1)
        self.assertIn("crates/a/src/lib.rs:1:", result.stdout)
        self.assertNotIn("\nsrc/lib.rs:1:", "\n" + result.stdout)

    def test_path_matching_nothing_exits_2(self):
        result = self.check("--all", "--path", "nope", *EXEMPT)
        self.assertEqual(result.returncode, 2)
        self.assertIn("--path entry matches no file", result.stderr)

    def test_caps_are_configurable(self):
        self.write("src/lib.rs", "// one two three four\nfn main() {}\n")
        self.commit("words")
        result = self.check("--all", "--max-words", "3", *EXEMPT)
        self.assertEqual(result.returncode, 1)
        self.assertIn("(words 4 > 3)", result.stdout)
        result = self.check("--all", "--max-words", "0", *EXEMPT)
        self.assertEqual(result.returncode, 2)

    def test_width_exempt_path_is_exact(self):
        self.write("src/cli.rs", "/// " + "word " * 30 + "\nfn main() {}\n")
        self.write(
            "crates/a/src/cli.rs", "/// " + "word " * 30 + "\nfn main() {}\n"
        )
        self.commit("help")
        result = self.check("--all", *EXEMPT)
        self.assertEqual(result.returncode, 1)
        self.assertIn("crates/a/src/cli.rs:1:", result.stdout)
        self.assertNotIn("\nsrc/cli.rs:1:", "\n" + result.stdout)

    def test_deleted_changed_file_is_skipped(self):
        self.write("src/gone.rs", WIDE_RUST)
        self.commit("wide")
        base = self.head()
        git(self.repo, "rm", "-q", "src/gone.rs")
        self.commit("delete")
        result = self.check("--base", base, *EXEMPT)
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_runs_from_subdirectory(self):
        self.write("src/lib.rs", WIDE_RUST)
        self.commit("wide")
        result = self.check("--all", *EXEMPT, cwd=self.repo / "src")
        self.assertEqual(result.returncode, 1)
        self.assertIn("src/lib.rs:1:", result.stdout)


if __name__ == "__main__":
    unittest.main()
