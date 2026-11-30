#!/usr/bin/env python3
"""Fail if tracked files contain likely personal or private data. Run before every commit/push."""
import os
import re
import subprocess
import sys

PATTERNS = [
    (r"/Users/[A-Za-z0-9._-]+", "absolute macOS home path"),
    (r"/home/[A-Za-z0-9._-]+", "absolute Linux home path"),
    (r"\b(?:10|172\.(?:1[6-9]|2\d|3[01])|192\.168)\.\d{1,3}\.\d{1,3}\b", "private IP address"),
    (r"\b(sk-[A-Za-z0-9]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16})\b", "credential-like token"),
    (r"-----BEGIN [A-Z ]*PRIVATE KEY-----", "private key"),
    (r"\b01[0-9a-f]{6}-[0-9a-f]{4}-7[0-9a-f]{3}-[0-9a-f]{4}-[0-9a-f]{12}\b", "real session id (UUIDv7)"),
]
ALLOW = {"scripts/check_hygiene.py"}
# Extra private patterns (one regex per line) live OUTSIDE the repo, so the terms themselves never become public.
EXTRA = os.path.expanduser("~/.config/prime-fleet/hygiene-extra.txt")
if os.path.exists(EXTRA):
    PATTERNS += [(line.strip(), "private term (local list)") for line in open(EXTRA) if line.strip()]


def main():
    files = subprocess.run(["git", "ls-files", "-co", "--exclude-standard"], capture_output=True,
                           text=True, check=True).stdout.split()
    bad = []
    for path in files:
        if path in ALLOW:
            continue
        try:
            text = open(path, encoding="utf-8").read()
        except (UnicodeDecodeError, FileNotFoundError, IsADirectoryError):
            continue
        for n, line in enumerate(text.splitlines(), 1):
            for pat, why in PATTERNS:
                if re.search(pat, line):
                    bad.append(f"{path}:{n}: {why}")
    for b in bad:
        print(b)
    if bad:
        sys.exit(f"hygiene check failed: {len(bad)} finding(s)")
    print("hygiene check passed")


if __name__ == "__main__":
    main()
