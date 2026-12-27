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
import shutil
import signal
import subprocess
import sys
import tempfile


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
        except ProcessLookupError:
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
            with runner.stdout as stream:
                while chunk := stream.read1(64 * 1024):
                    if capture_error is None:
                        try:
                            if output.write(chunk) != len(chunk):
                                raise OSError("short write to console log")
                        except OSError as exc:
                            capture_error = exc
            status = runner.wait()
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
