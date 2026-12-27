#!/usr/bin/env python3
"""Watch hosted CI for locally tested PR heads. Does not write to GitHub without --apply."""
import argparse
from datetime import datetime, timezone
import fcntl
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time
from urllib.parse import quote, urlencode

POLL_SECONDS = 120
HUNG_SECONDS = 25 * 60
# GitHub Actions limits a run to 50 re-runs, including re-runs of a subset of jobs.
# https://docs.github.com/en/actions/reference/limits
MAX_RERUNS = 50
RETRY_SECONDS = (5 * 60, 10 * 60, 20 * 60, 40 * 60, 80 * 60, 120 * 60)
CAPACITY_MESSAGE = "not acquired by Runner of type hosted"
LOCAL_CONTEXT = "local-ci"
NEW_RUN = "An authorized operator can close and reopen the PR to start a new run."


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


def repository(checkout):
    remote = command("git", "-C", str(checkout), "remote", "get-url", "origin").strip()
    match = re.fullmatch(
        r"(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)"
        r"([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+?)(?:\.git)?/?", remote,
    )
    if not match:
        raise CommandError("origin must point to a GitHub repository")
    return match[1]


def timestamp(value):
    return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()


class GitHub:
    def __init__(self, gh, repo):
        self.gh = gh
        self.repo = repo

    def api(self, path, *, pages=False):
        args = ("--paginate", "--slurp") if pages else ()
        data = command(self.gh, "api", "--hostname", "github.com", f"repos/{self.repo}/{path}", *args)
        try:
            return json.loads(data)
        except ValueError as exc:
            raise CommandError(f"{path}: invalid JSON from gh") from exc

    def pulls(self):
        return (pr for page in self.api("pulls?state=open&per_page=100", pages=True) for pr in page)

    def local_status(self, head):
        pages = self.api(f"commits/{head}/status?per_page=100", pages=True)
        return next((status["state"] for page in pages if page["sha"] == head
                     for status in page["statuses"] if status["context"] == LOCAL_CONTEXT), None)

    def latest_run(self, head, workflow):
        query = urlencode({"head_sha": head, "per_page": 1})
        data = self.api(f"actions/workflows/{quote(workflow, safe='')}/runs?{query}")
        return next((run for run in data["workflow_runs"] if run["head_sha"] == head), None)

    def jobs(self, run):
        pages = self.api(f"actions/runs/{run['id']}/attempts/{run['run_attempt']}/jobs?per_page=100",
                         pages=True)
        return [job for page in pages for job in page["jobs"]]

    def capacity_evidence(self, job_id):
        # A job that never got a runner may have an annotation but no log.
        try:
            pages = self.api(f"check-runs/{job_id}/annotations?per_page=100", pages=True)
            messages = [annotation["message"] for page in pages for annotation in page]
            if any("was canceled by @" in message for message in messages):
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

    def rerun(self, run_id):
        command(self.gh, "run", "rerun", str(run_id), "--repo", f"github.com/{self.repo}", "--failed")


def has_label(pr, label):
    return any(entry["name"] == label for entry in pr["labels"])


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


def retry_limit(error):
    return re.search(
        r"(?:maximum number of (?:re-?runs?|retries|(?:re-?run )?attempts)|"
        r"(?:re-?run|retry|attempt) limit (?:reached|exceeded)|"
        r"only be re-?run \d+ times)", str(error), re.I,
    ) is not None


def retry_delay(requests):
    return RETRY_SECONDS[min(requests, len(RETRY_SECONDS) - 1)]


def check_pr(github, pr, args, retries, now):
    number, head = pr["number"], pr["head"]["sha"]
    if github.local_status(head) != "success":
        return f"no successful {LOCAL_CONTEXT} status on this head"
    run = github.latest_run(head, args.workflow)
    if run is None:
        return "no hosted run for this head and workflow"
    run_id = run["id"]
    prefix = f"run {run_id}: "
    if run["status"] != "completed":
        age = now - timestamp(run["run_started_at"] or run["created_at"])
        hung = " (possibly hung or waiting for a runner; check jobs)" if age > HUNG_SECONDS else ""
        return prefix + run["status"] + hung
    if run["conclusion"] == "success":
        return prefix + "hosted green"
    reason = classify(github, run)
    if reason is not None:
        return prefix + reason
    prefix += "hosted runner capacity; "
    key = f"{github.repo}/{run_id}"
    record = retries.get(key, {"requests": 0, "next": 0})
    if record.get("exhausted") or run["run_attempt"] > MAX_RERUNS:
        return prefix + f"GitHub rerun budget exhausted. {NEW_RUN}"
    delay = retry_delay(record["requests"])
    due = max(record["next"], timestamp(run["updated_at"]) + delay)
    if now < due:
        return prefix + f"backoff ({due - now:.0f}s left)"
    if not args.apply:
        return prefix + "dry-run: would rerun failed jobs"

    # Do not act if another operator reran the workflow or if the PR evidence moved.
    current = github.api(f"pulls/{number}")
    if (current["state"] != "open" or current["head"]["sha"] != head
            or not has_label(current, args.label) or github.local_status(head) != "success"):
        return prefix + "PR evidence changed; no retry"
    latest = github.latest_run(head, args.workflow)
    fields = ("id", "run_attempt", "status", "conclusion")
    if latest is None or any(latest[field] != run[field] for field in fields):
        return prefix + "run evidence changed; no retry"

    count = record["requests"] + 1
    record = {"requests": count, "next": now + retry_delay(count)}
    retries[key] = record
    try:
        github.rerun(run_id)
    except CommandError as exc:
        if retry_limit(exc):
            record["exhausted"] = True
            raise CommandError(prefix + f"rerun error: {exc}. {NEW_RUN}") from exc
        raise CommandError(prefix + f"rerun error: {exc}. Backing off."
                           f" If the rerun budget is exhausted: {NEW_RUN}") from exc
    return prefix + f"rerun request {count} accepted"


def watch_once(github, args, retries, now):
    lines = []
    failed = False
    try:
        for pr in github.pulls():
            if not has_label(pr, args.label):
                continue
            try:
                result = check_pr(github, pr, args, retries, now)
            except CommandError as exc:
                failed = True
                result = f"gh error: {exc}"
            lines.append(f"#{pr['number']} {pr['head']['sha'][:7]}: {result}")
    except CommandError as exc:
        failed = True
        lines.append(f"gh error listing open PRs: {exc}")
    return lines or [f"no open PRs labelled {args.label}"], failed


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--label", default="local-ci-green", help="required PR label (default: %(default)s)")
    parser.add_argument("--workflow", default="ci.yml", help="workflow file name (default: %(default)s)")
    parser.add_argument("--once", action="store_true", help="report once, then exit")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--dry-run", dest="apply", action="store_false", help="report only (default)")
    mode.add_argument("--apply", action="store_true", help="rerun confirmed capacity failures")
    parser.set_defaults(apply=False)
    args = parser.parse_args(argv)
    try:
        gh = shutil.which("gh")
        if gh is None:
            raise CommandError("gh not found on PATH")
        github = GitHub(gh, repository(Path(__file__).resolve().parent.parent))
        cache = Path.home() / "Library" / "Caches" / "prime-fleet" / "ci-waiter"
        cache.mkdir(mode=0o700, parents=True, exist_ok=True)
        with (cache / "waiter.lock").open("a") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise CommandError("another ci-waiter holds the lock") from None
            state_path = cache / "retries.json"
            try:
                retries = json.loads(state_path.read_text(encoding="utf-8"))
            except FileNotFoundError:
                retries = {}
            while True:
                now = time.time()
                when = datetime.fromtimestamp(now, timezone.utc).isoformat(timespec="seconds")
                lines, failed = watch_once(github, args, retries, now)
                if args.apply:
                    pending = state_path.with_suffix(".tmp")
                    pending.write_text(json.dumps(retries) + "\n", encoding="utf-8")
                    pending.replace(state_path)
                print("\n".join([f"[{when}] {github.repo} {args.workflow}", *lines]), flush=True)
                if args.once:
                    return int(failed)
                time.sleep(POLL_SECONDS)
    except (CommandError, OSError, ValueError, TypeError, KeyError) as exc:
        print(f"ci-waiter: {exc}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        return 130


if __name__ == "__main__":
    sys.exit(main())
