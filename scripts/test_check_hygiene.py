#!/usr/bin/env python3
"""Tests for check_hygiene.py.

Everything here is synthetic: a throwaway Git repository in a temp directory and a fake
token built at runtime (so this file's own source does not match the baseline patterns).
Every subprocess - fixture Git commands and the scanner alike - runs with a minimal
environment: PATH, an isolated temp HOME and XDG_CONFIG_HOME, and GIT_CONFIG_NOSYSTEM=1,
with nothing else inherited, so ambient GIT_* variables, global or system Git config, XDG
exclusions and the operator-local extra pattern file can never alter what the tests see.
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
    """Minimal shared env for fixture Git and the scanner: only PATH is inherited."""
    return {
        "PATH": os.environ.get("PATH", os.defpath),
        "HOME": str(home),
        "XDG_CONFIG_HOME": str(home / ".config"),
        "GIT_CONFIG_NOSYSTEM": "1",
    }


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

    def test_ambient_git_state_cannot_alter_results(self):
        """Hostile ambient env: an unrelated alternate index and an XDG exclusion naming
        the finding files. Neither may leak into fixture Git or the scanner."""
        # A separately created alternate index (explicit env, not ambient inheritance).
        decoy_repo = self.root / "decoy-repo"
        decoy_repo.mkdir()
        decoy_index = self.root / "decoy-index"
        git(decoy_repo, self.home, "init", "-q")
        (decoy_repo / "decoy.md").write_text("decoy\n", encoding="utf-8")
        subprocess.run(["git", "add", "-A"], cwd=str(decoy_repo),
                       env=dict(make_env(self.home), GIT_INDEX_FILE=str(decoy_index)),
                       check=True, capture_output=True)
        before = decoy_index.read_bytes()

        xdg = self.root / "xdg"
        (xdg / "git").mkdir(parents=True)
        (xdg / "git" / "ignore").write_text(
            "notes with space.md\nscratch note.md\n", encoding="utf-8")

        hostile = {"GIT_INDEX_FILE": str(decoy_index), "XDG_CONFIG_HOME": str(xdg)}
        saved = {k: os.environ.get(k) for k in hostile}
        try:
            os.environ.update(hostile)
            # Rebuild a full fixture while the ambient env is hostile.
            repo = self.root / "hostile-repo"
            repo.mkdir()
            home = self.root / "hostile-home"
            home.mkdir()
            git(repo, home, "init", "-q")
            (repo / "notes with space.md").write_text(
                f"key = {FAKE_TOKEN}\n", encoding="utf-8")
            git(repo, home, "add", "-A")
            (repo / "scratch note.md").write_text(
                f"token {FAKE_TOKEN}\n", encoding="utf-8")
            result = run_script(SCRIPT, repo, home)
        finally:
            for key, value in saved.items():
                if value is None:
                    os.environ.pop(key, None)
                else:
                    os.environ[key] = value

        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("notes with space.md:1:", result.stdout)
        self.assertIn("scratch note.md:1:", result.stdout)
        self.assertEqual(decoy_index.read_bytes(), before,
                         "fixture Git wrote to the ambient alternate index")


if __name__ == "__main__":
    unittest.main()
