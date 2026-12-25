import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from macos import test_verify  # noqa: F401  (puts ci_scripts on the import path)

import notes  # noqa: E402


class NotesTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.repository = self.root / "repository"
        self.repository.mkdir()
        self.git("init", "--quiet", "--initial-branch", "master")
        self.commit("Start")
        self.environment = {"CI_BUILD_NUMBER": "12", "CI_COMMIT": "abcdef0123456789"}

    def git(self, *arguments):
        identity = ["-c", "user.name=Synthetic", "-c", "user.email=synthetic@example.com", "-c", "commit.gpgsign=false",
                    "-c", "tag.gpgsign=false"]
        return subprocess.run(["git", "-C", str(self.repository), *identity, *arguments], check=True,
                              capture_output=True, text=True).stdout

    def commit(self, message):
        self.git("commit", "--quiet", "--allow-empty", "-m", message)

    def merge(self, number, title, body="Details that stay out of the notes."):
        self.git("checkout", "--quiet", "-b", f"work-{number}")
        self.commit(f"Work for {number}")
        self.commit(f"More work for {number}")
        self.git("checkout", "--quiet", "master")
        self.git("merge", "--quiet", "--no-ff", f"work-{number}", "-m",
                 f"Merge pull request #{number} from example/work-{number}", "-m", f"{title}\n\n{body}")

    def write(self):
        text = notes.write(self.environment, "1.0", self.repository, self.root / "TestFlight")
        if text is not None:
            self.assertEqual((self.root / "TestFlight/WhatToTest.en-US.txt").read_text(encoding="utf-8"), text + "\n")
        return text

    def test_lists_pull_requests_merged_since_the_previous_build_tag(self):
        self.merge(1, "Shipped in the last build")
        self.git("tag", "quilla-mac-build-20261224-aaaaaaa-01")
        self.git("tag", "unrelated-tag")
        self.merge(2, "Search the library faster")
        self.commit("Direct commit that is not a pull request")
        self.merge(3, "Show synced playback in the reader")
        self.git("tag", "quilla-mac-build-20261225-bbbbbbb-01")
        self.assertEqual(self.write(), "Quilla for Mac 1.0 (12), built from abcdef0.\n\n"
                         "Changes since quilla-mac-build-20261224-aaaaaaa-01:\n"
                         "• Show synced playback in the reader (#3)\n• Search the library faster (#2)")

    def test_without_an_earlier_build_tag_lists_recent_merges_only(self):
        for number in range(1, 19):
            self.merge(number, f"Change {number}")
        lines = self.write().splitlines()
        self.assertEqual(lines[2], "Recent changes:")
        self.assertEqual(lines[3:], [f"• Change {number} (#{number})" for number in range(18, 3, -1)])

    def test_long_histories_stay_inside_the_testflight_limit(self):
        for number in range(1, 16):
            self.merge(number, f"Change {number} " + "with a long title " * 30)
        text = self.write()
        self.assertLessEqual(len(text), notes.LIMIT)
        listed = text.count("\n• ")
        self.assertTrue(0 < listed < 15)
        self.assertTrue(text.endswith(f"\n…and {15 - listed} more."), text[-40:])

    def test_nothing_merged_or_no_repository_still_writes_a_note(self):
        expected = "Quilla for Mac 1.0 (12), built from abcdef0.\n\nNo merged pull requests were found for this build."
        self.assertEqual(self.write(), expected)
        self.repository = self.root / "missing"
        self.assertEqual(self.write(), expected)
        self.environment = {}
        self.assertEqual(self.write().splitlines()[0], "Quilla for Mac 1.0 (?), built from an unknown commit.")

    def test_failures_never_raise(self):
        with patch.object(notes.subprocess, "run", side_effect=subprocess.TimeoutExpired("git", 120)):
            self.assertIn("No merged pull requests", self.write())
        with patch.object(notes.subprocess, "run", side_effect=FileNotFoundError("git")):
            self.assertIn("No merged pull requests", self.write())
        with patch.object(notes.subprocess, "run", side_effect=UnicodeDecodeError("utf-8", b"\xff", 0, 1, "bad")):
            self.assertIn("No merged pull requests", self.write())
        with patch.object(notes, "compose", side_effect=ValueError("unexpected")):
            self.assertIsNone(self.write())
        (self.root / "blocked").write_text("a file where the folder should be")
        self.assertIsNone(notes.write(self.environment, "1.0", self.repository, self.root / "blocked"))

    def test_ignores_merges_that_are_not_pull_requests_and_side_branch_merges(self):
        self.git("checkout", "--quiet", "-b", "side")
        self.merge_into_side()
        self.git("checkout", "--quiet", "master")
        self.git("merge", "--quiet", "--no-ff", "side", "-m", "Merge pull request #9 from example/side", "-m", "Outer change")
        self.git("checkout", "--quiet", "-b", "manual")
        self.commit("Manual work")
        self.git("checkout", "--quiet", "master")
        self.git("merge", "--quiet", "--no-ff", "manual", "-m", "Merge branch 'manual'")
        self.assertEqual(self.write().splitlines()[3:], ["• Outer change (#9)"])

    def merge_into_side(self):
        self.git("checkout", "--quiet", "-b", "inner")
        self.commit("Inner work")
        self.git("checkout", "--quiet", "side")
        self.git("merge", "--quiet", "--no-ff", "inner", "-m", "Merge pull request #8 from example/inner", "-m", "Inner change")
