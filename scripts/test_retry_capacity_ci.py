#!/usr/bin/env python3
"""Run the capacity-retry helper with a fake gh on PATH."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("retry_capacity_ci.py")
REPO = "example-owner/example-repo"
RUN_ID = 123
JOB_ID = 234
RUNNER_NOTE = "The job was not acquired by Runner of type hosted."
RUN = {"id": RUN_ID, "run_attempt": 1, "status": "completed", "conclusion": "failure"}
JOB = {"id": JOB_ID, "status": "completed", "conclusion": "cancelled", "steps": []}
RUN_PATH = f"actions/runs/{RUN_ID}"
JOBS = f"actions/runs/{RUN_ID}/attempts/1/jobs?per_page=100"
ANNOTATIONS = f"check-runs/{JOB_ID}/annotations?per_page=100"
RERUN = ["api", "--hostname", "github.com", "--method", "POST",
         f"repos/{REPO}/actions/runs/{RUN_ID}/rerun-failed-jobs"]
LOG = ["run", "view", "--repo", f"github.com/{REPO}", "--job", str(JOB_ID), "--log"]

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


def api(path, pages=False, method=None):
    call = ["api", "--hostname", "github.com"]
    if method:
        call += ["--method", method]
    if pages:
        call += ["--paginate", "--slurp"]
    call.append(f"repos/{REPO}/{path}")
    return call


class RetryTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.script = self.root / SCRIPT.name
        shutil.copyfile(SCRIPT, self.script)
        fake = self.root / "gh"
        fake.write_text(f"#!/usr/bin/env python3\n{FAKE_GH}", encoding="utf-8")
        fake.chmod(0o700)
        self.env = {
            "PATH": str(self.root) + os.pathsep + os.environ.get("PATH", os.defpath),
            "FIXTURE_ROOT": str(self.root),
        }
        self.responses = {}
        self.data(api(RUN_PATH), RUN)
        self.data(api(JOBS, pages=True), [{"jobs": [JOB]}])
        self.data(api(ANNOTATIONS, pages=True), [[{"message": RUNNER_NOTE}]])
        self.responses[tuple(RERUN)] = {"output": ""}

    def data(self, call, payload):
        self.responses[tuple(call)] = {"output": json.dumps(payload)}

    def error(self, call, message):
        self.responses[tuple(call)] = {"error": message}

    def invoke(self, *args, exit_code=0):
        (self.root / "fixtures.json").write_text(json.dumps(list(self.responses.items())), encoding="utf-8")
        log = self.root / "calls.jsonl"
        log.write_text("", encoding="utf-8")
        result = subprocess.run(
            [sys.executable, str(self.script), "--repo", REPO, "--run-id", str(RUN_ID),
             "--no-sleep", *args],
            env=self.env, capture_output=True, text=True,
        )
        self.calls = [json.loads(line) for line in log.read_text(encoding="utf-8").splitlines()]
        report = result.stdout + result.stderr
        self.assertEqual(result.returncode, exit_code, report)
        self.assertNotIn("unexpected gh request", report)
        return report

    def test_capacity_cancellation_requests_rerun(self):
        report = self.invoke()
        self.assertIn("rerun requested", report)
        self.assertIn(RERUN, self.calls)

    def test_successful_hygiene_does_not_block_capacity_retry(self):
        hygiene = dict(JOB, id=789, conclusion="success", steps=[{"number": 1}])
        self.data(api(JOBS, pages=True), [{"jobs": [hygiene, JOB]}])
        self.assertIn("rerun requested", self.invoke())
        self.assertIn(RERUN, self.calls)

    def test_success_is_left_alone(self):
        self.data(api(RUN_PATH), dict(RUN, conclusion="success"))
        report = self.invoke()
        self.assertIn("hosted green", report)
        self.assertNotIn(RERUN, self.calls)

    def test_real_failure_mixed_failure_and_partial_cancel_are_not_retried(self):
        failed = dict(JOB, id=567, conclusion="failure", steps=[{"number": 1}])
        for jobs, expected in [([failed], "real failure"), ([JOB, failed], "real failure"),
                               ([JOB, dict(JOB, id=678, steps=[{"number": 1}])], "after steps ran")]:
            with self.subTest(jobs=jobs):
                self.data(api(JOBS, pages=True), [{"jobs": jobs}])
                self.assertIn(expected, self.invoke())
                self.assertNotIn(RERUN, self.calls)

    def test_manual_cancel_and_unavailable_logs_are_not_capacity(self):
        self.data(api(ANNOTATIONS, pages=True), [[]])
        self.error(LOG, "log not found")
        report = self.invoke()
        self.assertIn("without runner-acquisition evidence", report)
        self.assertIn("log not found", report)
        self.assertNotIn(RERUN, self.calls)

    def test_manual_cancel_annotation_takes_precedence_over_capacity_message(self):
        self.data(api(ANNOTATIONS, pages=True), [[{"message": "The run was canceled by @example-operator."},
                                                  {"message": RUNNER_NOTE}]])
        self.assertIn("no auto-retry", self.invoke())
        self.assertNotIn(LOG, self.calls)
        self.assertNotIn(RERUN, self.calls)

    def test_capacity_log_when_no_annotation(self):
        self.data(api(ANNOTATIONS, pages=True), [[]])
        self.responses[tuple(LOG)] = {"output": RUNNER_NOTE}
        self.assertIn("rerun requested", self.invoke())
        self.assertIn(LOG, self.calls)
        self.assertIn(RERUN, self.calls)

    def test_exhausted_attempts_fail_without_rerun(self):
        self.data(api(RUN_PATH), dict(RUN, run_attempt=5))
        self.data(api(f"actions/runs/{RUN_ID}/attempts/5/jobs?per_page=100", pages=True),
                  [{"jobs": [JOB]}])
        report = self.invoke(exit_code=1)
        self.assertIn("retries exhausted", report)
        self.assertNotIn(RERUN, self.calls)

    def test_changed_run_evidence_skips_rerun(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("retry_capacity_ci", SCRIPT)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)

        class Fake:
            def __init__(self):
                self.reads = 0
                self.reruns = 0

            def run(self, run_id):
                self.reads += 1
                if self.reads == 1:
                    return dict(RUN)
                return dict(RUN, run_attempt=2, status="in_progress", conclusion=None)

            def jobs(self, run):
                return [JOB]

            def capacity_evidence(self, job_id):
                return True

            def rerun_failed(self, run_id):
                self.reruns += 1

        fake = Fake()
        message, code = module.retry_run(fake, RUN_ID, sleep=False, sleeper=lambda _: None)
        self.assertEqual(code, 0)
        self.assertIn("run evidence changed", message)
        self.assertEqual(fake.reruns, 0)

    def test_api_error_fails_the_helper(self):
        self.error(api(RUN_PATH), "HTTP 503 from GitHub")
        report = self.invoke(exit_code=1)
        self.assertIn("HTTP 503 from GitHub", report)
        self.assertNotIn(RERUN, self.calls)


if __name__ == "__main__":
    unittest.main()
