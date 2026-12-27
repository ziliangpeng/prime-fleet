#!/usr/bin/env python3
"""Hermetic checks for scripts/test.sh (no Swift or Xcode required)."""
import json
import os
from pathlib import Path
import resource
import shlex
import signal
import subprocess
import sys
import tempfile
import time
import unittest

SCRIPT = Path(__file__).resolve().with_name("test.sh")

FAKE_SWIFT = r'''import json
import os
from pathlib import Path
import resource
import signal
import stat
import sys

args = sys.argv[1:]
Path(os.environ["FAKE_ARGS"]).write_text(json.dumps(args))
if "--event-stream-output-path" not in args:
    print("raw output")
    sys.exit(0)

assert stat.S_ISFIFO(os.fstat(1).st_mode) and stat.S_ISFIFO(os.fstat(2).st_mode)
assert os.fstat(1).st_ino == os.fstat(2).st_ino
assert args[args.index("--event-stream-version") + 1] == "0"
path = Path(args[args.index("--event-stream-output-path") + 1])
mode = os.environ["FAKE_MODE"]
records = []

def add(record_kind, kind, **data):
    records.append({"version": 0, "kind": record_kind, "payload": {"kind": kind, **data}})

if mode == "no-tests":
    add("event", "runStarted")
    add("event", "runEnded", messages=[{"text": "Test run with 0 tests in 0 suites passed after 0.01 seconds."}])
    path.write_text("".join(json.dumps(record) + "\n" for record in records))
    sys.exit(0)

case_ids = ("alpha", "alpha") if mode == "swift-6.0" else ("alpha", "beta")
add("test", "suite", id="FakeTests")
add("test", "function", id="FakeTests/example()", isParameterized=True,
    _testCases=[{"id": case_id} for case_id in case_ids])
add("test", "function", id="FakeTests/disabled()")
add("event", "runStarted")
add("event", "testStarted", testID="FakeTests")
add("event", "testStarted", testID="FakeTests/example()")
if mode not in {"signal", "helper-signal", "no-summary"}:
    for case_id in case_ids:
        if mode == "missing-case" and case_id == "beta":
            continue
        add("event", "testCaseStarted", testID="FakeTests/example()", _testCase={"id": case_id})
        if mode != "partial-case" or case_id == "alpha":
            add("event", "testCaseEnded", testID="FakeTests/example()", _testCase={"id": case_id})
    add("event", "testEnded", testID="FakeTests/disabled()" if mode == "wrong-test" else "FakeTests/example()")
    add("event", "testEnded", testID="FakeTests")
    add("event", "testSkipped", testID="FakeTests/disabled()")
    verdict = "failed" if mode == "test-failure" else "passed"
    total = 3 if mode == "wrong-count" else 2
    suite_count = {"swift-6.0": "", "wrong-suite-count": " in 2 suites"}.get(mode, " in 1 suite")
    add("event", "runEnded", messages=[{"text": f"Test run with {total} tests{suite_count} {verdict} after 0.01 seconds."}])
if mode == "early-summary":
    records.insert(4, records.pop())
if mode == "early-end":
    records.insert(5, records.pop(10))
event_text = "".join(json.dumps(record) + "\n" for record in records)
if mode == "corrupt-event-file":
    event_text += '{"kind":\n'
path.write_text(event_text)
if mode == "wait-for-interrupt":
    # Exit 0 on SIGINT, but only after producing its otherwise-valid result.
    def finish(_signum, _frame):
        Path(os.environ["FAKE_READY"] + ".interrupted").touch()
        sys.exit(0)

    signal.signal(signal.SIGINT, finish)
    signal.signal(signal.SIGTERM, finish)
    Path(os.environ["FAKE_READY"]).touch()
    signal.pause()
# Deliberately omit the console event lines. SwiftPM's console relay can lose
# chunks; the separate event file is the source of truth for counts and verdict.
if mode == "child-size-limit":
    limit = resource.getrlimit(resource.RLIMIT_FSIZE)
    resource.setrlimit(resource.RLIMIT_FSIZE, (1, limit[1]))
    try:
        assert os.write(1, b"fake message exceeds child file size limit\n") > 1
    finally:
        resource.setrlimit(resource.RLIMIT_FSIZE, limit)
if mode == "spool-size-limit":
    # Exceed the wrapper's inherited limit, but only through the console pipe.
    # This marker proves the wrapper kept draining after the short write.
    print("x" * (1024 * 1024), flush=True)
    Path(os.environ["FAKE_READY"]).touch()
print("fake console output", flush=True)
if mode == "no-summary":
    print("✔ Test run with 1 test in 1 suite passed after 0.01 seconds.")
if mode == "signal":
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)
    os.kill(os.getpid(), signal.SIGPIPE)
if mode == "helper-signal":
    print("partial lineerror: Process 'swiftpm-testing-helper --test-bundle-path example' exited with unexpected signal code 13")
if mode in {"helper-signal", "test-failure", "wrong-status"}:
    sys.exit(1)
'''


class TestRigTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.args_file = self.root / "args.json"
        self.spool = self.root / "tmp dir"
        self.spool.mkdir()
        self.env = {
            "PATH": f"{self.bin}:{os.defpath}",
            "TMPDIR": str(self.spool),
            "FAKE_ARGS": str(self.args_file),
            "FAKE_READY": str(self.root / "ready"),
        }
        self.fake_tool("swift", f"#!{sys.executable}\n" + FAKE_SWIFT)
        self.fake_tool("xcode-select", '#!/bin/bash\nprintf \'%s\\n\' "$FAKE_DEVELOPER"\n')
        self.fake_tool("python3", f'#!/bin/bash\nexec {shlex.quote(sys.executable)} "$@"\n')

    def fake_tool(self, name, content):
        path = self.bin / name
        path.write_text(content, encoding="utf-8")
        path.chmod(0o755)

    def run_rig(self, mode, *args, developer="/fake/Toolchain", file_limit=None):
        def set_file_limit():
            resource.setrlimit(resource.RLIMIT_FSIZE, (file_limit, resource.RLIM_INFINITY))

        result = subprocess.run([str(SCRIPT), *args], env={
            **self.env, "FAKE_MODE": mode, "FAKE_DEVELOPER": developer,
        }, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, encoding="utf-8", timeout=10,
            preexec_fn=set_file_limit if file_limit is not None else None)
        self.assertEqual(list(self.spool.iterdir()), [], result.stdout)
        return result.returncode, result.stdout, json.loads(self.args_file.read_text())

    def test_success_reports_counts_and_forwards_normalized_filters_with_clt_flags(self):
        status, output, args = self.run_rig("pass", "--filter", "FleetCoreTests.FakeTests/example",
                                            "--filter=FakeTests.other", "--skip-build")
        self.assertEqual(status, 0, output)
        self.assertIn("Tests: started 1, finished 1, skipped 1", output)
        self.assertIn("Suites: started 1, finished 1, skipped 0", output)
        self.assertIn("Swift Testing verdict:", output)
        fw = "/fake/Toolchain/Library/Developer/Frameworks"
        lib = "/fake/Toolchain/Library/Developer/usr/lib"
        self.assertEqual(args[:-4], ["test", "-Xswiftc", f"-F{fw}", "-Xlinker", f"-F{fw}",
                                    "-Xlinker", "-rpath", "-Xlinker", fw, "-Xlinker", "-rpath", "-Xlinker", lib,
                                    "--filter", "example", "--filter=other", "--skip-build"])

    def test_completed_failed_test_is_not_reported_as_an_abort(self):
        status, output, _ = self.run_rig("test-failure")
        self.assertEqual(status, 1, output)
        self.assertIn("failed after", output)
        self.assertNotIn("TEST RUN ABORTED", output)

    def test_closed_caller_stdout_does_not_abort_swift(self):
        with subprocess.Popen([str(SCRIPT)], env={
            **self.env, "FAKE_MODE": "pass", "FAKE_DEVELOPER": "/fake/Toolchain",
        }, stdout=subprocess.PIPE, stderr=subprocess.PIPE, encoding="utf-8") as process:
            process.stdout.close()
            process.stdout = None
            _, stderr = process.communicate(timeout=10)
        self.assertIn("Tests: started 1, finished 1", stderr)
        self.assertIn("Swift Testing verdict:", stderr)

    def test_console_capture_is_not_limited_by_child_and_fails_on_spool_write_error(self):
        status, output, _ = self.run_rig("child-size-limit")
        self.assertEqual(status, 0, output)
        self.assertIn("fake message exceeds child file size limit", output)

        status, output, _ = self.run_rig("spool-size-limit", file_limit=32 * 1024)
        self.assertEqual(status, 1, output)
        self.assertIn("TEST RUN ABORTED (cannot capture SwiftPM console:", output)
        self.assertTrue(Path(self.env["FAKE_READY"]).exists(), "child output was not drained")

    def test_top_level_and_helper_signal_are_both_reported(self):
        for mode in ("signal", "helper-signal"):
            with self.subTest(mode=mode):
                status, output, _ = self.run_rig(mode)
                self.assertEqual(status, 1, output)
                self.assertIn("Tests: started 1, finished 0", output)
                self.assertIn("TEST RUN ABORTED (signal 13) — results incomplete", output)

    def test_missing_summary_wrong_count_wrong_test_id_and_wrong_status_fail_closed(self):
        for mode in ("no-summary", "wrong-count", "wrong-test", "wrong-status"):
            with self.subTest(mode=mode):
                status, output, _ = self.run_rig(mode)
                self.assertEqual(status, 1, output)
                self.assertIn("TEST RUN ABORTED", output)

    def test_pid_and_group_interrupt_fail_even_if_child_exits_zero(self):
        for signum, group in ((signal.SIGINT, False), (signal.SIGINT, True), (signal.SIGTERM, False)):
            with self.subTest(signum=signum, group=group):
                ready = Path(self.env["FAKE_READY"])
                forwarded = ready.with_suffix(".interrupted")
                for marker in (ready, forwarded):
                    marker.unlink(missing_ok=True)
                with subprocess.Popen([str(SCRIPT)], env={
                    **self.env, "FAKE_MODE": "wait-for-interrupt", "FAKE_DEVELOPER": "/fake/Toolchain",
                }, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, encoding="utf-8", start_new_session=True) as process:
                    try:
                        deadline = time.monotonic() + 5
                        while not ready.exists() and process.poll() is None and time.monotonic() < deadline:
                            time.sleep(0.01)
                        self.assertTrue(ready.exists(), "fake runner did not start")
                        (os.killpg if group else os.kill)(process.pid, signum)
                        output, _ = process.communicate(timeout=5)
                    finally:
                        if process.poll() is None:
                            process.terminate()
                self.assertTrue(forwarded.exists(), output)
                self.assertEqual(process.returncode, 1, output)
                self.assertIn(f"TEST RUN ABORTED (signal {signum}) — results incomplete", output)
                self.assertNotIn("Swift Testing verdict:", output)
                self.assertEqual(list(self.spool.iterdir()), [], output)

    def test_lifecycle_events_must_be_ordered_and_include_parameter_cases(self):
        for mode in ("early-summary", "early-end", "partial-case", "missing-case"):
            with self.subTest(mode=mode):
                status, output, _ = self.run_rig(mode)
                self.assertEqual(status, 1, output)
                self.assertIn("TEST RUN ABORTED", output)
                self.assertNotIn("Swift Testing verdict:", output)

    def test_older_swift_summary_can_omit_suite_total(self):
        status, output, _ = self.run_rig("swift-6.0")
        self.assertEqual(status, 0, output)
        self.assertIn("Test run with 2 tests passed", output)

    def test_corrupt_event_file_fails_even_after_a_passing_summary(self):
        status, output, _ = self.run_rig("corrupt-event-file")
        self.assertEqual(status, 1, output)
        self.assertIn("TEST RUN ABORTED (missing or invalid Swift Testing event stream:", output)

    def test_wrong_suite_total_fails_even_with_matching_test_total(self):
        status, output, _ = self.run_rig("wrong-suite-count")
        self.assertEqual(status, 1, output)
        self.assertIn("TEST RUN ABORTED (final summary and lifecycle event counts do not match)", output)

    def test_valid_zero_test_summary_is_an_explicit_failure(self):
        status, output, _ = self.run_rig("no-tests")
        self.assertEqual(status, 1, output)
        self.assertIn("TEST RUN ABORTED (no Swift Testing tests ran", output)

    def test_compiler_flag_value_does_not_turn_test_invocation_into_help_query(self):
        command = ("--skip-build", "--filter", "NoMatchingTestName937", "-Xswiftc", "--help")
        status, output, args = self.run_rig("no-tests", *command)
        self.assertEqual(status, 1, output)
        self.assertIn("TEST RUN ABORTED (no Swift Testing tests ran", output)
        self.assertEqual(args[-9:-4], list(command))

    def test_raw_mode_and_information_queries_use_native_arguments(self):
        for command in (("--raw", "--filter=FakeTests.example"), ("--help",), ("list",)):
            with self.subTest(command=command):
                status, output, args = self.run_rig("pass", *command, developer="/fake/Xcode.app/Contents/Developer")
                self.assertEqual(status, 0, output)
                self.assertIn("raw output", output)
                expected = ["--filter=example"] if command[0] == "--raw" else list(command)
                self.assertEqual(args, ["test", *expected])


if __name__ == "__main__":
    unittest.main()
