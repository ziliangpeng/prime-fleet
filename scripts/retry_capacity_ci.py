#!/usr/bin/env python3
"""Rerun a CI workflow when the only failure is hosted-runner acquisition.

GitHub cancels a macOS job after it waits without a runner and annotates
"The job was not acquired by Runner of type hosted even after multiple attempts".
That is an infrastructure miss: no build or test step ran. This script reruns
failed jobs only for that case, with a bounded attempt count. Real test
failures, mixed failures, and manual cancellations are left alone.
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
import time

CAPACITY_MESSAGE = "not acquired by Runner of type hosted"
MANUAL_CANCEL = "was canceled by @"
# Attempt 1 is the original run. Retry attempts 1..4, then stop.
MAX_ATTEMPTS = 5
RETRY_SECONDS = (2 * 60, 5 * 60, 10 * 60, 20 * 60)


class CommandError(RuntimeError):
    pass


def command(*args):
    try:
        result = subprocess.run(args, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=120)
    except subprocess.TimeoutExpired as exc:
        raise CommandError(f"{' '.join(args[:2])}: timed out after 120s") from exc
    if result.returncode:
        detail = result.stderr.strip() or f"exit {result.returncode}"
        raise CommandError(f"{' '.join(args[1:3])}: {detail}")
    return result.stdout


class GitHub:
    def __init__(self, gh, repo):
        self.gh = gh
        self.repo = repo

    def api(self, path, *, pages=False, method=None):
        args = [self.gh, "api", "--hostname", "github.com"]
        if method:
            args += ["--method", method]
        if pages:
            args += ["--paginate", "--slurp"]
        args.append(f"repos/{self.repo}/{path}")
        data = command(*args)
        if not data.strip():
            return None
        try:
            return json.loads(data)
        except ValueError as exc:
            raise CommandError(f"{path}: invalid JSON from gh") from exc

    def run(self, run_id):
        return self.api(f"actions/runs/{run_id}")

    def jobs(self, run):
        pages = self.api(
            f"actions/runs/{run['id']}/attempts/{run['run_attempt']}/jobs?per_page=100",
            pages=True,
        )
        return [job for page in pages for job in page["jobs"]]

    def capacity_evidence(self, job_id):
        # A job that never got a runner may have an annotation but no log.
        try:
            pages = self.api(f"check-runs/{job_id}/annotations?per_page=100", pages=True)
            messages = [annotation["message"] for page in pages for annotation in page]
            if any(MANUAL_CANCEL in message for message in messages):
                return False
            if any(CAPACITY_MESSAGE in message for message in messages):
                return True
        except CommandError as exc:
            print(f"gh error checking job {job_id} annotations: {exc}", file=sys.stderr)
        try:
            log = command(self.gh, "run", "view", "--repo", f"github.com/{self.repo}",
                          "--job", str(job_id), "--log")
            return CAPACITY_MESSAGE in log
        except CommandError as exc:
            print(f"gh error checking job {job_id} log: {exc}", file=sys.stderr)
            return False

    def rerun_failed(self, run_id):
        self.api(f"actions/runs/{run_id}/rerun-failed-jobs", method="POST")


def classify(github, run):
    jobs = [job for job in github.jobs(run) if job["conclusion"] not in {"success", "skipped"}]
    if any(job["conclusion"] in {"failure", "startup_failure", "timed_out"} for job in jobs):
        return "real failure; no auto-retry"
    if any(job["conclusion"] == "cancelled" and job["steps"] for job in jobs):
        return "cancelled after steps ran; no auto-retry"
    if not jobs or any(job["status"] != "completed" or job["conclusion"] != "cancelled"
                       or job["steps"] != [] for job in jobs):
        return f"{run['conclusion']} without confirmed capacity failure; no auto-retry"
    if not all(github.capacity_evidence(job["id"]) for job in jobs):
        return "zero-step cancellation without runner-acquisition evidence; no auto-retry"
    return None


def retry_delay(attempt):
    index = max(0, attempt - 1)
    return RETRY_SECONDS[min(index, len(RETRY_SECONDS) - 1)]


def retry_run(github, run_id, *, sleep, sleeper):
    run = github.run(run_id)
    prefix = f"run {run_id} attempt {run['run_attempt']}: "
    if run["status"] != "completed":
        return prefix + f"{run['status']}; no auto-retry", 0
    if run["conclusion"] == "success":
        return prefix + "hosted green; no auto-retry", 0
    reason = classify(github, run)
    if reason is not None:
        return prefix + reason, 0
    if run["run_attempt"] >= MAX_ATTEMPTS:
        return prefix + "hosted runner capacity retries exhausted", 1

    delay = retry_delay(run["run_attempt"]) if sleep else 0
    if delay:
        print(prefix + f"hosted runner capacity; waiting {delay}s before rerun", flush=True)
        sleeper(delay)

    latest = github.run(run_id)
    fields = ("id", "run_attempt", "status", "conclusion")
    if any(latest[field] != run[field] for field in fields):
        return prefix + "run evidence changed; no retry", 0

    github.rerun_failed(run_id)
    return prefix + "hosted runner capacity; rerun requested", 0


def main(argv=None, sleeper=time.sleep):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY"),
                        help="owner/name (default: GITHUB_REPOSITORY)")
    parser.add_argument("--run-id", type=int, required=True, help="completed CI workflow run id")
    parser.add_argument("--no-sleep", action="store_true", help="skip the backoff delay")
    args = parser.parse_args(argv)
    if not args.repo or "/" not in args.repo:
        print("retry-capacity-ci: --repo owner/name is required", file=sys.stderr)
        return 1
    try:
        gh = shutil.which("gh")
        if gh is None:
            raise CommandError("gh not found on PATH")
        message, code = retry_run(GitHub(gh, args.repo), args.run_id,
                                  sleep=not args.no_sleep, sleeper=sleeper)
        print(message, flush=True)
        return code
    except (CommandError, OSError, ValueError, TypeError, KeyError) as exc:
        print(f"retry-capacity-ci: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
