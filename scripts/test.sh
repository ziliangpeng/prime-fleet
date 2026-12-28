#!/bin/bash
# Unit tests. Works with only Xcode Command Line Tools: Swift Testing lives outside
# the default framework search path there, so we pass extra -F / -rpath flags.
# All Swift test arguments are forwarded. For live, unvalidated output, use
# `scripts/test.sh --raw ...`. Subset selection: `--filter`
# takes a bare suite or test name, or a regex fragment, e.g.
# `--filter MarkdownTests`, `--filter statusLineTokenUnits`,
# `--filter 'tableRows.*Escaped'` (the matcher is case-sensitive; the
# lowercase `escaped` spelling matches no test). The XCTest-style
# `<target>.<suite>`, `<suite>/<test>` and `<suite>.<test>` forms silently
# match NO Swift Testing test on this toolchain (issues #61, #11), so they
# are normalized to the name the matcher accepts (the suite name resp. the
# test name).
set -euo pipefail
cd "$(dirname "$0")/.."

# Translate the XCTest-style filter habits into what `swift test --filter`
# accepts for Swift Testing tests.
normalize_filter() {
    local value="$1"
    value="${value#FleetCoreTests.}"
    value="${value#PrimeFleet.}"
    if [[ "$value" == */* ]]; then
        value="${value##*/}"
    elif [[ "$value" == *Tests.* ]]; then
        # <suite>.<test> (for example MarkdownTests.tableRows): keep the test name.
        value="${value##*Tests.}"
    fi
    # A bare `Suite/` (trailing slash, no test name) would normalize to the
    # empty string, which `swift test --filter` rejects; fall back to the
    # suite name (issue #73).
    if [[ -z "$value" ]]; then
        value="${1%/}"
    fi
    printf '%s' "$value"
}

raw=0
if [[ "${1:-}" == --raw ]]; then
    raw=1
    shift
fi
# Only unambiguous queries skip the gate: options such as -Xswiftc can
# consume a help-like token without making it a SwiftPM query.
case "${1:-}" in
    list|last) raw=1 ;;
esac
if [[ "$#" == 1 ]]; then
    case "$1" in
        -h|--help|-help|--version|-l|--list-tests|--show-codecov-path|--show-code-coverage-path|--show-coverage-path)
            raw=1 ;;
    esac
fi

args=()
filter_next=0
for arg in "$@"; do
    if [[ "$filter_next" == 1 ]]; then
        args+=("--filter" "$(normalize_filter "$arg")")
        filter_next=0
    elif [[ "$arg" == "--filter" ]]; then
        filter_next=1
    elif [[ "$arg" == --filter=* ]]; then
        args+=("--filter=$(normalize_filter "${arg#--filter=}")")
    else
        case "$arg" in
            --event-stream-output-path|--event-stream-output-path=*|--experimental-event-stream-output|--experimental-event-stream-output=*|--event-stream-version|--event-stream-version=*|--experimental-event-stream-version|--experimental-event-stream-version=*)
                if [[ "$raw" == 0 ]]; then
                    printf '%s\n' 'Use scripts/test.sh --raw to supply your own Swift Testing event stream options.' >&2
                    exit 1
                fi ;;
        esac
        args+=("$arg")
    fi
done
if [[ "$filter_next" == 1 ]]; then
    args+=("--filter")
fi

# Full Xcode is selected when the developer directory ends in Contents/Developer;
# anything else is Command Line Tools (wherever it is installed) and needs the
# extra framework paths — an exact path match would miss a relocated CLT.
DEV_DIR="$(xcode-select -p)"
command=(swift test)
if [[ "$DEV_DIR" != */Contents/Developer ]]; then
    FW="$DEV_DIR/Library/Developer/Frameworks"
    LIB="$DEV_DIR/Library/Developer/usr/lib"
    command+=(
        -Xswiftc -F"$FW"
        -Xlinker -F"$FW"
        -Xlinker -rpath -Xlinker "$FW"
        -Xlinker -rpath -Xlinker "$LIB"
    )
fi
command+=( ${args[@]+"${args[@]}"} )
if [[ "$raw" == 1 ]]; then
    exec "${command[@]}"
fi

# SwiftPM, its event writer, and validation run without a caller pipe in their
# output path. Keep the original stdin available to SwiftPM.
exec python3 - "${command[@]}" 3<&0 <<'PYTHON'
from collections import Counter
import json
import os
from pathlib import Path
import re
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time


def abort(reason):
    print(f"TEST RUN ABORTED ({reason}) — results incomplete", file=sys.stderr)
    sys.exit(1)


received = None
runner = None


def interrupted(signum, _frame):
    global received
    received = received or signum
    if runner is not None and runner.returncode is None:
        try:
            os.killpg(runner.pid, signum)
        except (ProcessLookupError, PermissionError):
            # A group of zombies can refuse the signal; the session reap
            # below still handles any live member.
            pass


def session_members():
    """Live pids still in the runner's session.

    The runner started with its own session, so members are exactly its
    descendants that did not start a session of their own — including
    ones already reparented after the runner died, which a parent-pointer
    walk can no longer find (#494). The scan is live and only ever used
    within seconds of the runner's death, before its pid can be reused as
    a new session leader.
    """
    if runner is None:
        return []
    try:
        listing = subprocess.run(
            ["ps", "-ax", "-o", "pid=,state="], stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, timeout=5, check=False,
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return []
    members = []
    for line in listing.decode("ascii", "replace").splitlines():
        parts = line.split()
        if len(parts) != 2:
            continue
        try:
            pid, state = int(parts[0]), parts[1]
        except ValueError:
            continue
        if state.startswith("Z"):
            continue  # A zombie holds no pipe or lock and is about to be reaped.
        try:
            if os.getsid(pid) == runner.pid:
                members.append(pid)
        except OSError:
            pass
    return members


def reap_session():
    """Stop everything left in the runner's session: TERM, a grace period,
    then KILL. Processes in other sessions (other lanes' runs, callers) are
    never touched; only a descendant that started its own session escapes.
    Naturally idempotent: an empty (or no longer discoverable) session
    returns at once, and a failed scan simply tries again on the next call —
    a one-shot flag would let a single failed `ps` disable the reap for the
    whole run.
    """
    if runner is None:
        return
    members = session_members()
    if not members:
        return
    print(f"wrapper: stopping {len(members)} leftover test process(es) in the runner's session", file=sys.stderr)
    for pid in members:
        try:
            os.kill(pid, signal.SIGTERM)
        except OSError:
            pass
    deadline = time.monotonic() + 2.0
    while time.monotonic() < deadline and session_members():
        time.sleep(0.1)
    for pid in session_members():
        try:
            os.kill(pid, signal.SIGKILL)
        except OSError:
            pass


for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
    signal.signal(sig, interrupted)
# Turn a local file-size limit into a checked write error, not a signal exit.
signal.signal(signal.SIGXFSZ, signal.SIG_IGN)


def run(work):
    global runner
    console = work / "console.log"
    events = work / "events.jsonl"
    capture_error = None
    try:
        with console.open("wb", buffering=0) as output:
            if received is not None:
                abort(f"signal {received}")
            # Keep SwiftPM in its own process group so a signal at the wrapper
            # or its terminal reaches SwiftPM exactly once.
            runner = subprocess.Popen(
                [*sys.argv[1:], "--event-stream-output-path", str(events), "--event-stream-version", "0"],
                stdin=3, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True,
            )
            if received is not None:
                interrupted(received, None)
            # Keep draining even after a local write failure. The caller never
            # owns this read end, and a full disk cannot strand SwiftPM in it.
            # The wait between reads is bounded so the run can also be torn
            # down mid-drain: a descendant that inherited this pipe and
            # ignores TERM would otherwise hold it open forever and the reap
            # below would never run (#494).
            with runner.stdout as stream:
                descriptor = stream.fileno()
                runner_died = None
                while True:
                    readable, _, _ = select.select([descriptor], [], [], 0.2)
                    if readable:
                        chunk = stream.read1(64 * 1024)
                        if not chunk:
                            break
                        if capture_error is None:
                            try:
                                if output.write(chunk) != len(chunk):
                                    raise OSError("short write to console log")
                            except OSError as exc:
                                capture_error = exc
                    if runner.poll() is not None and runner_died is None:
                        runner_died = time.monotonic()
                    if runner_died is not None:
                        # EOF normally follows the runner's exit at once; a
                        # pipe still held a second later means a descendant
                        # (or an outside-session process) kept it.
                        if time.monotonic() - runner_died > 1.0:
                            reap_session()
                        if time.monotonic() - runner_died > 5.0:
                            break  # Something outside the runner's session holds the pipe.
                    elif received is not None:
                        reap_session()
            # EOF does not prove the runner exited: a runner that closed its
            # output but ignores TERM must not strand an interrupt in an
            # unbounded wait. Keep the interrupt able to escalate.
            while runner.poll() is None:
                if received is not None:
                    reap_session()
                time.sleep(0.05)
            status = runner.returncode
            # Anything still alive in the runner's session after the run is a
            # leftover by definition: TERM, then KILL, so no test helper
            # outlives the run. Harmless (and instant) when the session is
            # already empty.
            reap_session()
    except OSError as exc:
        abort(f"cannot capture SwiftPM console: {exc}")
    if capture_error is not None and received is None:
        abort(f"cannot capture SwiftPM console: {capture_error}")

    # SwiftPM can report a signalled helper with its own ordinary status 1.
    # This diagnostic may be interleaved with another output line.
    helper_signal = re.search(
        rb"error: Process '[^\n]*' exited with unexpected signal code (\d+)\b",
        console.read_bytes(),
    )
    signum = -status if status < 0 else status - 128 if status > 128 else None
    if signum is None and helper_signal:
        signum = int(helper_signal[1])

    # Replay only when SwiftPM has exited. A consumer can close its pipe without
    # killing the runner, and stderr can still report what happened.
    replay_failed = False
    try:
        with console.open("rb") as output:
            shutil.copyfileobj(output, sys.stdout.buffer)
            sys.stdout.buffer.flush()
    except BrokenPipeError:
        with open(os.devnull, "wb") as sink:
            os.dup2(sink.fileno(), sys.stdout.fileno())
        replay_failed = True
    return events, status, signum, replay_failed


def validate(events, status, signum):
    definitions = {}
    starts, ends, skips = Counter(), Counter(), Counter()
    active_cases = {}
    run_started, summary = False, None
    problem = None
    try:
        with events.open(encoding="utf-8") as records:
            for line in records:
                record = json.loads(line)
                event = record["payload"]
                kind = event["kind"]
                if record["version"] != 0:
                    raise ValueError("unexpected event stream version")
                if record["kind"] == "test":
                    definitions[event["id"]] = event
                    continue
                if record["kind"] != "event":
                    raise ValueError("unexpected record type")
                if kind == "runStarted":
                    if run_started:
                        raise ValueError("duplicate run start")
                    run_started = True
                    continue
                if kind not in {"runEnded", "testStarted", "testEnded", "testSkipped",
                                "testCaseStarted", "testCaseEnded"}:
                    continue
                if not run_started or summary is not None:
                    raise ValueError(f"{kind} outside the active run")
                if kind == "runEnded":
                    summary = event["messages"][0]["text"]
                    if not isinstance(summary, str):
                        raise ValueError("invalid final summary")
                    continue
                test_id = event["testID"]
                definition = definitions[test_id]
                if definition["kind"] not in {"function", "suite"}:
                    raise ValueError("invalid test or suite definition")
                if kind == "testStarted":
                    if test_id in active_cases:
                        raise ValueError("test or suite started twice without finishing")
                    active_cases[test_id] = (Counter(), Counter())
                    starts[test_id] += 1
                elif kind == "testSkipped":
                    if test_id in active_cases:
                        raise ValueError("active test or suite was reported as skipped")
                    skips[test_id] += 1
                elif test_id not in active_cases:
                    raise ValueError(f"{kind} without an active test or suite")
                elif kind == "testEnded":
                    case_starts, case_ends = active_cases.pop(test_id)
                    # v0 uses underscore-prefixed fields for parameter cases.
                    # Older toolchains can give multiple arguments the same ID.
                    declared = definition.get("_testCases")
                    if case_starts != case_ends or (
                        declared is not None and case_starts != Counter(case["id"] for case in declared)
                    ):
                        raise ValueError("parameterized test case events do not match")
                    ends[test_id] += 1
                else:
                    case_starts, case_ends = active_cases[test_id]
                    case_id = event["_testCase"]["id"]
                    if kind == "testCaseStarted":
                        case_starts[case_id] += 1
                    elif case_ends[case_id] < case_starts[case_id]:
                        case_ends[case_id] += 1
                    else:
                        raise ValueError(f"unexpected {kind} order")
    except (OSError, ValueError, KeyError, IndexError, TypeError) as exc:
        problem = f"missing or invalid Swift Testing event stream: {exc}"

    counts = {}
    for kind, label in (("function", "Tests"), ("suite", "Suites")):
        started, finished, skipped = (
            sum(n for test_id, n in counter.items() if definitions[test_id]["kind"] == kind)
            for counter in (starts, ends, skips)
        )
        counts[kind] = (started, skipped)
        print(f"{label}: started {started}, finished {finished}, skipped {skipped}", file=sys.stderr)

    if received is not None or signum is not None:
        abort(f"signal {received or signum}")
    if problem:
        abort(problem)
    if summary is None:
        abort(f"missing Swift Testing final summary, swift test exit {status}")
    # Swift 6.0 did not include a suite count in this line; later versions do.
    match = re.fullmatch(r"Test run with (\d+) tests?(?: in (\d+) suites?)? (passed|failed) after .+\.", summary)
    if not match:
        abort("unrecognized Swift Testing final summary")
    if active_cases:
        abort("started and finished test or suite events do not match")
    if int(match[1]) != sum(counts["function"]) or (
        match[2] is not None and int(match[2]) != sum(counts["suite"])
    ):
        abort("final summary and lifecycle event counts do not match")
    if not counts["function"][0]:
        abort("no Swift Testing tests ran; check the test filter")
    if (match[3] == "passed") != (status == 0):
        abort(f"final summary and swift test exit {status} disagree")
    print(f"Swift Testing verdict: {summary}", file=sys.stderr)


try:
    with tempfile.TemporaryDirectory(prefix="primefleet-tests.") as directory:
        events, status, signum, replay_failed = run(Path(directory))
        validate(events, status, signum)
except OSError as exc:
    abort(f"cannot manage SwiftPM logs: {exc}")
if received is not None:
    abort(f"signal {received}")
sys.exit(1 if status or replay_failed else 0)
PYTHON
