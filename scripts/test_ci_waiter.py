#!/usr/bin/env python3
"""Run the CI waiter in a throwaway checkout with a fake gh on PATH."""
from datetime import datetime, timezone
import fcntl
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("ci_waiter.py")
REPO = "example-owner/example-repo"
HEAD = "a" * 40
NEW_HEAD = "b" * 40
LABEL = "local-ci-green"
RUN_ID = 123
JOB_ID = 234
OLD_TIME = "2000-01-01T00:00:00Z"
RUNNER_NOTE = "The job was not acquired by Runner of type hosted."
PR = {"state": "open", "number": 1, "head": {"sha": HEAD}, "labels": [{"name": LABEL}]}
RUN = {"id": RUN_ID, "head_sha": HEAD, "run_attempt": 1, "status": "completed",
       "conclusion": "cancelled", "created_at": OLD_TIME, "run_started_at": OLD_TIME,
       "updated_at": OLD_TIME}
JOB = {"id": JOB_ID, "status": "completed", "conclusion": "cancelled", "steps": []}
PULLS = "pulls?state=open&per_page=100"
JOBS = f"actions/runs/{RUN_ID}/attempts/1/jobs?per_page=100"
ANNOTATIONS = f"check-runs/{JOB_ID}/annotations?per_page=100"
RERUN = ["run", "rerun", str(RUN_ID), "--repo", f"github.com/{REPO}", "--failed"]
LOG = ["run", "view", "--repo", f"github.com/{REPO}", "--job", str(JOB_ID), "--log"]

# The fixture records every request. Unconfigured commands fail, including any write
# other than the exact rerun command the relevant test explicitly enables.
FAKE_GH = '''
import json
import os
from pathlib import Path
import sys
root = Path(os.environ["FIXTURE_ROOT"])
args = sys.argv[1:]
with (root / "calls.jsonl").open("a") as log:
    log.write(json.dumps(args) + "\\n")
fixtures = json.loads((root / "fixtures.json").read_text())
for expected, response in fixtures:
    if args == expected:
        if "error" in response:
            print(response["error"], file=sys.stderr)
            sys.exit(1)
        print(response["output"])
        sys.exit(0)
print(f"unexpected gh request: {args}", file=sys.stderr)
sys.exit(1)
'''


def api(path, pages=True):
    return ["api", "--hostname", "github.com", f"repos/{REPO}/{path}",
            *(["--paginate", "--slurp"] if pages else [])]


def status_path(head):
    return f"commits/{head}/status?per_page=100"


def run_path(head=HEAD, workflow="ci.yml"):
    return f"actions/workflows/{workflow}/runs?head_sha={head}&per_page=1"


class WaiterTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        home = self.root / "home"
        scripts = self.root / "repo" / "scripts"
        scripts.mkdir(parents=True)
        self.checkout = scripts.parent
        self.script = scripts / SCRIPT.name
        shutil.copyfile(SCRIPT, self.script)
        home.mkdir()
        self.cache = home / "Library" / "Caches" / "prime-fleet" / "ci-waiter"
        self.cache.mkdir(parents=True)
        self.state = self.cache / "retries.json"
        fake = self.root / "gh"
        fake.write_text(f"#!/usr/bin/env python3\n{FAKE_GH}", encoding="utf-8")
        fake.chmod(0o700)
        self.env = {
            "PATH": str(self.root) + os.pathsep + os.environ.get("PATH", os.defpath),
            "HOME": str(home),
            "XDG_CONFIG_HOME": str(home / ".config"),
            "GIT_CONFIG_NOSYSTEM": "1",
            "FIXTURE_ROOT": str(self.root),
        }
        for args in [("init", "-q"), ("remote", "add", "origin", f"git@github.com:{REPO}.git")]:
            subprocess.run(["git", *args], cwd=self.checkout, env=self.env, check=True, capture_output=True)
        self.responses = {}
        self.data(api(PULLS), [[PR]])
        self.data(api(status_path(HEAD)), [{"sha": HEAD, "statuses": [{"context": "local-ci", "state": "success"}]}])
        self.runs(RUN)
        self.data(api(JOBS), [{"jobs": [JOB]}])
        self.data(api(ANNOTATIONS), [[{"message": RUNNER_NOTE}]])
        self.data(api("pulls/1", pages=False), PR)
        self.responses[tuple(RERUN)] = {"output": ""}

    def data(self, call, payload):
        self.responses[tuple(call)] = {"output": json.dumps(payload)}

    def error(self, call, message):
        self.responses[tuple(call)] = {"error": message}

    def runs(self, *runs, workflow="ci.yml"):
        self.data(api(run_path(workflow=workflow), pages=False), {"workflow_runs": runs})

    def invoke(self, *args, exit_code=0):
        (self.root / "fixtures.json").write_text(json.dumps(list(self.responses.items())), encoding="utf-8")
        log = self.root / "calls.jsonl"
        log.write_text("", encoding="utf-8")
        result = subprocess.run([sys.executable, str(self.script), "--once", *args],
                                cwd=self.root, env=self.env, capture_output=True, text=True)
        self.calls = [json.loads(line) for line in log.read_text(encoding="utf-8").splitlines()]
        report = result.stdout + result.stderr
        self.assertEqual(result.returncode, exit_code, report)
        self.assertNotIn("unexpected gh request", report)
        return report

    def test_no_runner_is_dry_run_by_default_and_can_apply(self):
        self.assertIn("would rerun", self.invoke())
        self.assertNotIn(RERUN, self.calls)
        self.assertFalse(self.state.exists())
        self.assertIn("rerun request 1 accepted", self.invoke("--apply"))
        self.assertIn(RERUN, self.calls)
        self.assertIn("backoff", self.invoke("--apply"))
        self.assertNotIn(RERUN, self.calls)

    def test_first_capacity_retry_waits_five_minutes(self):
        self.runs(dict(RUN, updated_at=datetime.now(timezone.utc).isoformat()))
        self.assertIn("backoff", self.invoke("--apply"))
        self.assertNotIn(RERUN, self.calls)

    def test_capacity_log_when_no_annotation(self):
        self.data(api(ANNOTATIONS), [[]])
        self.responses[tuple(LOG)] = {"output": RUNNER_NOTE}
        self.assertIn("capacity", self.invoke("--dry-run"))
        self.assertIn(LOG, self.calls)
        self.assertNotIn(RERUN, self.calls)

    def test_no_runner_on_failure_conclusion_and_other_job_succeeded(self):
        self.runs(dict(RUN, conclusion="failure"))
        self.data(api(JOBS), [{"jobs": [dict(JOB, id=789, conclusion="success"), JOB]}])
        self.assertIn("rerun request 1 accepted", self.invoke("--apply"))

    def test_real_failure_mixed_failure_and_partial_cancel_are_not_retried(self):
        failed = dict(JOB, id=567, conclusion="failure", steps=[{"number": 1}])
        for jobs, expected in [([failed], "real failure"), ([JOB, failed], "real failure"),
                               ([JOB, dict(JOB, id=678, steps=[{"number": 1}])], "after steps ran")]:
            with self.subTest(jobs=jobs):
                self.data(api(JOBS), [{"jobs": jobs}])
                self.assertIn(expected, self.invoke("--apply"))
                self.assertNotIn(RERUN, self.calls)

    def test_manual_cancel_and_unavailable_logs_are_not_capacity(self):
        self.data(api(ANNOTATIONS), [[]])
        self.error(LOG, "log not found")
        report = self.invoke("--apply")
        self.assertIn("without runner-acquisition evidence", report)
        self.assertIn("log not found", report)
        self.assertNotIn(RERUN, self.calls)

    def test_manual_cancel_annotation_takes_precedence_over_capacity_message(self):
        self.data(api(ANNOTATIONS), [[{"message": "The run was canceled by @example-operator."},
                                      {"message": RUNNER_NOTE}]])
        self.assertIn("no auto-retry", self.invoke("--apply"))
        self.assertNotIn(LOG, self.calls)
        self.assertNotIn(RERUN, self.calls)

    def test_all_cancelled_jobs_need_capacity_evidence(self):
        other_id = 567
        self.data(api(JOBS), [{"jobs": [JOB]}, {"jobs": [dict(JOB, id=other_id)]}])
        self.data(api(f"check-runs/{other_id}/annotations?per_page=100"), [[{"message": "Manually cancelled"}]])
        self.responses[tuple(LOG[:-2] + [str(other_id), "--log"])] = {"output": "Cancelled"}
        self.assertIn("no auto-retry", self.invoke("--apply"))
        self.assertNotIn(RERUN, self.calls)

    def test_hung_run_is_flagged_not_retried(self):
        self.runs(dict(RUN, status="in_progress", conclusion=None))
        self.assertIn("possibly hung", self.invoke("--apply"))
        self.assertNotIn(api(JOBS), self.calls)
        self.assertNotIn(RERUN, self.calls)

    def test_api_error_is_not_missing_data(self):
        for call in [api(PULLS), api(status_path(HEAD)), api(run_path(), pages=False), api(JOBS)]:
            with self.subTest(call=call):
                key = tuple(call)
                before = self.responses[key]
                self.error(call, "HTTP 503 from GitHub")
                self.assertIn("HTTP 503 from GitHub", self.invoke("--apply", exit_code=1))
                self.assertNotIn(RERUN, self.calls)
                self.responses[key] = before

    def test_label_without_status_and_status_left_on_old_head(self):
        self.data(api(status_path(HEAD)), [{"sha": HEAD, "statuses": []}])
        self.assertIn("no successful local-ci status", self.invoke("--apply"))
        self.assertNotIn(api(run_path(), pages=False), self.calls)
        self.data(api(PULLS), [[dict(PR, head={"sha": NEW_HEAD})]])
        self.data(api(status_path(NEW_HEAD)), [{"sha": HEAD, "statuses": [{"context": "local-ci", "state": "success"}]}])
        self.assertIn("no successful local-ci status", self.invoke("--apply"))
        self.assertNotIn(api(status_path(HEAD)), self.calls)
        self.assertNotIn(RERUN, self.calls)

    def test_uses_latest_run_of_selected_workflow_and_head(self):
        label = "alternate-label"
        self.data(api(PULLS), [[dict(PR, labels=[{"name": label}])]])
        self.runs(RUN, dict(RUN, id=99, conclusion="success"), workflow="alternate.yml")
        report = self.invoke("--label", label, "--workflow", "alternate.yml")
        self.assertNotIn("hosted green", report)
        self.assertIn(api(run_path(workflow="alternate.yml"), pages=False), self.calls)
        self.runs(dict(RUN, conclusion="success"), workflow="alternate.yml")
        self.assertIn("hosted green", self.invoke("--label", label, "--workflow", "alternate.yml"))
        self.assertNotIn(api(JOBS), self.calls)

    def test_new_push_just_before_rerun_blocks_it(self):
        self.data(api("pulls/1", pages=False), dict(PR, head={"sha": NEW_HEAD}))
        self.assertIn("evidence changed", self.invoke("--apply"))
        self.assertNotIn(RERUN, self.calls)

    def test_rerun_errors_back_off_and_rerun_limit_reports_new_run(self):
        self.error(RERUN, "API rate limit exceeded")
        self.assertIn("API rate limit exceeded", self.invoke("--apply", exit_code=1))
        self.assertIn("backoff", self.invoke("--apply"))
        self.assertNotIn(RERUN, self.calls)
        self.state.unlink()
        self.error(RERUN, "This run has already reached the maximum number of rerun attempts")
        self.assertIn("close and reopen", self.invoke("--apply", exit_code=1))
        self.assertIn("budget exhausted", self.invoke("--apply"))
        self.assertNotIn(RERUN, self.calls)

    def test_documented_limit_counts_reruns_not_the_original_attempt(self):
        self.runs(dict(RUN, run_attempt=51))
        self.data(api(JOBS.replace("/attempts/1/", "/attempts/51/")), [{"jobs": [JOB]}])
        self.assertIn("budget exhausted", self.invoke("--apply"))
        self.assertNotIn(RERUN, self.calls)

    def test_another_instance_holds_lock(self):
        with (self.cache / "waiter.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertIn("holds the lock", self.invoke("--apply", exit_code=1))
        self.assertEqual(self.calls, [])


if __name__ == "__main__":
    unittest.main()
