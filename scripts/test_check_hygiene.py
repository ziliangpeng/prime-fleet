#!/usr/bin/env python3
"""Tests for check_hygiene.py.

Everything here is synthetic: a throwaway Git repository in a temp directory, an isolated
temp HOME (used for every subprocess, so no operator-local extra pattern file, global Git
config or hooks are ever loaded), and a fake token built at runtime so this file's own
source does not match the baseline patterns.
"""
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SCRIPT = REPO / "scripts" / "check_hygiene.py"

# A synthetic credential-like token, assembled at runtime: the pattern needs
# "ghp_" followed by 20+ alphanumerics, and the pieces never sit adjacent in this source.
FAKE_TOKEN = "ghp_" + "Zz0123456789abcdefgh"


def make_env(home):
    return dict(os.environ, HOME=str(home))


def run_script(script, repo, home):
    return subprocess.run([sys.executable, str(script)], cwd=str(repo), env=make_env(home),
                          capture_output=True, text=True)


def git(repo, home, *args):
    subprocess.run(["git", *args], cwd=str(repo), env=make_env(home), check=True,
                   capture_output=True)


class HygieneScanTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.home = self.root / "home"
        self.home.mkdir()
        self.repo = self.root / "repo"
        self.repo.mkdir()
        git(self.repo, self.home, "init", "-q")
        self.spaced = self.repo / "notes with space.md"
        self.spaced.write_text(f"key = {FAKE_TOKEN}\n", encoding="utf-8")
        # `git add` alone puts the file in the index, which is what ls-files -c reports.
        git(self.repo, self.home, "add", "-A")

    def test_spaced_tracked_filename_is_reported(self):
        result = run_script(SCRIPT, self.repo, self.home)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("notes with space.md:1:", result.stdout)

    def test_passes_after_finding_is_removed(self):
        self.spaced.write_text("key = nothing suspicious\n", encoding="utf-8")
        result = run_script(SCRIPT, self.repo, self.home)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("hygiene check passed", result.stdout)

    def test_untracked_nonignored_file_is_scanned(self):
        self.spaced.write_text("key = nothing suspicious\n", encoding="utf-8")
        (self.repo / ".gitignore").write_text("ignored note.md\n", encoding="utf-8")
        (self.repo / "ignored note.md").write_text(f"token {FAKE_TOKEN}\n", encoding="utf-8")
        (self.repo / "scratch note.md").write_text(f"token {FAKE_TOKEN}\n", encoding="utf-8")
        result = run_script(SCRIPT, self.repo, self.home)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("scratch note.md:1:", result.stdout)
        self.assertNotIn("ignored note.md", result.stdout)


if __name__ == "__main__":
    unittest.main()
