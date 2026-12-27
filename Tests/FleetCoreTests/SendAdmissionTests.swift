import Foundation
import Testing
@testable import FleetCore

// Issue #319: the guarded-send admission token (plan §4.2) — the state
// machine, readiness from a proven commit (also during transcription),
// every refusal cause, the waiting-only attach refusals, the 10 s delivery
// limit on a hand-advanced monotonic clock, and single-use. Fake data only;
// no sleeps or polling.

/// Hand-advanced monotonic clock (seconds).
private final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now: TimeInterval = 0

    func advance(_ delta: TimeInterval) {
        lock.withLock { now += delta }
    }

    var reading: TimeInterval {
        lock.withLock { now }
    }

    var closure: @Sendable () -> TimeInterval {
        { [self] in reading }
    }
}

private func fakeFacts(
    durableID: String = "fake-durable-a",
    liveID: String? = "fake-live-a",
    workerID: String? = "fake-instance-a",
    settingsRevision: UInt64 = 7
) -> SendActionFacts {
    SendActionFacts(
        durableSessionId: durableID,
        liveSessionId: liveID,
        workerInstanceId: workerID,
        modelProvider: "fake-provider",
        modelId: "fake-model-1",
        settingsRevision: settingsRevision
    )
}

private func fakeCommit(
    durableID: String = "fake-durable-a",
    liveID: String = "fake-live-a",
    workerID: String? = "fake-instance-a",
    generation: UInt64 = 3
) -> ProvenAttachment {
    ProvenAttachment(
        durableSessionId: durableID,
        liveSessionId: liveID,
        workerInstanceId: workerID,
        attachGeneration: generation
    )
}

// MARK: - State machine

@Test func tokenStartsBoundAndMovesToWaitingAtDeliveryStart() {
    let clock = FakeClock()
    let token = SendAdmissionToken(facts: fakeFacts(), clock: clock.closure)
    #expect(token.state == .bound)
    #expect(token.isSettled == false)
    #expect(token.limitExpiresAt == nil)

    #expect(token.beginDelivery() == true)
    #expect(token.state == .waiting)
    // The limit clock started at the (fake) delivery moment.
    #expect(token.limitExpiresAt == 10)
}

@Test func provenCommitMakesTokenReadyAlsoDuringTranscription() {
    let clock = FakeClock()
    let token = SendAdmissionToken(facts: fakeFacts(), clock: clock.closure)
    // The commit lands while still bound (transcription running): ready,
    // and the guard stays (not settled).
    let state = token.recordProvenCommit(fakeCommit())
    #expect(state == .ready(fakeCommit()))
    #expect(token.isSettled == false)

    // Delivery then starts; readiness survives and the limit runs.
    #expect(token.beginDelivery() == true)
    #expect(token.state == .ready(fakeCommit()))
    #expect(token.limitExpiresAt == 10)
}

@Test func provenCommitWhileWaitingMakesTokenReady() {
    let clock = FakeClock()
    let token = SendAdmissionToken(facts: fakeFacts(), clock: clock.closure)
    #expect(token.beginDelivery() == true)
    #expect(token.state == .waiting)

    #expect(token.recordProvenCommit(fakeCommit()) == .ready(fakeCommit()))
    #expect(token.currentAttachment == fakeCommit())
}

@Test func sameGenerationCommitReReportedChangesNothing() {
    let clock = FakeClock()
    let token = SendAdmissionToken(facts: fakeFacts(), clock: clock.closure)
    _ = token.recordProvenCommit(fakeCommit(generation: 3))
    // The same attach reported again (same generation) is a no-op.
    #expect(token.recordProvenCommit(fakeCommit(generation: 3)) == .ready(fakeCommit(generation: 3)))
    #expect(token.isSettled == false)
}

// MARK: - Handoff

@Test func handoffIsGrantedOnceFromReadyWithinTheLimit() {
    let clock = FakeClock()
    let token = SendAdmissionToken(facts: fakeFacts(), clock: clock.closure)
    _ = token.recordProvenCommit(fakeCommit())
    #expect(token.beginDelivery() == true)

    let decision = token.authorizeHandoff()
    #expect(decision == .granted(fakeCommit()))
    #expect(token.state == .handedOff)
    #expect(token.isSettled == true)

    // Single-use: a second attempt never grants again.
    #expect(token.authorizeHandoff() == .denied(.alreadyHandedOff))
    #expect(token.state == .handedOff)
}

@Test func handoffDeniedWhileBoundOrWaitingWithoutAttachment() {
    let clock = FakeClock()
    let bound = SendAdmissionToken(facts: fakeFacts(), clock: clock.closure)
    #expect(bound.authorizeHandoff() == .denied(.notReady))

    let waiting = SendAdmissionToken(facts: fakeFacts(), clock: clock.closure)
    #expect(waiting.beginDelivery() == true)
    // Ready without delivery is not enough either.
    #expect(waiting.authorizeHandoff() == .denied(.notReady))

    let readyButNotDelivered = SendAdmissionToken(facts: fakeFacts(), clock: clock.closure)
    _ = readyButNotDelivered.recordProvenCommit(fakeCommit())
    #expect(readyButNotDelivered.authorizeHandoff() == .denied(.notReady))
}

@Test func handoffAfterHandoffCannotBeRefused() {
    let clock = FakeClock()
    let token = SendAdmissionToken(facts: fakeFacts(), clock: clock.closure)
    _ = token.recordProvenCommit(fakeCommit())
    _ = token.beginDelivery()
    _ = token.authorizeHandoff()

    // The action settled once: later events change nothing.
    #expect(token.refuse(.attachmentDisconnected) == false)
    #expect(token.state == .handedOff)
}

// MARK: - Refusal causes

@Test func everyUnconditionalRefusalCauseIsStickyWithTheFirstCause() {
    let waitingOnly: Set<SendRefusalCause> = [.attachFailed, .attachRejected, .limitExceeded]
    for cause in SendRefusalCause.allCases where !waitingOnly.contains(cause) {
        let clock = FakeClock()
        let token = SendAdmissionToken(facts: fakeFacts(), clock: clock.closure)
        #expect(token.refuse(cause) == true)
        #expect(token.state == .refused(cause))
        #expect(token.isSettled == true)

        // Sticky: a later, different cause does not replace the first.
        let other = SendRefusalCause.allCases.first { $0 != cause && !waitingOnly.contains($0) }!
        #expect(token.refuse(other) == false)
        #expect(token.state == .refused(cause))
        // A settled token grants nothing.
        #expect(token.authorizeHandoff() == .denied(.refused(cause)))
    }
}

@Test func commitForAnotherDurableIDRefusesAsAnotherRootSelected() {
    let clock = FakeClock()
    let token = SendAdmissionToken(facts: fakeFacts(), clock: clock.closure)
    #expect(
        token.recordProvenCommit(fakeCommit(durableID: "fake-durable-b")) == .refused(.otherRootSelected)
    )
    #expect(token.isSettled == true)
}

@Test func commitWithADifferentLiveIDRefusesAsRevokedAttachment() {
    let clock = FakeClock()
    let token = SendAdmissionToken(facts: fakeFacts(liveID: "fake-live-a"), clock: clock.closure)
    #expect(
        token.recordProvenCommit(fakeCommit(liveID: "fake-live-b")) == .refused(.attachmentRevoked)
    )
}

@Test func commitWithADifferentWorkerRefusesAsWorkerChanged() {
    let clock = FakeClock()
    let token = SendAdmissionToken(facts: fakeFacts(workerID: "fake-instance-a"), clock: clock.closure)
    #expect(
        token.recordProvenCommit(fakeCommit(workerID: "fake-instance-b")) == .refused(.workerChanged)
    )
}

@Test func newerAttachOnceReadyRefuses() {
    let clock = FakeClock()
    let token = SendAdmissionToken(facts: fakeFacts(), clock: clock.closure)
    _ = token.recordProvenCommit(fakeCommit(generation: 3))
    #expect(token.recordProvenCommit(fakeCommit(generation: 4)) == .refused(.newerAttach))
    #expect(token.isSettled == true)

    // A late success after the refusal changes nothing.
    #expect(token.recordProvenCommit(fakeCommit(generation: 5)) == .refused(.newerAttach))
    #expect(token.authorizeHandoff() == .denied(.refused(.newerAttach)))
}

@Test func unknownPressFactsAdoptTheCommitIDs() {
    // Offline row: live and worker unknown at the press; the first proven
    // commit of the returned live id binds them.
    let clock = FakeClock()
    let token = SendAdmissionToken(
        facts: fakeFacts(liveID: nil, workerID: nil),
        clock: clock.closure
    )
    #expect(token.recordProvenCommit(fakeCommit()) == .ready(fakeCommit()))
}

// MARK: - Attach failures

@Test func attachFailureWhileOnlyBoundDoesNotRefuse() {
    let clock = FakeClock()
    let token = SendAdmissionToken(facts: fakeFacts(), clock: clock.closure)
    #expect(token.noteAttachFailed() == false)
    #expect(token.noteAttachRejected() == false)
    #expect(token.state == .bound)
    // Delivery starts a new attach; that one commits.
    #expect(token.beginDelivery() == true)
    #expect(token.recordProvenCommit(fakeCommit()) == .ready(fakeCommit()))
}

@Test func attachFailureOrRejectionWhileWaitingRefuses() {
    let clock = FakeClock()
    let failed = SendAdmissionToken(facts: fakeFacts(), clock: clock.closure)
    #expect(failed.beginDelivery() == true)
    #expect(failed.noteAttachFailed() == true)
    #expect(failed.state == .refused(.attachFailed))

    let rejected = SendAdmissionToken(facts: fakeFacts(), clock: clock.closure)
    #expect(rejected.beginDelivery() == true)
    #expect(rejected.noteAttachRejected() == true)
    #expect(rejected.state == .refused(.attachRejected))
}

@Test func attachFailureWhileReadyDoesNotRefuse() {
    let clock = FakeClock()
    let token = SendAdmissionToken(facts: fakeFacts(), clock: clock.closure)
    _ = token.recordProvenCommit(fakeCommit())
    #expect(token.noteAttachFailed() == false)
    #expect(token.state == .ready(fakeCommit()))
}

// MARK: - The 10 s limit

@Test func limitExpirySettlesAsRefusedAndDeniesTheHandoff() {
    let clock = FakeClock()
    let token = SendAdmissionToken(facts: fakeFacts(), clock: clock.closure)
    _ = token.recordProvenCommit(fakeCommit())
    #expect(token.beginDelivery() == true)

    // One second short of the limit: still permitted.
    clock.advance(9)
    #expect(token.settleLimitIfExpired() == false)
    #expect(token.authorizeHandoff() == .granted(fakeCommit()))

    // A fresh token, past the limit: the poll refuses and unlocks the row.
    let late = SendAdmissionToken(facts: fakeFacts(), clock: clock.closure)
    _ = late.recordProvenCommit(fakeCommit())
    #expect(late.beginDelivery() == true)
    clock.advance(10)
    #expect(late.settleLimitIfExpired() == true)
    #expect(late.state == .refused(.limitExceeded))
    #expect(late.authorizeHandoff() == .denied(.refused(.limitExceeded)))
    #expect(late.isSettled == true)
    // The action settles once: a late proven commit changes nothing.
    #expect(late.recordProvenCommit(fakeCommit()) == .refused(.limitExceeded))
}

@Test func handoffAtOrAfterTheDeadlineIsDeniedEvenWithoutPolling() {
    let clock = FakeClock()
    let token = SendAdmissionToken(facts: fakeFacts(), clock: clock.closure)
    _ = token.recordProvenCommit(fakeCommit())
    #expect(token.beginDelivery() == true)
    clock.advance(10.5)
    // The handoff itself re-checks the clock and settles the limit.
    #expect(token.authorizeHandoff() == .denied(.refused(.limitExceeded)))
    #expect(token.state == .refused(.limitExceeded))
}

@Test func limitRunsOnlyAfterDeliveryStarts() {
    let clock = FakeClock()
    let token = SendAdmissionToken(facts: fakeFacts(), clock: clock.closure)
    // Transcription runs long before delivery: no limit runs yet.
    clock.advance(60)
    #expect(token.settleLimitIfExpired() == false)
    #expect(token.state == .bound)

    _ = token.recordProvenCommit(fakeCommit())
    #expect(token.beginDelivery() == true)
    // The limit started at the delivery moment, not at the press.
    clock.advance(9)
    #expect(token.authorizeHandoff() == .granted(fakeCommit()))
}

@Test func beginDeliveryIsIdempotentAndKeepsTheFirstStart() {
    let clock = FakeClock()
    let token = SendAdmissionToken(facts: fakeFacts(), clock: clock.closure)
    #expect(token.beginDelivery() == true)
    clock.advance(4)
    #expect(token.beginDelivery() == true)
    // The deadline still counts from the first start.
    #expect(token.limitExpiresAt == 10)
    clock.advance(6)
    #expect(token.settleLimitIfExpired() == true)
}

@Test func settledTokenIgnoresBeginDeliveryAndLimitPolls() {
    let clock = FakeClock()
    let token = SendAdmissionToken(facts: fakeFacts(), clock: clock.closure)
    #expect(token.refuse(.quit) == true)
    #expect(token.beginDelivery() == false)
    #expect(token.settleLimitIfExpired() == false)
    #expect(token.limitExpiresAt == nil)
    #expect(token.state == .refused(.quit))
}

// MARK: - Facts stay fixed

@Test func actionFactsStayReadable() {
    let clock = FakeClock()
    let facts = fakeFacts()
    let token = SendAdmissionToken(facts: facts, clock: clock.closure)
    #expect(token.facts == facts)
    _ = token.recordProvenCommit(fakeCommit())
    _ = token.beginDelivery()
    #expect(token.facts == facts)
}

@Test func checkingAdmissionDoesNotMarkHandoffUntilEnqueueSucceeds() {
    let clock = FakeClock()
    let token = SendAdmissionToken(facts: fakeFacts(), clock: clock.closure)
    _ = token.beginDelivery()
    _ = token.recordProvenCommit(fakeCommit())
    #expect(token.canAttemptHandoff())
    #expect(token.state == .ready(fakeCommit()))
    #expect(token.refuse(.attachmentRevoked))
    #expect(!token.canAttemptHandoff())

    let next = SendAdmissionToken(facts: fakeFacts(), clock: clock.closure)
    _ = next.beginDelivery()
    _ = next.recordProvenCommit(fakeCommit())
    #expect(next.canAttemptHandoff())
    next.recordHandoff()
    #expect(next.state == .handedOff)
    #expect(!next.canAttemptHandoff())
}
