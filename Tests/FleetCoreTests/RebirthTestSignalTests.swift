import Foundation
import Testing

/// Unit tests for the shared test-signal primitive itself (#494): waits
/// must be cancellable by the surrounding task (the suite time limit) and
/// must not lose a waiter. These run in milliseconds; the only deliberate
/// waits are the parking polls.
@Suite(.timeLimit(.minutes(1)))
struct RebirthTestSignalTests {
    @Test func waitersAfterTheSignalReturnImmediately() async {
        let signal = RebirthTestSignal()
        signal.signal()
        #expect(await signal.wait() == true)
        #expect(await signal.wait() == true)
    }

    @Test func parkedWaitResumesWhenAnotherTaskSignals() async throws {
        let signal = RebirthTestSignal()
        let waiter = Task { await signal.wait() }
        try await untilParked(signal)
        signal.signal()
        #expect(await waiter.value == true)
    }

    @Test func oneSignalReleasesEveryParkedWaiter() async throws {
        let signal = RebirthTestSignal()
        let results = try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<3 { group.addTask { await signal.wait() } }
            try await untilParked(signal, count: 3)
            signal.signal()
            var collected: [Bool] = []
            for try await result in group { collected.append(result) }
            return collected
        }
        #expect(results.count == 3)
        #expect(results.allSatisfy { $0 })
    }

    @Test func cancelledWhileParkedRecordsAnIssueAndReturnsFalse() async throws {
        let signal = RebirthTestSignal()
        try await withKnownIssue("cancelled wait reports the hang") {
            let outcome = try await withThrowingTaskGroup(of: Bool.self) { group in
                group.addTask { await signal.wait() }
                try await untilParked(signal)
                group.cancelAll()
                return try await group.next() ?? true
            }
            #expect(outcome == false)
        } when: {
            true
        } matching: {
            "\($0)".contains("cancelled before the signal fired")
        }
    }

    @Test func alreadyCancelledWaitRecordsAnIssueAndReturnsFalse() async {
        let signal = RebirthTestSignal()
        await withKnownIssue("cancelled wait reports the hang") {
            // A task added to an already-cancelled group is cancelled at birth,
            // so this wait never gets the chance to park.
            let outcome = await withTaskGroup(of: Bool.self) { group in
                group.cancelAll()
                group.addTask { await signal.wait() }
                return await group.next() ?? true
            }
            #expect(outcome == false)
        } when: {
            true
        } matching: {
            "\($0)".contains("cancelled before the signal fired")
        }
    }

    @Test func signalledWaitIgnoresCancellationAndRecordsNoIssue() async {
        let signal = RebirthTestSignal()
        signal.signal()
        let waiter = Task { await signal.wait() }
        waiter.cancel()
        // No withKnownIssue here: any recorded issue fails this test.
        #expect(await waiter.value == true)
    }

    private func untilParked(_ signal: RebirthTestSignal, count: Int = 1) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while signal.parkedWaiterCount < count {
            if ContinuousClock.now > deadline {
                Issue.record("waiter never parked on the test signal")
                return
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}
