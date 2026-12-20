import Foundation
import Testing
@testable import FleetCore

@MainActor
@Suite(.timeLimit(.minutes(1))) struct ContinueBTWTests {
    @Test(arguments: [false, true])
    func localBTWStartInvalidatesOfferOrClaim(claimed: Bool) async throws {
        let sender = ContinueBTWSender()
        let rig = try ContinueRig(sender: sender)
        defer { rig.close() }
        await rig.refreshAndAttach()
        let old = try await offer(in: rig)
        let claim = try await holdClaimIfNeeded(claimed, action: old, rig: rig, sender: sender)

        let submit = Task { await rig.vm.submitSideQuestion("Fixture local side question") }
        await sender.startEntered.wait()
        #expect(await sender.sideQuestionLiveID == wireLiveID)
        #expect(rig.vm.sideQuestions.isRunning)
        #expect(rig.vm.selectedContinueAction == nil)
        sender.releaseList.signal()
        await claim?.value
        #expect(await sender.promptTargets.isEmpty)

        sender.releaseStart.signal()
        await submit.value
        await sender.completeSideQuestion()
        try await awaitContinueState { rig.vm.sideQuestions.turns.last?.status == .complete }
        try await assertFreshFailureOnly(old, in: rig)
    }

    @Test(arguments: [false, true])
    func attachedRemoteBTWInvalidatesOfferOrClaim(claimed: Bool) async throws {
        let sender = ContinueBTWSender()
        let rig = try ContinueRig(sender: sender)
        defer { rig.close() }
        await rig.refreshAndAttach()
        let old = try await offer(in: rig)
        let claim = try await holdClaimIfNeeded(claimed, action: old, rig: rig, sender: sender)

        try await broadcast(.running, to: rig, liveID: wireLiveID)
        #expect(rig.vm.sideQuestions.turns.isEmpty) // Another client's BTW never becomes a local turn.
        #expect(rig.vm.selectedContinueAction == nil)
        // Release admission while the remote run is still outstanding.
        sender.releaseList.signal()
        await claim?.value
        #expect(await sender.promptTargets.isEmpty)

        // An implementation that only invalidates at the original running frame
        // would let this independent main failure arm another Continue.
        try await rig.failRun(status: 502)
        await rig.vm.refreshNow()
        #expect(rig.vm.selectedContinueAction == nil)
        try await broadcast(.complete, to: rig, liveID: wireLiveID)
        try await assertFreshFailureOnly(old, in: rig)
    }

    @Test func otherRootBTWDoesNotBlockOfferOrHandoff() async throws {
        let sender = ContinueBTWSender()
        let rig = try ContinueRig(sender: sender)
        defer { rig.close() }
        await rig.refreshAndAttach()
        rig.vm.select(ContinueRig.betaID)
        try await rig.waitForRoot(ContinueRig.betaLiveID)
        sender.releaseStart.signal()
        await rig.vm.submitSideQuestion("Fixture side question on another root")
        #expect(await sender.sideQuestionLiveID == ContinueRig.betaLiveID)
        #expect(rig.vm.sideQuestions.isRunning)
        rig.vm.select(wireDurableID)
        try await rig.waitForRoot(wireLiveID)
        let action = try await offer(in: rig)
        let claim = try #require(rig.vm.activateContinue(action))
        await sender.listEntered.wait()
        try await broadcast(.running, to: rig, liveID: ContinueRig.betaLiveID)
        #expect(rig.vm.selectedContinueAction?.status == .claiming)
        sender.releaseList.signal()
        await claim.value
        #expect(await sender.promptTargets == [wireLiveID])
        await sender.completeSideQuestion()
    }

    private func offer(in rig: ContinueRig) async throws -> ContinueAction {
        try await rig.failRun()
        await rig.vm.refreshNow()
        #expect(rig.vm.selectedRebirthItem == nil)
        return try rig.availableAction()
    }

    private func holdClaimIfNeeded(_ claimed: Bool, action: ContinueAction, rig: ContinueRig,
                                   sender: ContinueBTWSender) async throws -> Task<Void, Never>? {
        guard claimed else { return nil }
        let task = try #require(rig.vm.activateContinue(action))
        await sender.listEntered.wait()
        #expect(rig.vm.selectedContinueAction?.status == .claiming)
        return task
    }

    private func assertFreshFailureOnly(_ old: ContinueAction, in rig: ContinueRig) async throws {
        await rig.vm.refreshNow()
        #expect(rig.vm.selectedContinueAction == nil)
        try await rig.failRun(status: 502)
        await rig.vm.refreshNow()
        let fresh = try rig.availableAction()
        #expect(fresh.id != old.id)
        #expect(rig.vm.activateContinue(old) == nil)
    }

    private func broadcast(_ status: SideQuestionStatus, to rig: ContinueRig, liveID: String) async throws {
        rig.attach.emit(.init(type: "side_question_event", value: .object([
            "type": .string("side_question_event"), "activeSessionId": .string(liveID),
            "event": .object(["id": .string("fake-external-side-question"), "status": .string(status.rawValue),
                              "question": .string("Fixture remote side question"), "answer": .string("")]),
        ])))
        try await rig.synchronizeRootEvents()
    }
}

private actor ContinueBTWSender: ContinueSessionSender {
    let listEntered = RebirthTestSignal()
    let releaseList = RebirthTestSignal()
    let startEntered = RebirthTestSignal()
    let releaseStart = RebirthTestSignal()
    private(set) var promptTargets: [String] = []
    private(set) var sideQuestionLiveID: String?
    private var sideQuestionRun: (id: String, question: String)?
    private var stream: AsyncThrowingStream<SideQuestionTurn, Error>.Continuation?

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        Issue.record("Unexpected ordinary prompt")
    }

    func openSavedSession(sessionPath: String) async throws -> String {
        throw DaemonClient.ClientError.unexpectedResponse("Unexpected wake")
    }

    func sendContinue(activeSessionId: String, message: String, admit: ContinueAdmission) async -> RebirthDeliveryOutcome {
        let sample = ContinueListSample(rows: [await ContinueRig.root], startedAt: .now)
        listEntered.signal()
        await releaseList.wait()
        let didDispatch = await MainActor.run {
            var dispatched = false
            _ = admit(sample) { dispatched = true; return true }
            return dispatched
        }
        if didDispatch { promptTargets.append(activeSessionId) }
        return didDispatch ? .accepted : .preAdmission
    }

    func startSideQuestion(activeSessionId: String, sideQuestionId: String, question: String,
                           previousTurns: [SideQuestionPreviousTurn]) async throws -> AsyncThrowingStream<SideQuestionTurn, Error> {
        sideQuestionLiveID = activeSessionId
        sideQuestionRun = (id: sideQuestionId, question: question)
        let (events, continuation) = AsyncThrowingStream<SideQuestionTurn, Error>.makeStream()
        stream = continuation
        startEntered.signal()
        await releaseStart.wait()
        return events
    }

    func completeSideQuestion() {
        guard let run = sideQuestionRun else { return }
        stream?.yield(.init(id: run.id, question: run.question, answer: "Fixture completed answer", status: .complete))
        stream?.finish()
        stream = nil
    }
}
