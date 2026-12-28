import Foundation
import Testing
@testable import FleetCore

@Suite @MainActor struct AttachmentLifecycleTests {
    struct Target: AttachmentTarget {
        let activeSessionId: String
    }

    typealias Lifecycle = AttachmentLifecycle<Target, Int>
    private let target = Target(activeSessionId: "fake-live")
    private let other = Target(activeSessionId: "other-fake-live")
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private let row = SidebarEntry(kind: .bots, key: "fake-bot", sessionId: "fake-durable",
                                   activeSessionId: "fake-live", isOnline: true)

    private func install(_ lifecycle: Lifecycle, _ attempt: Lifecycle.Attempt, generation: String = "g1") {
        lifecycle.beginInstall(attempt, binding: 1)
        lifecycle.commitHistory(liveID: attempt.target.activeSessionId, generation: generation)
        lifecycle.publishInstall()
    }

    private func event(_ generation: String?, sequence: Int64 = 5, liveID: String? = "fake-live") -> DaemonEventFrame {
        var value: [String: JSONValue] = [:]
        if let liveID { value["activeSessionId"] = .string(liveID) }
        if let generation {
            value["meta"] = .object(["cursor": .object(["generation": .string(generation), "sequence": .int(sequence)])])
        }
        return .init(type: "session_event", value: .object(value))
    }

    private func notice(_ type: String, liveID: String?) -> DaemonEventFrame {
        .init(type: type, value: .object(liveID.map { ["activeSessionId": .string($0)] } ?? [:]))
    }

    @Test func duplicateDropCountsOnceAndAStaleWaitCannotResume() throws {
        let lifecycle = Lifecycle()
        let initial = lifecycle.begin(target, mode: .initial)
        install(lifecycle, initial)
        let wait = try #require(lifecycle.waitForReconnect(generation: initial.generation, target: target,
                                                           mode: .ordinaryReconnect, reason: "drop", base: 1))
        #expect(wait.delay == 1)
        #expect(lifecycle.binding == nil)
        #expect(lifecycle.matches(generation: initial.generation, target: target))
        #expect(lifecycle.admitDrop(generation: initial.generation, target: target) == .duplicate)
        #expect(lifecycle.waitForReconnect(generation: initial.generation, target: target,
                                           mode: .ordinaryReconnect, reason: "duplicate", base: 1) == nil)
        #expect(lifecycle.canResume(wait, cancelled: false))
        #expect(!lifecycle.canResume(wait, cancelled: true))

        let retry = lifecycle.begin(wait.target, mode: wait.mode)
        #expect(lifecycle.presentation == .reconnecting("drop"))
        #expect(!lifecycle.canResume(wait, cancelled: false))
        #expect(!lifecycle.matches(generation: initial.generation, target: target))
        #expect(lifecycle.rootSnapshotDecision(cacheTestRootSnapshot(row, []), attempt: initial,
                                              cancelled: false, currentDurableID: nil, saved: nil) == .stale)
        let next = try #require(lifecycle.waitForReconnect(generation: retry.generation, target: target,
                                                           mode: retry.mode, reason: "failed", base: 1))
        #expect(next.delay == 2)
        #expect(next.mode == .ordinaryReconnect)
        _ = lifecycle.teardown(clearHistory: false)
        _ = lifecycle.begin(other, mode: .initial)
        #expect(!lifecycle.canResume(next, cancelled: false))
    }

    @Test func replacementFailureKeepsFullModeAndSuccessResetsOnlyNormalBackoff() throws {
        let lifecycle = Lifecycle()
        let initial = lifecycle.begin(target, mode: .initial)
        install(lifecycle, initial)
        let first = try #require(lifecycle.waitForReplacement(generation: initial.generation, target: target,
                                                              invalidateCallbacks: true, reason: "new", now: now, base: 1))
        #expect(first.displaced == 1)
        #expect(first.wait.delay == 0)
        let attempt = lifecycle.begin(first.wait.target, mode: first.wait.mode)
        let retry = try #require(lifecycle.fail(attempt, reason: "failure", now: now, base: 1))
        #expect(retry.mode == .workerReplacement)
        #expect(retry.delay == 1)
        let recovered = lifecycle.begin(retry.target, mode: retry.mode)
        install(lifecycle, recovered, generation: "g2")

        let dropped = try #require(lifecycle.waitForReconnect(generation: recovered.generation, target: target,
                                                              mode: .ordinaryReconnect, reason: "drop", base: 1))
        #expect(dropped.mode == .ordinaryReconnect)
        #expect(dropped.delay == 1)
        let second = try #require(lifecycle.waitForReplacement(generation: recovered.generation, target: target,
                                                               invalidateCallbacks: true, reason: "new", now: now, base: 1))
        #expect(second.wait.delay == 1)
        #expect(second.wait.mode == .workerReplacement)
        #expect(second.displaced == nil)
        #expect(!lifecycle.canResume(dropped, cancelled: false))
        let latest = lifecycle.begin(second.wait.target, mode: second.wait.mode)
        install(lifecycle, latest, generation: "g3")
        let afterQuiet = try #require(lifecycle.waitForReplacement(generation: latest.generation, target: target,
                                                                   invalidateCallbacks: true, reason: "new",
                                                                   now: now.addingTimeInterval(31), base: 1))
        #expect(afterQuiet.wait.delay == 0)
    }

    @Test func firstFailureBackoffResetsOnlyForChangedOnlineSelectionOrSuccess() {
        let lifecycle = Lifecycle()
        #expect(lifecycle.select(target, force: false, roster: true, now: now, base: 1))
        let first = lifecycle.begin(target, mode: .initial)
        lifecycle.firstFailure(first, reason: "failed", now: now)
        #expect(!lifecycle.select(target, force: false, roster: true, now: now.addingTimeInterval(1), base: 1))
        #expect(lifecycle.select(target, force: false, roster: true, now: now.addingTimeInterval(2), base: 1))
        #expect(lifecycle.select(target, force: true, roster: true, now: now, base: 1))
        #expect(lifecycle.select(target, force: false, roster: false, now: now, base: 1))

        // Offline selection and direct wake do not enter the online selection transition.
        _ = lifecycle.teardown(presentation: .offline, clearHistory: true)
        let wake = lifecycle.begin(other, mode: .initial, trigger: .wake)
        #expect(wake.trigger == .wake)
        #expect(!lifecycle.mayReportFailure(wake, cancelled: true, origin: .queuedRoot))
        #expect(lifecycle.mayReportFailure(wake, cancelled: true, origin: .directWake))
        lifecycle.firstFailure(wake, reason: "wake failed", now: now)
        #expect(!lifecycle.select(other, force: false, roster: true, now: now.addingTimeInterval(2), base: 1))
        #expect(lifecycle.select(other, force: false, roster: true, now: now.addingTimeInterval(4), base: 1))

        #expect(lifecycle.select(target, force: false, roster: true, now: now, base: 1))
        let next = lifecycle.begin(target, mode: .initial)
        lifecycle.firstFailure(next, reason: "failed on new target", now: now)
        #expect(lifecycle.select(target, force: false, roster: true, now: now.addingTimeInterval(2), base: 1))
        install(lifecycle, lifecycle.begin(target, mode: .initial))
        #expect(!lifecycle.select(target, force: false, roster: false, now: now, base: 1))
    }

    @Test func wakeReusesOnlyInstalledOrOwnedFirstAttach() throws {
        let lifecycle = Lifecycle()
        let attempt = lifecycle.begin(target, mode: .initial)
        guard case .start = lifecycle.wakeReuse(for: target) else {
            Issue.record("direct wake has no owned task to reuse")
            return
        }
        let owned = Task<Void, Never> {}
        lifecycle.own(owned)
        if case let .wait(task) = lifecycle.wakeReuse(for: target) {
            #expect(task == owned)
        } else {
            Issue.record("wake must await the owned first-attach task")
        }
        lifecycle.beginInstall(attempt, binding: 1)
        #expect(lifecycle.binding == 1)
        #expect(lifecycle.presentation == .attaching)
        lifecycle.publishInstall()
        guard case .attached = lifecycle.wakeReuse(for: target) else {
            Issue.record("wake must reuse the installed stream")
            return
        }
        let wait = try #require(lifecycle.waitForReconnect(generation: attempt.generation, target: target,
                                                           mode: .ordinaryReconnect, reason: "drop", base: 1))
        lifecycle.own(Task {})
        guard case .start = lifecycle.wakeReuse(for: target) else {
            Issue.record("wake must supersede an ordinary wait")
            return
        }
        _ = lifecycle.begin(wait.target, mode: wait.mode)
        lifecycle.own(Task {})
        guard case .start = lifecycle.wakeReuse(for: target) else {
            Issue.record("wake must supersede a recovery in flight")
            return
        }
    }

    @Test func rootSavedAdmissionHonorsProofRegressionPrecedenceAndDurableStaleness() {
        let lifecycle = Lifecycle()
        let attempt = lifecycle.begin(target, mode: .initial, durableSessionId: row.sessionId)
        let saved = TranscriptCacheEntry(conversation: ConversationModel(), liveSessionId: target.activeSessionId,
                                         workerInstanceId: "fake-worker", lastEventGeneration: "g1", lastEventSequence: 5)
        func decision(_ snapshot: DaemonSnapshot, current: String? = nil,
                      cancelled: Bool = false, showingSaved: Bool = true) -> Lifecycle.SnapshotDecision {
            lifecycle.rootSnapshotDecision(snapshot, attempt: attempt, cancelled: cancelled, currentDurableID: current,
                                           saved: showingSaved ? saved : nil)
        }
        let unproven = cacheTestRootSnapshot(row, [], sequence: 6, proven: false)
        let regressed = cacheTestRootSnapshot(row, [], sequence: 4, proven: false)
        let proven = cacheTestRootSnapshot(row, [], sequence: 6)
        #expect(decision(unproven) == .reject("The snapshot could not be verified."))
        #expect(decision(regressed) == .reject("The snapshot is older than the saved copy."))
        #expect(decision(unproven, showingSaved: false) == .install)
        #expect(decision(proven, current: row.sessionId) == .install)
        #expect(decision(proven) == .install)
        #expect(decision(regressed, current: "other-fake-durable") == .stale)
        #expect(decision(proven, cancelled: true) == .stale)
        var nilSequence = proven
        nilSequence.lastEventSequence = nil
        #expect(decision(nilSequence) == .reject("The snapshot is older than the saved copy."))
        let displaced = lifecycle.teardown(presentation: .offline, clearHistory: false)
        #expect(displaced == nil)
        #expect(decision(proven) == .stale)
    }

    @Test func compatibleEmptyChildReplayRequiresCursorAndPriorTranscript() {
        let lifecycle = Lifecycle()
        let attempt = lifecycle.begin(target, mode: .ordinaryReconnect)
        let prior = ConversationModel(snapshot: cacheTestRootSnapshot(row, ["fake text"]))
        let cursor = prior.resumeCursor
        let empty = cacheTestRootSnapshot(row, [])
        func decision(_ snapshot: DaemonSnapshot, sendCursor: Bool = true,
                      priorOverride: ConversationModel? = nil, cancelled: Bool = false) -> Lifecycle.SnapshotDecision {
            lifecycle.childSnapshotDecision(snapshot, attempt: attempt, cancelled: cancelled,
                                            sentCursor: sendCursor ? cursor : nil, prior: priorOverride ?? prior)
        }
        #expect(decision(empty) == .keepChildTranscript)
        #expect(decision(empty, sendCursor: false) == .install)
        #expect(decision(empty, priorOverride: ConversationModel(snapshot: empty)) == .install)
        #expect(decision(empty, cancelled: true) == .stale)
        #expect(decision(cacheTestRootSnapshot(row, ["full transcript"])) == .install)
        var replay = empty
        for generation in [nil, "", "different"] {
            replay.lastEventGeneration = generation
            #expect(decision(replay) == (generation == "different" ? .install : .keepChildTranscript))
        }
        replay.lastEventGeneration = "g1"
        replay.activeSessionId = other.activeSessionId
        #expect(decision(replay) == .install)
    }

    @Test(arguments: [false, true])
    func replacementSupersedesOrdinaryWaitAndOnlyChildInvalidatesCallbacks(invalidateChild: Bool) throws {
        let lifecycle = Lifecycle()
        let initial = lifecycle.begin(target, mode: .initial)
        install(lifecycle, initial)
        let ordinary = try #require(lifecycle.waitForReconnect(generation: initial.generation, target: target,
                                                               mode: .ordinaryReconnect, reason: "drop", base: 1))
        let replacement = try #require(lifecycle.waitForReplacement(generation: initial.generation, target: target,
                                                                     invalidateCallbacks: invalidateChild,
                                                                     reason: "new", now: now, base: 1))
        #expect(!lifecycle.canResume(ordinary, cancelled: false))
        #expect(lifecycle.canResume(replacement.wait, cancelled: false))
        #expect(lifecycle.matches(generation: initial.generation, target: target) == !invalidateChild)
        #expect(lifecycle.binding == nil)
        #expect(lifecycle.admitDrop(generation: initial.generation, target: target) == .ignore)
        #expect(lifecycle.waitForReplacement(generation: initial.generation, target: target,
                                             invalidateCallbacks: invalidateChild, reason: "duplicate", now: now, base: 1) == nil)
    }

    @Test(arguments: [false, true])
    func matchingRootCloseInvalidatesEitherWaitWithoutChangingEpoch(replacing: Bool) throws {
        let lifecycle = Lifecycle()
        let attempt = lifecycle.begin(target, mode: .initial)
        install(lifecycle, attempt)
        let wait: Lifecycle.Wait
        if replacing {
            wait = try #require(lifecycle.waitForReplacement(generation: attempt.generation, target: target,
                                                             invalidateCallbacks: false, reason: "new", now: now, base: 1)).wait
        } else {
            wait = try #require(lifecycle.waitForReconnect(generation: attempt.generation, target: target,
                                                           mode: .ordinaryReconnect, reason: "drop", base: 1))
        }
        let task = Task<Void, Never> {}
        lifecycle.own(task)
        #expect(!lifecycle.matchesClose(notice("session_closed", liveID: nil)))
        #expect(!lifecycle.matchesClose(notice("session_closed", liveID: other.activeSessionId)))
        #expect(lifecycle.matchesClose(notice("session_closed", liveID: target.activeSessionId)))
        #expect(lifecycle.closeRoot() == nil)
        #expect(lifecycle.presentation == .offline)
        #expect(lifecycle.target == nil)
        #expect(lifecycle.generation == attempt.generation)
        #expect(!task.isCancelled)
        #expect(!lifecycle.canResume(wait, cancelled: false))
    }

    @Test func queuedRootFailureAfterAnEarlyCloseDoesNotRestoreTarget() {
        let lifecycle = Lifecycle()
        let attempt = lifecycle.begin(target, mode: .initial)
        _ = lifecycle.closeRoot()
        #expect(lifecycle.mayReportFailure(attempt, cancelled: false, origin: .queuedRoot))
        #expect(!lifecycle.mayReportFailure(attempt, cancelled: true, origin: .queuedRoot))
        #expect(!lifecycle.mayReportFailure(attempt, cancelled: false, origin: .directWake))
        #expect(!lifecycle.mayReportFailure(attempt, cancelled: false, origin: .child))
        #expect(lifecycle.fail(attempt, reason: "failed", now: now, base: 1) == nil)
        #expect(lifecycle.presentation == .error("failed"))
        #expect(lifecycle.target == nil)
    }

    @Test(arguments: ["session_replaced", "session_resynced", "session_attached", "session_detached"])
    func rootTopologyClearsOnlyMatchingBindingAuthority(type: String) {
        let lifecycle = Lifecycle()
        let attempt = lifecycle.begin(target, mode: .initial)
        install(lifecycle, attempt)
        #expect(Lifecycle.rootNotice(notice(type, liveID: nil), liveID: target.activeSessionId) == .revokeOnly)
        #expect(Lifecycle.rootNotice(notice(type, liveID: other.activeSessionId), liveID: target.activeSessionId) == .none)
        #expect(Lifecycle.rootNotice(notice(type, liveID: target.activeSessionId), liveID: target.activeSessionId) == .topologyChanged)
        lifecycle.updateBinding { $0 = 0 }
        #expect(lifecycle.binding == 0)
        #expect(lifecycle.presentation == .attached)
        #expect(lifecycle.matches(generation: attempt.generation, target: target))
        #expect(lifecycle.teardown(clearHistory: false) == 0)
        #expect(lifecycle.presentation == .attached)
        #expect(lifecycle.binding == nil)
        #expect(lifecycle.target == nil)
    }

    @Test func lifecycleAndIngressShareDistinctGenerationAdmission() {
        let lifecycle = Lifecycle()
        let liveID = target.activeSessionId
        for generation in ["g0", "g1", "g2", "g3", "g4", "g2"] {
            lifecycle.commitHistory(liveID: liveID, generation: generation)
        }
        let history = lifecycle.generationHistory(for: liveID)
        #expect(history.generations == ["g1", "g3", "g4", "g2"])
        #expect(lifecycle.generationHistory(for: other.activeSessionId).current == nil)
        func admit(_ frame: DaemonEventFrame) -> Lifecycle.SessionEventAdmission {
            lifecycle.admitSessionEvent(frame, liveID: liveID, watermarkGeneration: "g2", watermarkSequence: 5)
        }
        #expect(admit(event("g2")) == .ignore)
        #expect(admit(event("g2", sequence: 6)) == .use)
        #expect(admit(event("g1", sequence: 100)) == .ignore)
        #expect(admit(event("g0", liveID: nil)) == .ignore)
        #expect(admit(event("g0", liveID: other.activeSessionId)) == .ignore)
        #expect(admit(event(nil)) == .use)
        for generation in ["g0", ""] {
            #expect(admit(event(generation)) == .unknownGeneration)
            let gate = EventGate(activeSessionId: liveID, onEvent: { _ in }, onDisconnect: {})
            gate.receiveEvent(event("g1"))
            gate.setEventGenerations(current: "g2", prior: ["g0", "g1", "g2", "g3", "g4"])
            #expect(gate.handoffIfNotRevoked { true })
            gate.receiveEvent(event(generation))
            #expect(!gate.handoffIfNotRevoked { true })
        }
        lifecycle.commitHistory(liveID: liveID, generation: "")
        #expect(admit(event("g0")) == .use)
    }
}
