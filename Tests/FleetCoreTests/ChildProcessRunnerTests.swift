import Darwin
import Dispatch
import Foundation
import Testing
@testable import FleetCore

// The tests exercise a blocking caller; keep the test and caller off the
// cooperative executor and libdispatch's worker pool so neither can starve
// the runner's owner when the full suite is executing on a small CI runner.
private func onTestThread(_ body: @escaping @Sendable () throws -> Void) async throws {
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
        Thread.detachNewThread { done.resume(with: Result { try body() }) }
    }
}

// Wait limits are failure watchdogs only. Tests order events with gates and
// advance the runner's deadline and TERM grace period on a manual clock.
private final class Observations<Value: Sendable>: @unchecked Sendable {
    private let condition = NSCondition()
    private var stored: [Value] = []

    var values: [Value] { condition.withLock { stored } }

    func append(_ value: Value) {
        condition.withLock {
            stored.append(value)
            condition.broadcast()
        }
    }

    func waitFor(_ predicate: ([Value]) -> Bool) -> Bool {
        let watchdog = Date().addingTimeInterval(5)
        return condition.withLock {
            while !predicate(stored) {
                if !condition.wait(until: watchdog) { return predicate(stored) }
            }
            return true
        }
    }
}

private final class ManualChildClock: @unchecked Sendable {
    private struct Timer {
        let due: DispatchTime
        let action: @Sendable () -> Void
    }

    private let lock = NSLock()
    let initial = DispatchTime(uptimeNanoseconds: 1_000_000_000)
    let scheduled = Observations<DispatchTime>()
    private lazy var current = initial
    private var timers: [Timer] = []

    var clock: ChildProcessRunner.Clock {
        .init(now: { self.lock.withLock { self.current } }, schedule: schedule)
    }

    private func schedule(_ due: DispatchTime, _ action: @escaping @Sendable () -> Void) {
        lock.withLock { timers.append(.init(due: due, action: action)) }
        scheduled.append(due)
    }

    func advance(_ interval: DispatchTimeInterval, fire: Bool = true) {
        let ready: [Timer] = lock.withLock {
            current = current + interval
            guard fire else { return [] }
            let ready = timers.filter { $0.due <= current }
            timers.removeAll { $0.due <= current }
            return ready
        }
        for timer in ready { timer.action() }
    }
}

private let fakeCommand = ChildProcessRunner.Command(executable: "fake-agent", arguments: [], environment: [:])

private func startRunner(
    _ runner: ChildProcessRunner, command: ChildProcessRunner.Command = fakeCommand
) -> Observations<Result<ChildProcessRunner.Output, any Error>> {
    let completion = Observations<Result<ChildProcessRunner.Output, any Error>>()
    Thread.detachNewThread { completion.append(Result { try runner.run(command) }) }
    return completion
}

private extension Observations where Value == Result<ChildProcessRunner.Output, any Error> {
    func result() throws -> Value {
        try #require(waitFor { !$0.isEmpty })
        return try #require(values.first)
    }

    func expectFailure(_ expected: ChildProcessRunner.Failure) throws {
        switch try result() {
        case .success: Issue.record("expected runner failure: \(expected)")
        case let .failure(error): #expect(error as? ChildProcessRunner.Failure == expected)
        }
    }
}

/// The real read sources still observe real pipes. The fake child owns a
/// duplicated write end for each pipe until the test explicitly closes it.
/// No synthetic PID is ever passed to the kernel.
private final class FakeStatusChild: @unchecked Sendable {
    enum Pipe: Int, CaseIterable, Sendable {
        case stdout, stderr

        var bytes: Data {
            Data((self == .stdout ? "fake stdout" : "fake stderr").utf8)
        }

        var other: Self { self == .stdout ? .stderr : .stdout }
        var floodMarker: UInt8 { self == .stdout ? 1 : 2 }
    }

    enum Probe: Equatable, Sendable {
        case running, exited(Int32), error(Int32)
    }

    enum Event: Equatable, Sendable {
        case spawn, watch, cancelWatch, close(Int32), probe(pid_t, Probe), signal(pid_t, Int32), floodDrained(Pipe)
    }

    private static let pid: pid_t = 42
    private let lock = NSLock()
    let events = Observations<Event>()
    let clock = ManualChildClock()
    let spawnGate: DispatchSemaphore?
    private let spawnError: ChildProcessRunner.Failure?
    private let fillsPipes: Bool
    private let flood: Bool
    private var writers: [Int32?] = [nil, nil]
    private var closed = Set<Int32>()
    private var owner: DispatchQueue?
    private var onExit: (@Sendable () -> Void)?
    private var nextProbeErrors: [Int32] = []
    private var exitStatus: Int32?
    private var floodRemaining: [Int32: (Pipe, Int)] = [:]

    init(
        spawnGate: DispatchSemaphore? = nil,
        spawnError: ChildProcessRunner.Failure? = nil,
        fillsPipes: Bool = true,
        flood: Bool = false
    ) {
        self.spawnGate = spawnGate
        self.spawnError = spawnError
        self.fillsPipes = fillsPipes
        self.flood = flood
    }

    var runner: ChildProcessRunner {
        var runner = ChildProcessRunner()
        runner.clock = clock.clock
        runner.calls.spawn = { _, stdout, stderr in self.spawn(stdout, stderr) }
        runner.calls.reap = reap
        runner.calls.signal = { self.events.append(.signal($0, $1)) }
        runner.calls.watchExit = { _, queue, action in self.watch(queue, action) }
        runner.calls.close = close
        if flood { runner.calls.read = readFlood }
        return runner
    }

    private func spawn(_ stdout: Int32, _ stderr: Int32) -> Result<pid_t, ChildProcessRunner.Failure> {
        events.append(.spawn)
        if let spawnGate, spawnGate.wait(timeout: .now() + .seconds(5)) != .success {
            return .failure(.system(ETIMEDOUT))
        }
        if let spawnError { return .failure(spawnError) }
        return lock.withLock {
            for (pipe, fd) in zip(Pipe.allCases, [stdout, stderr]) {
                let copy = fcntl(fd, F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
                guard copy >= 0 else { return .failure(.system(errno)) }
                writers[pipe.rawValue] = copy
                if fillsPipes, !Self.write(pipe.bytes, to: copy) { return .failure(.system(errno)) }
            }
            return .success(Self.pid)
        }
    }

    private func watch(_ queue: DispatchQueue, _ action: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        lock.withLock {
            owner = queue
            onExit = action
        }
        events.append(.watch)
        return {
            self.lock.withLock { self.onExit = nil }
            self.events.append(.cancelWatch)
        }
    }

    private func reap(_ pid: pid_t) -> Result<Int32?, ChildProcessRunner.Failure> {
        let probe: Probe = lock.withLock {
            if !nextProbeErrors.isEmpty { return .error(nextProbeErrors.removeFirst()) }
            if let exitStatus { return .exited(exitStatus) }
            return .running
        }
        events.append(.probe(pid, probe))
        switch probe {
        case .running: return .success(nil)
        case let .exited(status): return .success(status)
        case let .error(code): return .failure(.system(code))
        }
    }

    private func close(_ fd: Int32) {
        // Record double-closes without actually closing a potentially reused FD.
        if lock.withLock({ closed.insert(fd).inserted }) { _ = Darwin.close(fd) }
        events.append(.close(fd))
    }

    private static func write(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) == $0.count }
    }

    func closeWriter(_ pipe: Pipe) {
        lock.withLock {
            if let fd = writers[pipe.rawValue] { _ = Darwin.close(fd) }
            writers[pipe.rawValue] = nil
        }
    }

    func floodWriter(_ pipe: Pipe) throws {
        let wrote = lock.withLock {
            writers[pipe.rawValue].map { Self.write(Data([pipe.floodMarker]), to: $0) } ?? false
        }
        try #require(wrote)
    }

    private func readFlood(_ fd: Int32, _ buffer: UnsafeMutableRawBufferPointer) -> Result<Int, ChildProcessRunner.Failure> {
        // Read one real marker to identify the pipe, then simulate 768 KiB
        // ready on that pipe. Each stream fits by itself, but not together.
        if floodRemaining[fd] == nil {
            var marker: UInt8 = 0
            let count = Darwin.read(fd, &marker, 1)
            guard count > 0 else { return count == 0 ? .success(0) : .failure(.system(errno)) }
            floodRemaining[fd] = (marker == Pipe.stdout.floodMarker ? .stdout : .stderr, 768 * 1024)
        }
        let (pipe, remaining) = floodRemaining[fd]!
        if remaining == 0 {
            floodRemaining.removeValue(forKey: fd)
            events.append(.floodDrained(pipe))
            return .failure(.system(EAGAIN))
        }
        let count = min(buffer.count, remaining)
        _ = memset(buffer.baseAddress!, Int32(pipe.floodMarker), count)
        floodRemaining[fd] = (pipe, remaining - count)
        return .success(count)
    }

    func exit(_ status: Int32 = 0) {
        lock.withLock {
            exitStatus = status
            if let owner, let onExit { owner.async(execute: onExit) }
        }
    }

    func deliverEarlyExitEvent() {
        lock.withLock {
            if let owner, let onExit { owner.async(execute: onExit) }
        }
    }

    func becomeWaitable(status: Int32) {
        lock.withLock { exitStatus = status }
    }

    func nextReapErrors(_ errors: [Int32]) {
        lock.withLock { nextProbeErrors = errors }
    }

    func cleanup() {
        exit()
        for pipe in Pipe.allCases { closeWriter(pipe) }
        clock.advance(.seconds(11))
    }

    func waitForWatch() throws {
        try #require(events.waitFor { $0.contains(.watch) })
        try waitForOwner()
    }

    func enqueue(_ action: @escaping @Sendable () -> Void) throws {
        let queue = try #require(lock.withLock { owner })
        queue.async(execute: action)
    }

    func waitForOwner() throws {
        let reached = DispatchSemaphore(value: 0)
        try enqueue { reached.signal() }
        try #require(reached.wait(timeout: .now() + .seconds(5)) == .success)
    }

    func waitForCloseCount(_ count: Int) throws {
        try #require(events.waitFor { Self.closeFDs($0).count >= count })
    }

    private static func closeFDs(_ events: [Event]) -> [Int32] {
        events.compactMap { if case let .close(fd) = $0 { fd } else { nil } }
    }

    func expectClosedOnce() throws {
        try waitForCloseCount(4)
        if lock.withLock({ owner != nil }) { try waitForOwner() }
        let fds = Self.closeFDs(events.values)
        #expect(fds.count == 4)
        #expect(Set(fds).count == 4)
    }

    func waitForSignal(_ signal: Int32) throws {
        try #require(events.waitFor { $0.contains(.signal(Self.pid, signal)) })
    }

    func waitForKillTimer() throws {
        try #require(clock.scheduled.waitFor { $0.count == 2 })
        #expect(clock.scheduled.values.last == clock.initial + .seconds(11))
    }

    func expectSignals(_ expected: [Int32], reaped: Bool) {
        let all = events.values
        var signals: [Int32] = []
        var reaps = 0
        for (index, event) in all.enumerated() {
            switch event {
            case let .probe(pid, probe):
                #expect(pid == Self.pid)
                if case .exited = probe { reaps += 1 }
            case let .signal(pid, signal):
                #expect(pid == Self.pid)
                #expect(reaps == 0)
                #expect(index > 0 && all[index - 1] == .probe(pid, .running))
                signals.append(signal)
            default: break
            }
        }
        #expect(signals == expected)
        #expect(reaps == (reaped ? 1 : 0))
    }
}

@Suite(.serialized) struct ChildProcessRunnerTests {
    enum ExitOrder: CaseIterable, Sendable {
        case beforeEOFs, betweenEOFs, afterEOFs
    }

    @Test(arguments: ExitOrder.allCases, FakeStatusChild.Pipe.allCases)
    private func exitAndEOFOrdering(order: ExitOrder, firstPipe: FakeStatusChild.Pipe) async throws {
        try await onTestThread {
            let child = FakeStatusChild()
            defer { child.cleanup() }
            let completion = startRunner(child.runner)
            try child.waitForWatch()

            if order != .beforeEOFs {
                child.closeWriter(firstPipe)
                try child.waitForCloseCount(3)
                #expect(completion.values.isEmpty)
            }
            if order == .afterEOFs {
                child.closeWriter(firstPipe.other)
                try child.waitForCloseCount(4)
                #expect(completion.values.isEmpty)
            }
            // At least one writer is still open in the first two cases, as if a
            // descendant inherited it. The result must not depend on its EOF.
            child.exit()
            let output = try completion.result().get()
            #expect(output.stdout == FakeStatusChild.Pipe.stdout.bytes)
            #expect(output.stderr == FakeStatusChild.Pipe.stderr.bytes)
            #expect(output.status == 0)
            try child.expectClosedOnce()
            child.expectSignals([], reaped: true)
        }
    }

    @Test(arguments: [false, true])
    func earlyExitEventReprobesUntilWaitableEvenWithClosedPipes(stopping: Bool) async throws {
        try await onTestThread {
            let child = FakeStatusChild()
            defer { child.cleanup() }
            let completion = startRunner(child.runner)
            try child.waitForWatch()
            FakeStatusChild.Pipe.allCases.forEach(child.closeWriter)
            try child.expectClosedOnce()

            if stopping {
                child.clock.advance(.seconds(10))
                try completion.expectFailure(.timedOut)
                try child.waitForKillTimer()
                child.clock.advance(.seconds(1))
                try child.waitForSignal(SIGKILL)
            }

            let existingTimers = stopping ? 2 : 1
            child.deliverEarlyExitEvent()
            try #require(child.clock.scheduled.waitFor { $0.count == existingTimers + 1 })
            child.clock.advance(.milliseconds(1))
            try #require(child.clock.scheduled.waitFor { $0.count == existingTimers + 2 })
            if !stopping { #expect(completion.values.isEmpty) }
            child.becomeWaitable(status: stopping ? SIGKILL : 0)
            child.clock.advance(.milliseconds(1))
            try child.waitForOwner()
            if stopping {
                try completion.expectFailure(.timedOut)
            } else {
                let output = try completion.result().get()
                #expect(output.status == 0)
                #expect(output.stdout == FakeStatusChild.Pipe.stdout.bytes)
                #expect(output.stderr == FakeStatusChild.Pipe.stderr.bytes)
            }
            child.expectSignals(stopping ? [SIGTERM, SIGKILL] : [], reaped: true)
        }
    }

    @Test func bothEOFsCannotWinAgainstTheDeadlineWithoutExit() async throws {
        try await onTestThread {
            let child = FakeStatusChild()
            defer { child.cleanup() }
            let completion = startRunner(child.runner)
            try child.waitForWatch()
            FakeStatusChild.Pipe.allCases.forEach(child.closeWriter)
            try child.waitForCloseCount(4)
            child.clock.advance(.seconds(9))
            #expect(completion.values.isEmpty)
            #expect(child.clock.scheduled.values.first == child.clock.initial + .seconds(10))

            child.clock.advance(.seconds(1))
            try completion.expectFailure(.timedOut)
            try child.waitForSignal(SIGTERM)
            child.exit()
            try child.expectClosedOnce()
            child.expectSignals([SIGTERM], reaped: true)
        }
    }

    @Test func ownerSkipsLaunchIfDeadlinePassedBeforeItStarts() async throws {
        try await onTestThread {
            let child = FakeStatusChild()
            defer { child.cleanup() }
            var runner = child.runner
            let clock = child.clock.clock
            runner.clock.schedule = { due, callback in
                clock.schedule(due, callback)
                // Leave the deadline callback pending; only the owner can finish.
                child.clock.advance(.seconds(10), fire: false)
            }
            let completion = startRunner(runner)
            try completion.expectFailure(.timedOut)
            #expect(child.events.values.isEmpty)
        }
    }

    @Test func blockedLaunchCannotBlockDeadlineAndLateChildIsReaped() async throws {
        try await onTestThread {
            let release = DispatchSemaphore(value: 0)
            let child = FakeStatusChild(spawnGate: release)
            defer { release.signal(); child.cleanup() }
            let completion = startRunner(child.runner)
            try #require(child.events.waitFor { $0.contains(.spawn) })

            child.clock.advance(.seconds(10))
            try completion.expectFailure(.timedOut)
            #expect(child.events.values == [.spawn])
            release.signal()

            try child.waitForSignal(SIGTERM)
            child.exit()
            try child.expectClosedOnce()
            child.expectSignals([SIGTERM], reaped: true)
            try completion.expectFailure(.timedOut)
        }
    }

    @Test(arguments: [false, true])
    func exitAtCutoffCannotOverwriteTimeout(timerFiresFirst: Bool) async throws {
        try await onTestThread {
            let child = FakeStatusChild()
            defer { child.cleanup() }
            let completion = startRunner(child.runner)
            try child.waitForWatch()
            // In both orders the child becomes waitable right at the cutoff.
            // Prevent the owner from probing until both events have been queued.
            let gate = DispatchSemaphore(value: 0)
            defer { gate.signal() }
            try child.enqueue { _ = gate.wait(timeout: .now() + .seconds(5)) }
            child.clock.advance(.seconds(10), fire: timerFiresFirst)
            child.exit()
            gate.signal()
            try completion.expectFailure(.timedOut)
            child.clock.advance(.nanoseconds(0))
            try child.expectClosedOnce()
            child.expectSignals([], reaped: true)
        }
    }

    @Test func exitJustBeforeDeadlineWinsAndDoesNotSignal() async throws {
        try await onTestThread {
            let child = FakeStatusChild()
            defer { child.cleanup() }
            let completion = startRunner(child.runner)
            try child.waitForWatch()
            child.clock.advance(.milliseconds(9_999))
            child.exit()
            #expect(try completion.result().get().status == 0)
            child.clock.advance(.milliseconds(1))
            try child.expectClosedOnce()
            child.expectSignals([], reaped: true)
        }
    }

    @Test(arguments: [false, true])
    func killAfterGraceOnlyIfTermDidNotEndChild(terminatesOnTerm: Bool) async throws {
        try await onTestThread {
            let child = FakeStatusChild()
            defer { child.cleanup() }
            let completion = startRunner(child.runner)
            try child.waitForWatch()
            child.clock.advance(.seconds(10))
            try completion.expectFailure(.timedOut)
            try child.waitForSignal(SIGTERM)
            try child.waitForKillTimer()
            child.clock.advance(.milliseconds(999))
            try child.waitForOwner()
            child.expectSignals([SIGTERM], reaped: false)

            if terminatesOnTerm {
                child.exit(SIGTERM)
                try child.waitForOwner()
            }
            child.clock.advance(.milliseconds(1))
            if !terminatesOnTerm {
                try child.waitForSignal(SIGKILL)
                child.exit(SIGKILL)
            }
            try child.expectClosedOnce()
            child.expectSignals(terminatesOnTerm ? [SIGTERM] : [SIGTERM, SIGKILL], reaped: true)
        }
    }

    @Test func retriesInterruptedReapButNeverSignalsAfterECHILD() async throws {
        try await onTestThread {
            let child = FakeStatusChild(fillsPipes: false)
            defer { child.cleanup() }
            let completion = startRunner(child.runner)
            try child.waitForWatch()
            child.nextReapErrors([EINTR, ECHILD])
            child.exit()
            try completion.expectFailure(.system(ECHILD))
            child.clock.advance(.seconds(11))
            try child.expectClosedOnce()
            let probes: [FakeStatusChild.Probe] = child.events.values.compactMap {
                if case let .probe(_, result) = $0 { result } else { nil }
            }
            #expect(Array(probes.suffix(2)) == [.error(EINTR), .error(ECHILD)])
            child.expectSignals([], reaped: false)
        }
    }

    @Test(arguments: FakeStatusChild.Pipe.allCases)
    private func combinedOutputLimitStopsAStillRunningChild(firstPipe: FakeStatusChild.Pipe) async throws {
        try await onTestThread {
            let child = FakeStatusChild(fillsPipes: false, flood: true)
            defer { child.cleanup() }
            let completion = startRunner(child.runner)
            try child.waitForWatch()
            try child.floodWriter(firstPipe)
            try #require(child.events.waitFor { $0.contains(.floodDrained(firstPipe)) })
            #expect(completion.values.isEmpty)

            try child.floodWriter(firstPipe.other)
            try completion.expectFailure(.outputLimit)
            try child.waitForSignal(SIGTERM)
            child.exit(SIGTERM)
            try child.expectClosedOnce()
            child.expectSignals([SIGTERM], reaped: true)
        }
    }

    @Test func launchFailureClosesBothEndsOfBothPipes() async throws {
        try await onTestThread {
            let child = FakeStatusChild(spawnError: .system(EACCES))
            defer { child.cleanup() }
            let completion = startRunner(child.runner)
            try completion.expectFailure(.system(EACCES))
            try child.expectClosedOnce()
            child.expectSignals([], reaped: false)
            #expect(!child.events.values.contains(.watch))
        }
    }

    @Test(arguments: [false, true])
    func realChildReturnsThenExitsAndIsReaped(ignoresTerm: Bool) async throws {
        try await onTestThread {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("pf-child-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let fifo = directory.appendingPathComponent("hold").path
            try #require(mkfifo(fifo, 0o600) == 0)
            let hold = Darwin.open(fifo, O_RDWR | O_NONBLOCK | O_CLOEXEC)
            try #require(hold >= 0)
            defer { _ = Darwin.close(hold) }

            let clock = ManualChildClock()
            let started = Observations<Int>()
            let signals = Observations<Int32>()
            let children = Observations<pid_t>()
            let exited = DispatchSemaphore(value: 0)
            let reaps = Observations<Int32>()
            let defaultCalls = ChildProcessRunner.Calls()
            var runner = ChildProcessRunner()
            runner.clock = clock.clock
            runner.calls.spawn = { command, stdout, stderr in
                // Exercise spawn's mask reset with an intentionally blocked TERM
                // on this owner thread. cat does not install its own TERM handler.
                var blocked = sigset_t()
                var previous = sigset_t()
                sigemptyset(&blocked)
                sigaddset(&blocked, SIGTERM)
                let result = pthread_sigmask(SIG_BLOCK, &blocked, &previous)
                guard result == 0 else { return .failure(.system(result)) }
                defer { _ = pthread_sigmask(SIG_SETMASK, &previous, nil) }
                let spawned = defaultCalls.spawn(command, stdout, stderr)
                if case let .success(pid) = spawned { children.append(pid) }
                return spawned
            }
            runner.calls.read = { fd, buffer in
                let result = defaultCalls.read(fd, buffer)
                if case let .success(count) = result, count > 0 { started.append(count) }
                return result
            }
            runner.calls.reap = { pid in
                let result = defaultCalls.reap(pid)
                if case let .success(status?) = result { reaps.append(status) }
                return result
            }
            runner.calls.signal = { pid, signal in
                signals.append(signal)
                defaultCalls.signal(pid, signal)
            }
            defer { clock.advance(.seconds(11)) }

            let command = ignoresTerm
                ? ChildProcessRunner.Command(executable: "/bin/bash", arguments: ["-c", """
                    trap '' TERM
                    exec 3<"$1"
                    printf 'ready\n'
                    IFS= read -r line <&3
                    """, "fake-agent", fifo], environment: [:])
                : ChildProcessRunner.Command(executable: "/bin/cat", arguments: [fifo], environment: [:])
            let completion = startRunner(runner, command: command)
            if !ignoresTerm {
                let ready = Data("ready\n".utf8)
                try #require(ready.withUnsafeBytes { Darwin.write(hold, $0.baseAddress!, $0.count) } == ready.count)
            }
            try #require(started.waitFor { !$0.isEmpty })
            let pid = try #require(children.values.first)
            // Observe termination independently: the runner could reap from its
            // pipe read event and cancel its own exit source before it fires.
            let exit = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
            exit.setEventHandler { exited.signal() }
            exit.activate()
            defer { exit.cancel() }

            clock.advance(.seconds(10))
            try completion.expectFailure(.timedOut)
            try #require(signals.waitFor { $0.contains(SIGTERM) })
            try #require(clock.scheduled.waitFor { $0.count == 2 })
            if ignoresTerm {
                #expect(exited.wait(timeout: .now()) == .timedOut)
                #expect(reaps.values.isEmpty)
                clock.advance(.seconds(1))
            }
            try #require(exited.wait(timeout: .now() + .seconds(5)) == .success)
            try #require(reaps.waitFor { !$0.isEmpty })
            // Darwin encodes a fatal signal in the low seven status bits.
            #expect(reaps.values.map { $0 & 0x7f } == [ignoresTerm ? SIGKILL : SIGTERM])
            #expect(signals.values == (ignoresTerm ? [SIGTERM, SIGKILL] : [SIGTERM]))
        }
    }
}
