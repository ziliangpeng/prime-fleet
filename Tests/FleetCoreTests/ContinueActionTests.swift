import Foundation
import Observation
import Testing
@testable import FleetCore

private let continueLineagePath = "/tmp/fake-superseded.jsonl"

@MainActor
@Suite(.timeLimit(.minutes(1))) struct ContinueActionTests {
    @Test(arguments: [SidebarListKind.sessions, .bots])
    func verifiedRootCanContinueWithoutEnablingRebirth(_ tab: SidebarListKind) async throws {
        let daemon = try RebirthWireFixture(holdList: true, daemonRows: [ContinueRig.lineageRoot])
        defer { daemon.stop() }
        let rig = try ContinueRig(tab: tab, sender: daemon.sender, lineage: true)
        defer { rig.close() }
        await rig.refreshAndAttach()
        let beforeFailure = await rig.roster.refresh()
        try await rig.failRun(status: tab == .sessions ? 429 : 502)
        rig.vm.applyRosterSnapshot(beforeFailure)
        #expect(rig.vm.selectedContinueAction == nil)
        let snapshot = await rig.vm.refreshNow()
        #expect(snapshot.continueSample?.rows.contains(ContinueRig.lineageRoot) == true)
        #expect(rig.vm.selectedRebirthItem == nil)
        let action = try rig.availableAction()
        #expect(rig.vm.conversation.items.contains { if case .error = $0 { true } else { false } })
        let key = try #require(rig.vm.selectedKey)
        rig.vm.setDraft("Unsent fixture draft", for: key)
        #expect(daemon.commands.isEmpty)
        let request = try #require(rig.vm.activateContinue(action))
        #expect(rig.vm.selectedContinueAction?.status == .claiming)
        #expect(rig.vm.activateContinue(action) == nil)
        await daemon.listEntered.wait()
        #expect(daemon.commands == [.object(["type": .string("list"), "all": .bool(false)])])
        daemon.listRelease.signal()
        await request.value
        #expect(daemon.commandTypes == ["list", "prompt"])
        #expect(daemon.commands.last == .object([
            "type": .string("prompt"), "activeSessionId": .string(wireLiveID),
            "message": .string("Continue from where you left off."),
            "streamingBehavior": .string("followUp"), "queueIfBusy": .bool(true),
        ]))
        #expect(rig.vm.draft(for: key) == "Unsent fixture draft")
        await rig.vm.refreshNow()
        #expect(rig.vm.selectedContinueAction == nil)
        #expect(rig.vm.activateContinue(action) == nil)
    }

    @Test func sessionsWithNoFleetFileUseFreshRawListForPresentationAndAdmission() async throws {
        let listDaemon = try RebirthWireFixture(daemonRows: [ContinueRig.root])
        defer { listDaemon.stop() }
        let finalDaemon = try RebirthWireFixture(daemonRows: [ContinueRig.root])
        defer { finalDaemon.stop() }
        let rig = try ContinueRig(sender: finalDaemon.sender)
        defer { rig.close() }
        await rig.refreshAndAttach()
        #expect(!FileManager.default.fileExists(atPath: rig.roster.fleetFile.url.path))
        try await rig.failRun()
        await rig.lister.useWireList(socketPath: listDaemon.socketPath)
        let startedAfterFailure = ContinuousClock.now
        let snapshot = await rig.vm.refreshNow()
        #expect(snapshot.failure == nil)
        #expect(snapshot.bots.isEmpty)
        #expect(snapshot.rebirthEvidence == nil)
        let sample = try #require(snapshot.continueSample)
        #expect(sample.rows == [ContinueRig.root])
        #expect(sample.startedAt >= startedAfterFailure)
        let request = try #require(rig.vm.activateContinue(try rig.availableAction()))
        await request.value
        #expect(listDaemon.commandTypes == ["list"])
        #expect(listDaemon.commands.first?["all"] == .bool(true))
        #expect(finalDaemon.commandTypes == ["list", "prompt"])
        #expect(finalDaemon.commands.first?["all"] == .bool(false))
    }

    @Test func harmlessSessionsAliasKeepsOneOfferOnTheSameAttachment() async throws {
        let rig = try ContinueRig(aliasInBots: true)
        defer { rig.close() }
        await rig.refreshAndAttach()
        try await rig.failRun()
        await rig.vm.refreshNow()
        let action = try rig.availableAction()
        try #require(rig.vm.select(key: wireDurableID, in: .bots))
        #expect(rig.vm.selectedEntry?.kind == .sessions)
        #expect(rig.vm.connectionState == .attached)
        #expect(try rig.availableAction().id == action.id)
        await rig.sender.releaseList.open()
        let task = try #require(rig.vm.activateContinue(action))
        await task.value
        #expect(await rig.sender.continueWrites.map(\.liveID) == [wireLiveID])
    }

    @Test func selectionDuringHelloDoesNotSendToTheOldRootOrItsSuccessor() async throws {
        let daemon = try RebirthWireFixture(holdHello: true, daemonRows: [ContinueRig.root])
        defer { daemon.stop() }
        let rig = try ContinueRig(sender: daemon.sender)
        defer { rig.close() }
        await rig.refreshAndAttach()
        try await rig.failRun()
        await rig.vm.refreshNow()
        let action = try rig.availableAction()
        let request = try #require(rig.vm.activateContinue(action))
        await daemon.helloEntered.wait()
        defer { daemon.helloRelease.signal() }
        #expect(daemon.commands.isEmpty)
        rig.vm.select(ContinueRig.betaID)
        daemon.helloRelease.signal()
        await request.value
        #expect(!daemon.commandTypes.contains("prompt"))
        #expect(rig.vm.selectedContinueAction == nil)
        #expect(rig.vm.activateContinue(action) == nil)
    }

    enum AdmissionRace: CaseIterable, Sendable {
        case selection, childView, rebind, workerRestart, bufferedDisconnect, bufferedTurn, localStop
    }

    @Test(arguments: AdmissionRace.allCases)
    func claimIsFencedAtHandoff(_ race: AdmissionRace) async throws {
        let rig = try ContinueRig(lineage: race == .childView)
        defer { rig.close() }
        await rig.refreshAndAttach(includeChild: race == .childView)
        try await rig.failRun()
        await rig.vm.refreshNow()
        let action = try rig.availableAction()
        let request = try #require(rig.vm.activateContinue(action))
        await rig.sender.listEntered.wait()
        switch race {
        case .selection:
            rig.vm.select(ContinueRig.betaID)
            try await rig.waitForRoot(ContinueRig.betaLiveID)
        case .childView:
            rig.vm.selectSubagentNode(ContinueRig.childLiveID)
            try #require(rig.vm.isViewingSubagentChild)
            #expect(rig.vm.selectedContinueAction == nil)
        case .rebind:
            rig.attach.emit(.init(type: "session_binding", value: .object([
                "type": .string("session_binding"), "previousActiveSessionId": .string(wireLiveID),
                "activeSessionId": .string("fake-live-successor"), "sessionId": .string(wireDurableID),
                "sessionFile": .string(wireRootFile),
            ])))
            try await rig.synchronizeRootEvents()
        case .workerRestart:
            await rig.lister.setRows([continueRoot(["workerInstanceId": .string("fake-instance-replacement")]), ContinueRig.beta])
            await rig.vm.refreshNow()
        case .bufferedDisconnect:
            await rig.sender.setBeforeAdmission { [attach = rig.attach] in attach.disconnect() }
        case .bufferedTurn:
            let nextTurn = rig.makeFrame("agent_start")
            await rig.sender.setBeforeAdmission { [attach = rig.attach] in attach.emit(nextTurn) }
        case .localStop:
            rig.vm.noteContinueRootStop(durableID: wireDurableID, liveID: wireLiveID)
        }
        await rig.sender.releaseList.open()
        await request.value
        #expect(await rig.sender.continueWrites == [])
        #expect(await rig.sender.openCalls == 0)
        #expect(rig.vm.activateContinue(action) == nil)
        if race == .childView { rig.vm.selectSubagentNode(nil) }
        if race == .selection {
            rig.vm.select(wireDurableID)
            try await rig.waitForRoot(wireLiveID)
        }
        if race == .bufferedTurn { try await rig.synchronizeRootEvents() }
        await rig.vm.refreshNow()
        #expect(rig.vm.selectedContinueAction == nil)
        #expect(rig.vm.activateContinue(action) == nil)
    }

    @Test(arguments: [false, true])
    func competingPromptACKCannotRestoreCapturedContinue(ackBeforeFinalList: Bool) async throws {
        let rig = try ContinueRig()
        defer { rig.close() }
        await rig.refreshAndAttach()
        try await rig.failRun()
        await rig.vm.refreshNow()
        let action = try rig.availableAction()
        let key = try #require(rig.vm.selectedKey)
        let request = try #require(rig.vm.activateContinue(action))
        await rig.sender.listEntered.wait()
        let ordinary = Task { await rig.vm.sendQuickReply("Fixture competing prompt") }
        await rig.sender.ordinaryEntered.wait()
        #expect(rig.vm.isSending(key))
        if ackBeforeFinalList {
            await rig.sender.releaseOrdinary.open()
            await ordinary.value
        }
        await rig.sender.releaseList.open()
        await request.value
        if !ackBeforeFinalList {
            await rig.sender.releaseOrdinary.open()
            await ordinary.value
        }
        #expect(!rig.vm.isSending(key))
        #expect(rig.vm.pendingMessages(for: key).count == 1)
        let ordinaryWrites = await rig.sender.ordinaryWrites
        #expect(ordinaryWrites == [.init(liveID: wireLiveID, message: "Fixture competing prompt", mode: .steer)])
        #expect(rig.vm.activateContinue(action) == nil)
        try await rig.clearBubbleWithoutDelivery(key: key)
        #expect(rig.vm.selectedContinueAction == nil)
        #expect(rig.vm.activateContinue(action) == nil)
        #expect(await rig.sender.continueWrites == [])
    }

    @Test func postACKMarkerAloneVetoesAnOtherwiseEligibleFreshEpisode() async throws {
        let ordinaryDaemon = try RebirthWireFixture()
        defer { ordinaryDaemon.stop() }
        let rig = try ContinueRig()
        defer { rig.close() }
        await rig.sender.setOrdinarySender(ordinaryDaemon.sender)
        await rig.refreshAndAttach()
        let key = try #require(rig.vm.selectedKey)
        #expect(rig.vm.selectedContinueAction == nil) // No prior offer or claim.
        let ordinaryWire = try await rig.acknowledgeOrdinary()
        #expect(ordinaryDaemon.commands == [.object([
            "type": .string("prompt"), "activeSessionId": .string(wireLiveID), "message": .string(ordinaryWire),
            "streamingBehavior": .string("steer"), "queueIfBusy": .bool(true),
        ])])
        #expect(rig.vm.pendingMessages(for: key).count == 1)
        try await rig.clearBubbleWithoutDelivery(key: key)
        #expect(!rig.vm.isSending(key))
        #expect(rig.vm.pendingMessages(for: key).isEmpty)
        #expect(rig.vm.connectionState == .attached)
        #expect(rig.vm.selectedEntry?.activeSessionId == wireLiveID)
        try await rig.failRun(status: 502, userEcho: "Unrelated fixture prompt")
        await rig.vm.refreshNow()
        #expect(rig.vm.selectedContinueAction == nil)
        #expect(await rig.sender.continueWrites == [])

        // Same worker, same raw eligibility, but the ordinary delivery is now witnessed.
        try await rig.failRun(status: 502, userEcho: ordinaryWire)
        await rig.vm.refreshNow()
        await rig.sender.releaseList.open()
        let task = try #require(rig.vm.activateContinue(try rig.availableAction()))
        await task.value
        #expect(await rig.sender.continueWrites.map(\.liveID) == [wireLiveID])
    }

    @Test func ordinaryPromptsOwnInRunEchoAllowsItsOwnLaterFailure() async throws {
        let rig = try ContinueRig()
        defer { rig.close() }
        await rig.refreshAndAttach()
        let key = try #require(rig.vm.selectedKey)
        let ordinaryWire = try await rig.acknowledgeOrdinary()
        #expect(rig.vm.pendingMessages(for: key).count == 1)
        try await rig.failRun(status: 429, userEcho: ordinaryWire)
        #expect(rig.vm.pendingMessages(for: key).isEmpty)
        await rig.vm.refreshNow()
        await rig.sender.releaseList.open()
        let task = try #require(rig.vm.activateContinue(try rig.availableAction()))
        await task.value
        #expect(await rig.sender.continueWrites.map(\.liveID) == [wireLiveID])
    }

    @Test func continueEchoBeforeItsACKClearsTheBubbleOnce() async throws {
        // #331 review: the Continue prompt goes out with the handoff, so its
        // echo can arrive before the RPC settles — the bubble must clear on
        // that echo, not stay as a duplicate until the request finishes.
        let rig = try ContinueRig()
        defer { rig.close() }
        await rig.refreshAndAttach()
        try await rig.failRun()
        await rig.vm.refreshNow()
        let action = try rig.availableAction()
        let key = try #require(rig.vm.selectedKey)
        await rig.sender.holdOutcomeAfterHandoff()

        let request = try #require(rig.vm.activateContinue(action))
        await rig.sender.listEntered.wait()
        await rig.sender.releaseList.open()
        await rig.sender.outcomeEntered.wait() // handed off, bubble created, ACK pending
        #expect(rig.vm.pendingMessages(for: key).count == 1)

        // The daemon echoes the Continue prompt before the RPC result.
        rig.emitFailedRun(userContent: .string("Continue from where you left off."))
        try await awaitContinueState { rig.vm.pendingMessages(for: key).isEmpty }

        // The settled ACK does not resurrect a duplicate bubble.
        await rig.sender.releaseOutcome.open()
        await request.value
        #expect(rig.vm.pendingMessages(for: key).isEmpty)
        #expect(await rig.sender.continueWrites.map(\.liveID) == [wireLiveID])
    }

    @Test func parkedVoiceAndSettingsWorkBlockContinue() async throws {
        let rig = try ContinueRig(statusController: ContinueStatusFixture())
        defer { rig.close() }
        await rig.refreshAndAttach()
        let entry = try #require(rig.vm.selectedEntry)
        rig.vm.startVoiceRecording(for: entry)
        guard case .recording = rig.vm.voiceInputState else {
            Issue.record("Expected the fixture recorder to start")
            return
        }
        try await rig.failRun()
        await rig.vm.refreshNow()
        #expect(rig.vm.selectedContinueAction == nil)
        rig.vm.cancelVoiceRecording()
        let voiceSettled = try rig.availableAction()

        await rig.lister.setRows([continueRoot(["isQuotaParked": .bool(true)]), ContinueRig.beta])
        await rig.vm.refreshNow()
        #expect(rig.vm.selectedContinueAction == nil)
        #expect(rig.vm.activateContinue(voiceSettled) == nil)
        await rig.lister.setRows([ContinueRig.root, ContinueRig.beta])
        await rig.vm.refreshNow()
        let valid = try rig.availableAction()
        let request = try #require(rig.vm.activateContinue(valid))
        await rig.sender.listEntered.wait()
        await rig.vm.setThinkingLevel(to: .high)
        await rig.sender.releaseList.open()
        await request.value
        #expect(rig.vm.selectedContinueAction == nil)
        #expect(await rig.sender.continueWrites.isEmpty)
    }

    @Test func continuePromptCanStartAndFailBeforeItsACKWithoutLosingTheNewOffer() async throws {
        let firstDaemon = try RebirthWireFixture(daemonRows: [ContinueRig.root], promptReply: .hold)
        defer { firstDaemon.stop() }
        let sender = ContinueSwitchableSender(wire: firstDaemon.sender)
        let rig = try ContinueRig(sender: sender)
        defer { rig.close() }
        await rig.refreshAndAttach()
        try await rig.failRun()
        await rig.vm.refreshNow()
        let firstAction = try rig.availableAction()
        let first = try #require(rig.vm.activateContinue(firstAction))
        await firstDaemon.promptEntered.wait()
        defer { firstDaemon.promptRelease.signal() }
        let wire = try #require(firstDaemon.commands.last?["message"]?.stringValue)
        try await rig.failRun(status: 502, userEcho: wire)
        await rig.vm.refreshNow()
        #expect(rig.vm.selectedContinueAction == nil) // First prompt RPC remains in flight.
        firstDaemon.promptRelease.signal()
        await first.value
        let nextAction = try rig.availableAction()
        #expect(nextAction.id != firstAction.id)
        #expect(rig.vm.activateContinue(firstAction) == nil)

        let nextDaemon = try RebirthWireFixture(daemonRows: [ContinueRig.root])
        defer { nextDaemon.stop() }
        await sender.setWire(nextDaemon.sender)
        let next = try #require(rig.vm.activateContinue(nextAction))
        await next.value
        #expect(firstDaemon.commandTypes == ["list", "prompt"])
        #expect(nextDaemon.commandTypes == ["list", "prompt"])
    }

    enum HandoffResult: CaseIterable, Sendable {
        case knownRefusal, lostReply, malformedReply

        var wireReply: RebirthWireFixture.PromptReply {
            switch self {
            case .knownRefusal: .updateRestarting
            case .lostReply: .disconnect
            case .malformedReply: .typeless
            }
        }
    }

    @Test(arguments: HandoffResult.allCases)
    func receiptControlsWhetherTheSameFailureCanBeActivatedAgain(_ outcome: HandoffResult) async throws {
        let daemon = try RebirthWireFixture(daemonRows: [ContinueRig.root], promptReply: outcome.wireReply)
        defer { daemon.stop() }
        let sender = ContinueSwitchableSender(wire: daemon.sender)
        let rig = try ContinueRig(sender: sender)
        defer { rig.close() }
        await rig.refreshAndAttach()
        try await rig.failRun()
        await rig.vm.refreshNow()
        let original = try rig.availableAction()
        let task = try #require(rig.vm.activateContinue(original))
        await task.value
        #expect(daemon.commandTypes == ["list", "prompt"])
        await rig.vm.refreshNow()
        #expect(rig.vm.activateContinue(original) == nil)
        let result = try #require(rig.vm.selectedContinueAction)
        #expect(rig.vm.selectedContinueAction?.status == (outcome == .knownRefusal ? .notSent : .deliveryUnknown))
        #expect(daemon.commandTypes == ["list", "prompt"]) // No automatic resend.

        let nextDaemon = try RebirthWireFixture(daemonRows: [ContinueRig.root])
        defer { nextDaemon.stop() }
        await sender.setWire(nextDaemon.sender)
        if outcome != .knownRefusal {
            #expect(rig.vm.activateContinue(result) == nil)
            #expect(nextDaemon.commands.isEmpty)
            try await rig.failRun(userEcho: "Unrelated fixture prompt")
            await rig.vm.refreshNow()
            #expect(rig.vm.selectedContinueAction == nil) // An unrelated run cannot settle the unknown write.
            #expect(nextDaemon.commands.isEmpty)
            let possiblePriorWrite = try #require(daemon.commands.last?["message"]?.stringValue)
            try await rig.failRun(userEcho: possiblePriorWrite) // A fresh failure of the witnessed prompt.
            await rig.vm.refreshNow()
        }
        let retryAction = try #require(rig.vm.selectedContinueAction)
        #expect(retryAction.canActivate)
        let retry = try #require(rig.vm.activateContinue(retryAction))
        await retry.value
        #expect(nextDaemon.commandTypes == ["list", "prompt"])
        #expect(rig.vm.selectedContinueAction == nil)
    }

    @Test func unknownContinueDeliveryRecoversAfterANewFailureAndFullIdleCycle() async throws {
        let daemon = try RebirthWireFixture(daemonRows: [ContinueRig.root], promptReply: .disconnect)
        defer { daemon.stop() }
        let rig = try ContinueRig(sender: ContinueSwitchableSender(wire: daemon.sender))
        defer { rig.close() }
        await rig.refreshAndAttach()
        try await rig.failRun()
        await rig.vm.refreshNow()
        let original = try rig.availableAction()
        let request = try #require(rig.vm.activateContinue(original))
        await request.value
        #expect(daemon.commandTypes == ["list", "prompt"])
        #expect(rig.vm.sendingEntries.isEmpty)
        let unknown = try #require(rig.vm.selectedContinueAction)
        #expect(unknown.status == .deliveryUnknown)
        #expect(!unknown.canActivate)
        #expect(rig.vm.activateContinue(original) == nil)
        await rig.vm.refreshNow()
        await rig.vm.refreshNow()
        #expect(rig.vm.selectedContinueAction == unknown)
        #expect(daemon.commandTypes == ["list", "prompt"])

        try await rig.failRun(status: 502)
        let queuedRow = RosterWork.queued.row
        await rig.lister.setRows([queuedRow, ContinueRig.beta])
        await rig.vm.refreshNow()
        #expect(rig.vm.selectedContinueAction == nil)
        let held = await rig.lister.holdNextRead()
        defer { Task { await held.release.open() } }
        let lateRead = Task { await rig.vm.refreshNow() }
        await held.entered.wait()
        await rig.lister.setRows([ContinueRig.root, ContinueRig.beta])
        let idle = await rig.vm.refreshNow()
        #expect(rig.vm.selectedContinueAction == nil)
        rig.vm.applyRosterSnapshot(idle)
        #expect(rig.vm.selectedContinueAction == nil)
        await held.release.open()
        let late = await lateRead.value
        #expect(late.continueSample?.rows.first == queuedRow)
        let lateStartedAt = try #require(late.continueSample?.startedAt)
        let idleStartedAt = try #require(idle.continueSample?.startedAt)
        #expect(lateStartedAt < idleStartedAt)

        // Both idle requests start before either arrives, even though the
        // newer request is delivered second. Only the first can count.
        let first = await rig.lister.holdNextRead()
        defer { Task { await first.release.open() } }
        let firstRead = Task { await rig.vm.refreshNow() }
        await first.entered.wait()
        let overlap = await rig.lister.holdNextRead()
        defer { Task { await overlap.release.open() } }
        let overlappingRead = Task { await rig.vm.refreshNow() }
        await overlap.entered.wait()
        await first.release.open()
        _ = await firstRead.value
        #expect(rig.vm.selectedContinueAction == nil)
        await overlap.release.open()
        _ = await overlappingRead.value
        #expect(rig.vm.selectedContinueAction == nil)

        await rig.vm.refreshNow()
        let recovered = try rig.availableAction()
        #expect(recovered.canActivate)
        #expect(recovered.id != original.id)
        #expect(rig.attach.rootAttachmentCount == 1)
        #expect(daemon.commandTypes == ["list", "prompt"])
    }

    @Test(arguments: [true, false])
    func unresolvedContinueBlocksRebirthAfterTheRPCSettles(acknowledged: Bool) async throws {
        let daemon = try RebirthWireFixture(daemonRows: [ContinueRig.root], promptReply: acknowledged ? .ok : .disconnect)
        defer { daemon.stop() }
        let rig = try ContinueRig(tab: .bots, sender: daemon.sender, rebirthEnabled: true)
        defer { rig.close() }
        await rig.refreshAndAttach()
        try await waitForChange { rig.vm.connectionState != .attaching }
        try #require(rig.vm.connectionState == .attached)

        try await settleFailure(in: rig)
        try #require(rig.vm.selectedRebirthItem == .available(name: wireBotName))
        let rebirth = try #require(rig.vm.stageRebirth())
        let action = try rig.availableAction()
        let request = try #require(rig.vm.activateContinue(action))
        await request.value
        try #require(daemon.commandTypes == ["list", "prompt"])
        let wireText = try #require(daemon.commands.last?["message"]?.stringValue)
        #expect(rig.vm.sendingEntries.isEmpty)
        #expect(rig.vm.selectedContinueAction?.status == (acknowledged ? nil : .deliveryUnknown))
        await rig.vm.refreshNow()

        #expect(rig.vm.selectedRebirthItem == nil)
        try #require(rig.vm.isStagingRebirth(rebirth))
        let blocked = rig.vm.confirmRebirth(rebirth)
        #expect(blocked == nil)
        await blocked?.value
        #expect(rig.vm.stageRebirth() == nil)
        #expect(daemon.commandTypes == ["list", "prompt"])

        try await settleFailure(in: rig, userEcho: wireText)
        #expect(rig.vm.selectedRebirthItem == .available(name: wireBotName))
        #expect(rig.vm.stageRebirth() != nil)
        #expect(daemon.commandTypes == ["list", "prompt"])
    }

    @Test func oneEchoCannotSettleIdenticalContinueAndOrdinaryPrompts() async throws {
        let continueDaemon = try RebirthWireFixture(daemonRows: [ContinueRig.root])
        defer { continueDaemon.stop() }
        let ordinaryDaemon = try RebirthWireFixture()
        defer { ordinaryDaemon.stop() }
        // The socket fixture accepts one connection, so each RPC gets its own socket.
        let sender = TwoPromptWireSender(ordinary: ordinaryDaemon.sender, followUp: continueDaemon.sender)
        let rig = try ContinueRig(tab: .bots, sender: sender, rebirthEnabled: true)
        defer { rig.close() }
        await rig.refreshAndAttach()
        try await waitForChange { rig.vm.connectionState != .attaching }
        try #require(rig.vm.connectionState == .attached)
        try await settleFailure(in: rig)

        let followUp = try #require(rig.vm.activateContinue(try rig.availableAction()))
        await followUp.value
        try #require(continueDaemon.commandTypes == ["list", "prompt"])
        let wireText = try #require(continueDaemon.commands.last?["message"]?.stringValue)
        await rig.vm.sendQuickReply(wireText)
        try #require(ordinaryDaemon.commandTypes == ["prompt"])
        try #require(ordinaryDaemon.commands.last?["message"] == .string(wireText))
        #expect(rig.vm.sendingEntries.isEmpty)

        // Each simulated turn supplies a paired start/end for one user message.
        try await settleFailure(in: rig, userEcho: wireText)
        #expect(rig.vm.selectedContinueAction == nil)
        #expect(rig.vm.selectedRebirthItem == nil)
        try await settleFailure(in: rig, userEcho: wireText, echoOffset: 2)
        // Continue keeps its shipped rule: two identical candidates stay ambiguous.
        #expect(rig.vm.selectedContinueAction == nil)
        #expect(rig.vm.selectedRebirthItem == .available(name: wireBotName))
        #expect(continueDaemon.commandTypes == ["list", "prompt"])
        #expect(ordinaryDaemon.commandTypes == ["prompt"])
    }

    enum BadEcho: CaseIterable, Sendable { case valid, noCursor, otherGeneration, replayed, wrongMetaRoute }

    @Test(arguments: BadEcho.allCases, [false, true])
    func unverifiedEchoNeverReoffersContinue(_ bad: BadEcho, rebirthEnabled: Bool) async throws {
        let daemon = try RebirthWireFixture(daemonRows: [ContinueRig.root])
        defer { daemon.stop() }
        let rig = try ContinueRig(tab: .bots, sender: daemon.sender, rebirthEnabled: rebirthEnabled)
        defer { rig.close() }
        await rig.refreshAndAttach()
        try await waitForChange { rig.vm.connectionState != .attaching }
        try await settleFailure(in: rig)
        let request = try #require(rig.vm.activateContinue(try rig.availableAction()))
        await request.value
        let wireText = try #require(daemon.commands.last?["message"]?.stringValue)
        let frame = rig.makeFrame("message_end", ["message": continueHistoryMessage(wireText, at: ContinueRig.now.addingTimeInterval(1))])
        var value = frame.value.objectValue!
        var meta = value["meta"]!.objectValue!
        switch bad {
        case .valid: break
        case .noCursor: meta = [:]
        case .otherGeneration:
            meta["cursor"] = .object(["generation": .string("fake-generation-beta"), "sequence": .int(1)])
        case .replayed: value["replayed"] = .bool(true)
        case .wrongMetaRoute: meta["activeSessionId"] = .string("fake-other-live")
        }
        value["meta"] = .object(meta)
        if bad == .otherGeneration {
            // A foreign cursor generation is a worker-replacement signal
            // (#331): the frame starts one immediate fresh attach, and a
            // barrier emitted behind it on the old socket can be dropped by
            // that detach window — the fresh snapshot supersedes it — so the
            // barrier watermark is not a reliable sync point. Hold the
            // replacement attach instead: its arrival is the bad frame's own
            // observable effect, and the hold replaces the detach race with
            // a deterministic sequence. A regression that stops the frame
            // from scheduling the replacement hangs here and fails at the
            // time limit.
            let held = rig.attach.holdNextRootAttachment()
            rig.attach.emit(DaemonEventFrame(type: "session_event", value: .object(value)))
            await held.entered.wait()
            await held.release.open()
            try await waitForChange { rig.vm.connectionState == .attached }
        } else {
            rig.attach.emit(DaemonEventFrame(type: "session_event", value: .object(value)))
            let barrier = rig.makeFrame("fixture_event_barrier")
            rig.attach.emit(barrier)
            try await waitForChange { rig.vm.conversation.lastEventSequence == barrier.eventSequence }
        }
        rig.vm.retryAttach() // A fresh binding, so only the ledger can hide Continue.
        try await waitForChange { rig.vm.connectionState != .attaching }
        try await settleFailure(in: rig)
        #expect((rig.vm.selectedContinueAction != nil) == (bad == .valid))
    }

    enum ContinueRebirthRecovery: CaseIterable, Sendable { case replacement, detachedHistory }

    @Test(arguments: ContinueRebirthRecovery.allCases)
    func verifiedEvidenceReleasesTheContinueRebirthVeto(_ recovery: ContinueRebirthRecovery) async throws {
        let daemon = try RebirthWireFixture(daemonRows: [ContinueRig.root])
        defer { daemon.stop() }
        let rig = try ContinueRig(tab: .bots, sender: daemon.sender, rebirthEnabled: true)
        defer { rig.close() }
        await rig.refreshAndAttach()
        try await waitForChange { rig.vm.connectionState != .attaching }
        try #require(rig.vm.connectionState == .attached)
        try await settleFailure(in: rig)
        try #require(rig.vm.selectedRebirthItem == .available(name: wireBotName))
        let continuation = try #require(rig.vm.activateContinue(try rig.availableAction()))
        await continuation.value
        try #require(daemon.commandTypes == ["list", "prompt"])
        let wireText = try #require(daemon.commands.last?["message"]?.stringValue)
        await rig.vm.refreshNow()
        #expect(rig.vm.selectedRebirthItem == nil) // Same-worker idle does not settle it.

        switch recovery {
        case .replacement:
            let successorID = "fake-instance-successor"
            let successor = continueRoot(["workerInstanceId": .string(successorID)])
            await rig.lister.setRows([ContinueRig.root, successor, ContinueRig.beta])
            let ambiguous = await rig.vm.refreshNow()
            #expect(ambiguous.rebirthEvidence?.provesWorkerStopped(durableID: wireDurableID,
                liveID: wireLiveID, instanceID: "fake-instance-1") == false)
            #expect(rig.vm.selectedRebirthItem == nil)
            #expect(rig.attach.rootAttachmentCount == 1)
            rig.attach.configureRootSnapshot(instanceID: successorID)
            await rig.lister.setRows([successor, ContinueRig.beta])
            let confirmed = await rig.vm.refreshNow()
            #expect(confirmed.rebirthEvidence?.provesWorkerStopped(durableID: wireDurableID,
                liveID: wireLiveID, instanceID: "fake-instance-1") == true)
            try await waitForChange { rig.vm.connectionState != .attaching }
            #expect(rig.attach.rootAttachmentCount == 2)
        case .detachedHistory:
            let mismatched = continueHistoryMessage(wireText + " fixture mismatch", at: ContinueRig.now.addingTimeInterval(1))
            let stale = continueHistoryMessage(wireText, at: ContinueRig.now.addingTimeInterval(-1))
            rig.attach.configureRootSnapshot(messages: [mismatched, stale])
            rig.vm.retryAttach()
            try await waitForChange { rig.vm.connectionState != .attaching }
            try #require(rig.vm.connectionState == .attached)
            try await settleFailure(in: rig)
            await rig.vm.refreshNow()
            #expect(rig.vm.selectedRebirthItem == nil)
            #expect(rig.vm.selectedContinueAction == nil)

            let match = continueHistoryMessage(wireText, at: ContinueRig.now.addingTimeInterval(1))
            rig.attach.configureRootSnapshot(messages: [mismatched, stale, match])
            rig.vm.retryAttach()
            try await rig.waitForRoot(wireLiveID)
            #expect(rig.attach.rootAttachmentCount == 3)
            try await settleFailure(in: rig)
            #expect(try rig.availableAction().canActivate)
        }
        try #require(rig.vm.connectionState == .attached)
        #expect(rig.vm.selectedRebirthItem == .available(name: wireBotName))
        #expect(rig.vm.stageRebirth() != nil)
        #expect(daemon.commandTypes == ["list", "prompt"])
    }

    enum OrdinaryHistory: CaseIterable, Sendable { case fresh, empty, older, mixedContent }

    @Test(arguments: OrdinaryHistory.allCases)
    func reattachSnapshotReleasesSettledOrdinaryDelivery(_ history: OrdinaryHistory) async throws {
        let rig = try ContinueRig()
        defer { rig.close() }
        await rig.refreshAndAttach()
        try await rig.waitForRoot(wireLiveID)
        let text = try await rig.acknowledgeOrdinary()
        #expect(await rig.sender.ordinaryWrites == [.init(liveID: wireLiveID, message: text, mode: .steer)])
        #expect(rig.vm.sendingEntries.isEmpty)

        let fresh = continueHistoryMessage(text, at: ContinueRig.now.addingTimeInterval(1))
        let messages: [JSONValue]
        switch history {
        case .fresh: messages = [fresh]
        case .empty: messages = []
        case .older: messages = [continueHistoryMessage(text, at: ContinueRig.now.addingTimeInterval(-1))]
        case .mixedContent:
            var mixed = try #require(fresh.objectValue)
            mixed["content"] = .array([
                .object(["type": .string("text"), "text": .string(text)]),
                .object(["type": .string("image"), "mimeType": .string("image/png"), "data": .string("AA==")]),
            ])
            messages = [.object(mixed)]
        }
        try await switchAwayAndBack(in: rig, messages: messages)
        #expect(rig.attach.rootAttachmentCount == 2)
        #expect(rig.vm.selectedContinueAction == nil)
        try await settleFailure(in: rig)
        if history != .fresh {
            await rig.vm.refreshNow() // A second idle read cannot age out an ordinary send.
            #expect(rig.vm.selectedContinueAction == nil)
            try await settleFailure(in: rig, userEcho: text, echoOffset: 2)
        }
        #expect(try rig.availableAction().canActivate)
        #expect(await rig.sender.ordinaryWrites.count == 1)
        #expect(await rig.sender.continueWrites.isEmpty)
    }

    @Test func reattachSnapshotReleasesSettledContinueDelivery() async throws {
        let rig = try ContinueRig()
        defer { rig.close() }
        await rig.refreshAndAttach()
        try await rig.waitForRoot(wireLiveID)
        let text = try await acknowledgeContinue(in: rig)
        let echo = continueHistoryMessage(text, at: ContinueRig.now.addingTimeInterval(1))
        try await switchAwayAndBack(in: rig, messages: [echo])
        #expect(rig.vm.selectedContinueAction == nil)
        try await settleFailure(in: rig)
        #expect(try rig.availableAction().canActivate)
        #expect(await rig.sender.continueWrites.count == 1)
    }

    @Test(arguments: [false, true])
    func identicalContinuePromptsNeedDistinctSnapshotAndLiveWitnesses(secondWitnessIsLive: Bool) async throws {
        let rig = try ContinueRig()
        defer { rig.close() }
        await rig.refreshAndAttach()
        try await rig.waitForRoot(wireLiveID)
        let text = try await acknowledgeContinue(in: rig)
        try #require(await rig.acknowledgeOrdinary(text: text) == text)
        #expect(await rig.sender.ordinaryWrites.count == 1)
        #expect(rig.vm.sendingEntries.isEmpty)

        let first = continueHistoryMessage(text, at: ContinueRig.now.addingTimeInterval(1))
        try await switchAwayAndBack(in: rig, messages: [first, first])
        try await settleFailure(in: rig)
        #expect(rig.vm.selectedContinueAction == nil)
        rig.vm.retryAttach() // The same snapshot must not spend its witness again.
        try await rig.waitForRoot(wireLiveID)
        try await settleFailure(in: rig)
        #expect(rig.vm.selectedContinueAction == nil)
        try await settleFailure(in: rig, userEcho: text, echoOffset: 1)
        #expect(rig.vm.selectedContinueAction == nil)

        if secondWitnessIsLive {
            try await settleFailure(in: rig, userEcho: text, echoOffset: 2)
        } else {
            let second = continueHistoryMessage(text, at: ContinueRig.now.addingTimeInterval(2))
            rig.attach.configureRootSnapshot(messages: [first, second])
            rig.vm.retryAttach()
            try await rig.waitForRoot(wireLiveID)
            try await settleFailure(in: rig)
        }
        #expect(try rig.availableAction().canActivate)
        #expect(await rig.sender.continueWrites.count == 1)
        #expect(await rig.sender.ordinaryWrites.count == 1)
    }

    @Test func reattachSnapshotDoesNotReuseALiveWitness() async throws {
        let rig = try ContinueRig()
        defer { rig.close() }
        await rig.refreshAndAttach()
        try await rig.waitForRoot(wireLiveID)
        let unrelated = try await rig.acknowledgeOrdinary() // Keep the store's witness ledger alive.
        let text = try await rig.acknowledgeOrdinary(text: "Fixture repeated prompt")
        try await settleFailure(in: rig, userEcho: text, echoOffset: 1)
        try #require(await rig.acknowledgeOrdinary(text: text) == text)
        #expect(rig.vm.sendingEntries.isEmpty)
        let first = continueHistoryMessage(text, at: ContinueRig.now.addingTimeInterval(1))
        let other = continueHistoryMessage(unrelated, at: ContinueRig.now.addingTimeInterval(1))
        try await switchAwayAndBack(in: rig, messages: [first, other])
        try await settleFailure(in: rig)
        #expect(rig.vm.selectedContinueAction == nil)
        try await settleFailure(in: rig, userEcho: text, echoOffset: 2)
        #expect(try rig.availableAction().canActivate)
        #expect(await rig.sender.ordinaryWrites.count == 3)
        #expect(await rig.sender.continueWrites.isEmpty)
    }

    @Test func snapshotDoesNotReleaseContinueWhileItsSendRPCIsOpen() async throws {
        let rig = try ContinueRig()
        defer { rig.close() }
        await rig.refreshAndAttach()
        try await rig.waitForRoot(wireLiveID)
        let text = "Fixture in-flight prompt"
        let submit = Task { await rig.vm.sendQuickReply(text) }
        await rig.sender.ordinaryEntered.wait()
        defer { Task { await rig.sender.releaseOrdinary.open() } }
        let echo = continueHistoryMessage(text, at: ContinueRig.now.addingTimeInterval(1))
        try await switchAwayAndBack(in: rig, messages: [echo])
        #expect(!rig.vm.sendingEntries.isEmpty)
        await rig.sender.releaseOrdinary.open()
        await submit.value
        #expect(rig.vm.sendingEntries.isEmpty)
        try await settleFailure(in: rig)
        #expect(rig.vm.selectedContinueAction == nil) // ACK does not rescan history.
        rig.vm.retryAttach()
        try await rig.waitForRoot(wireLiveID)
        try await settleFailure(in: rig)
        #expect(try rig.availableAction().canActivate)
        #expect(await rig.sender.ordinaryWrites.count == 1)
        #expect(await rig.sender.continueWrites.isEmpty)
    }

    private func acknowledgeContinue(in rig: ContinueRig) async throws -> String {
        try await settleFailure(in: rig)
        let request = try #require(rig.vm.activateContinue(try rig.availableAction()))
        await rig.sender.releaseList.open()
        await request.value
        let writes = await rig.sender.continueWrites
        try #require(writes.count == 1)
        let write = try #require(writes.first)
        #expect(write.liveID == wireLiveID)
        #expect(write.mode == .followUp)
        #expect(rig.vm.sendingEntries.isEmpty)
        return write.message
    }

    private func switchAwayAndBack(in rig: ContinueRig, messages: [JSONValue]) async throws {
        rig.vm.select(ContinueRig.betaID)
        try await rig.waitForRoot(ContinueRig.betaLiveID)
        rig.attach.configureRootSnapshot(messages: messages)
        rig.vm.select(wireDurableID)
        try await rig.waitForRoot(wireLiveID)
    }

    private func continueHistoryMessage(_ text: String, at date: Date) -> JSONValue {
        .object(["role": .string("user"), "content": .string(text),
                 "timestamp": .double(date.timeIntervalSince1970 * 1_000)])
    }

    private func settleFailure(in rig: ContinueRig, userEcho: String? = nil, echoOffset: TimeInterval = 1) async throws {
        rig.emitFailedRun(userContent: userEcho.map(JSONValue.string), echoOffset: echoOffset)
        let barrier = rig.makeFrame("fixture_event_barrier")
        rig.attach.emit(barrier)
        try await waitForChange { rig.vm.conversation.lastEventSequence == barrier.eventSequence }
        await rig.vm.refreshNow()
    }

    private func waitForChange(until predicate: @MainActor () -> Bool) async throws {
        while true {
            try Task.checkCancellation()
            let changes = AsyncStream<Void>.makeStream()
            defer { changes.continuation.finish() }
            if withObservationTracking(predicate, onChange: { changes.continuation.yield(()) }) { return }
            var events = changes.stream.makeAsyncIterator()
            guard await events.next() != nil else { throw CancellationError() }
        }
    }

    enum RosterWork: CaseIterable, Sendable {
        case busy, queued, parked

        var row: JSONValue {
            switch self {
            case .busy:
                continueRoot(["activity": .string("working"), "isSessionActive": .bool(true)])
            case .queued:
                continueRoot(["unfinishedActionCount": .int(1), "sessionActions": .object([
                    "queuedCount": .int(1), "steering": .array([]),
                    "followUps": .array([.string("Fixture queued work")]),
                ])])
            case .parked:
                continueRoot(["isQuotaParked": .bool(true)])
            }
        }
    }

    @Test(arguments: RosterWork.allCases)
    func newerRosterWorkFencesCapturedIdleHandoffEvenAfterIdleReturns(_ work: RosterWork) async throws {
        let rig = try ContinueRig()
        defer { rig.close() }
        await rig.refreshAndAttach()
        try await rig.failRun()
        await rig.vm.refreshNow()
        let offered = try rig.availableAction()
        let request = try #require(rig.vm.activateContinue(offered))
        await rig.sender.listEntered.wait() // Its idle read started before either roster read below.
        await rig.lister.setRows([work.row, ContinueRig.beta])
        let conflict = await rig.vm.refreshNow()
        #expect(conflict.continueSample?.rows.first == work.row)
        await rig.lister.setRows([ContinueRig.root, ContinueRig.beta])
        let idle = await rig.vm.refreshNow()
        #expect(idle.continueSample?.rows.first == ContinueRig.root)
        await rig.sender.releaseList.open()
        await request.value
        #expect(await rig.sender.continueWrites.isEmpty)
        #expect(rig.vm.activateContinue(offered) == nil)
    }

    @Test func lateBusyRosterResponseWithdrawsOfferUntilANewReadStarts() async throws {
        let rig = try ContinueRig()
        defer { rig.close() }
        await rig.refreshAndAttach()
        try await rig.failRun()
        let busyRow = RosterWork.busy.row
        await rig.lister.setRows([busyRow, ContinueRig.beta])
        let held = await rig.lister.holdNextRead()
        let lateRead = Task { await rig.vm.refreshNow() }
        await held.entered.wait()

        // The later-started idle read returns before the held busy read.
        await rig.lister.setRows([ContinueRig.root, ContinueRig.beta])
        let earlyIdle = await rig.vm.refreshNow()
        let original = rig.vm.selectedContinueAction
        #expect(original?.status == .available)
        await held.release.open()
        let lateBusy = await lateRead.value
        #expect(lateBusy.continueSample?.rows.first == busyRow)
        let busyStartedAt = try #require(lateBusy.continueSample?.startedAt)
        let earlyIdleStartedAt = try #require(earlyIdle.continueSample?.startedAt)
        #expect(busyStartedAt < earlyIdleStartedAt)
        #expect(rig.vm.selectedContinueAction == nil)

        // A read started after receipt can recover, but not the captured action.
        await rig.vm.refreshNow()
        let renewed = try rig.availableAction()
        #expect(renewed.id != original?.id)
        rig.vm.applyRosterSnapshot(lateBusy) // Re-delivery, not another raw read.
        #expect(rig.vm.selectedContinueAction == renewed)
        let staleRequest = rig.vm.activateContinue(try #require(original))
        #expect(staleRequest == nil)
        if let staleRequest {
            await rig.sender.releaseList.open()
            await staleRequest.value
        }
        #expect(await rig.sender.continueWrites.isEmpty)
    }

    @Test func lateBusyRosterResponseFencesAnAlreadyStartedFinalIdleRead() async throws {
        let rig = try ContinueRig()
        defer { rig.close() }
        await rig.refreshAndAttach()
        try await rig.failRun()
        let busyRow = RosterWork.busy.row
        await rig.lister.setRows([busyRow, ContinueRig.beta])
        let held = await rig.lister.holdNextRead()
        defer { Task { await held.release.open() } }
        let lateRead = Task { await rig.vm.refreshNow() }
        await held.entered.wait()

        // A newer-started busy read sets a conflict; the ensuing idle read restores the offer.
        let earlierBusy = await rig.vm.refreshNow()
        #expect(earlierBusy.continueSample?.rows.first == busyRow)
        await rig.lister.setRows([ContinueRig.root, ContinueRig.beta])
        await rig.vm.refreshNow()
        let offered = try rig.availableAction()
        let request = try #require(rig.vm.activateContinue(offered))
        await rig.sender.listEntered.wait()

        // The oldest busy read now arrives while the final idle read is in flight.
        await held.release.open()
        let lateBusy = await lateRead.value
        await rig.sender.releaseList.open()
        await request.value
        #expect(lateBusy.continueSample?.rows.first == busyRow)
        let lateBusyStartedAt = try #require(lateBusy.continueSample?.startedAt)
        let earlierBusyStartedAt = try #require(earlierBusy.continueSample?.startedAt)
        #expect(lateBusyStartedAt < earlierBusyStartedAt)
        #expect(await rig.sender.continueWrites.isEmpty)
        #expect(rig.vm.activateContinue(offered) == nil)
    }

    @Test(arguments: [false, true])
    func latePreAttachmentBusyReplyOnlyFencesTheMatchingWorker(_ matchingWorker: Bool) async throws {
        let rig = try ContinueRig()
        defer { rig.close() }
        let busyRow = continueRoot([
            "activity": .string("working"), "isSessionActive": .bool(true),
            "workerInstanceId": matchingWorker ? ContinueRig.root["workerInstanceId"] : .string("fake-predecessor"),
        ])
        await rig.lister.setRows([busyRow, ContinueRig.beta])
        let held = await rig.lister.holdNextRead()
        defer { Task { await held.release.open() } }
        let preAttachmentRead = Task { await rig.vm.refreshNow() }
        await held.entered.wait()
        #expect(rig.attach.rootAttachmentCount == 0)

        await rig.lister.setRows([ContinueRig.root, ContinueRig.beta])
        await rig.refreshAndAttach()
        try await rig.failRun()
        await rig.vm.refreshNow()
        let offered = try rig.availableAction()
        let request = try #require(rig.vm.activateContinue(offered))
        await rig.sender.listEntered.wait()

        await held.release.open()
        let late = await preAttachmentRead.value
        #expect(late.continueSample?.rows.first == busyRow)
        await rig.sender.releaseList.open()
        await request.value
        #expect(await rig.sender.continueWrites.count == (matchingWorker ? 0 : 1))
        #expect(rig.attach.rootAttachmentCount == 1)
        if matchingWorker {
            // The conflict is a veto, not a reason to reset the bound root.
            await rig.vm.refreshNow()
            #expect(rig.vm.selectedContinueAction?.canActivate == true)
            #expect(rig.vm.activateContinue(offered) == nil)
        }
    }

    @Test func idleReadStartedBeforeBindingCannotOfferForBufferedFailure() async throws {
        let rig = try ContinueRig()
        defer { rig.close() }
        let attach = rig.attach.holdNextRootAttachment()
        defer { Task { await attach.release.open() } }
        await rig.refreshAndAttach()
        await attach.entered.wait()
        #expect(rig.vm.connectionState == .attaching)
        rig.emitFailedRun()
        let idleRead = await rig.lister.holdNextRead()
        defer { Task { await idleRead.release.open() } }
        let preBindRead = Task { await rig.vm.refreshNow() }
        await idleRead.entered.wait() // Raw list starts after failure receipt but before binding.
        await attach.release.open()
        try await rig.waitForRoot(wireLiveID)
        try await rig.synchronizeRootEvents() // The buffered failure has now been applied.
        await idleRead.release.open()
        let sample = await preBindRead.value
        #expect(sample.continueSample?.rows.first == ContinueRig.root)
        #expect(rig.vm.conversation.items.contains { if case .error = $0 { true } else { false } })
        #expect(rig.vm.selectedContinueAction == nil)
        await rig.vm.refreshNow()
        _ = try rig.availableAction()
        #expect(await rig.sender.continueWrites.isEmpty)
    }

    @Test func finalLiveOnlyListRejectsAnOtherwiseRecognizableSavedAlias() async throws {
        let saved = continueRoot([
            "activeSessionId": .string(wireDurableID), "lifecycle": .string("archived"),
            "workerState": nil, "workerInstanceId": nil,
        ])
        let rows = [ContinueRig.root, saved]
        let daemon = try RebirthWireFixture(daemonRows: rows)
        defer { daemon.stop() }
        let rig = try ContinueRig(sender: daemon.sender)
        defer { rig.close() }
        await rig.refreshAndAttach()
        try await rig.failRun()
        await rig.lister.setRows(rows)
        await rig.vm.refreshNow() // This saved alias is allowed on all:true only.
        let request = try #require(rig.vm.activateContinue(try rig.availableAction()))
        await request.value
        #expect(daemon.commands == [.object(["type": .string("list"), "all": .bool(false)])])
    }

    enum ContinueOnlyIdentityChange: CaseIterable, Sendable {
        case workerInstance, durableSelector
    }

    @Test(arguments: ContinueOnlyIdentityChange.allCases)
    func continueOnlyIdentityChangeDoesNotReplaceOrdinaryAttachment(_ change: ContinueOnlyIdentityChange) async throws {
        let rig = try ContinueRig()
        defer { rig.close() }
        await rig.refreshAndAttach()
        try await rig.failRun(userEcho: "Fixture message before roster change")
        let originalEntry = try #require(rig.vm.selectedEntry)
        let originalItems = rig.vm.conversation.items
        try #require(!originalItems.isEmpty)
        #expect(rig.vm.selectedRebirthItem == nil) // Rebirth stays off without opting in.

        switch change {
        case .workerInstance:
            let next = continueRoot(["workerInstanceId": .string("fake-instance-successor")])
            await rig.lister.setRows([next, ContinueRig.beta])
            let snapshot = await rig.vm.refreshNow()
            #expect(snapshot.continueSample?.rows.first == next)
        case .durableSelector:
            let row = SidebarEntry(kind: originalEntry.kind, key: originalEntry.key,
                displayName: originalEntry.displayName, sessionId: originalEntry.sessionId,
                hasDurableSessionId: false, activeSessionId: originalEntry.activeSessionId,
                isOnline: true, isWorking: false)
            let originalRoster = await rig.roster.refresh()
            rig.vm.applyRosterSnapshot(RosterSnapshot(bots: [], sessions: [row],
                rawSessions: originalRoster.rawSessions, renames: [], fetchedAt: ContinueRig.now))
            #expect(rig.vm.selectedEntry?.durableSessionId == nil)
        }

        #expect(rig.vm.selectedEntry?.listID == originalEntry.listID)
        #expect(rig.vm.selectedEntry?.sessionId == originalEntry.sessionId)
        #expect(rig.vm.selectedEntry?.activeSessionId == originalEntry.activeSessionId)
        #expect(rig.vm.connectionState == .attached)
        try await rig.waitForRoot(wireLiveID)
        #expect(rig.attach.rootAttachmentCount == 1)
        #expect(rig.vm.conversation.items == originalItems)
        try await rig.synchronizeRootEvents()
    }

    @Test func sameTextWithAnImageDoesNotSettleAnUnresolvedOrdinaryPrompt() async throws {
        let rig = try ContinueRig()
        defer { rig.close() }
        await rig.refreshAndAttach()
        let key = try #require(rig.vm.selectedKey)
        let wire = try await rig.acknowledgeOrdinary()
        try await rig.clearBubbleWithoutDelivery(key: key)
        try #require(rig.vm.pendingMessages(for: key).isEmpty)
        let external = JSONValue.array([
            .object(["type": .string("text"), "text": .string(wire)]),
            .object(["type": .string("image"), "mimeType": .string("image/png"), "data": .string("AA==")]),
        ])
        try await rig.failRun(userContent: external)
        await rig.vm.refreshNow()
        #expect(rig.vm.selectedContinueAction == nil)

        // The exact plain-text wire block can settle the prompt, unlike the image input.
        try await rig.failRun(userContent: .array([.object(["type": .string("text"), "text": .string(wire)])]))
        await rig.vm.refreshNow()
        _ = try rig.availableAction()
    }

    enum FinalProof: CaseIterable, Sendable {
        case malformedEnvelope, ambiguousRows, malformedIdleRow, childMarker
    }

    @Test(arguments: FinalProof.allCases)
    func strictFinalListRejectionLeavesNoPrompt(_ shape: FinalProof) async throws {
        let rows: [JSONValue] = switch shape {
        case .malformedEnvelope: [ContinueRig.root]
        case .ambiguousRows: [ContinueRig.root, continueRoot(["sessionId": .string("fake-session-collision")])]
        case .malformedIdleRow: [continueRoot(["isQuotaParked": .string("false")])]
        case .childMarker: [continueRoot([
            "parentSessionPath": .string(continueLineagePath), "parentActiveSessionId": .string(ContinueRig.betaLiveID),
        ])]
        }
        let daemon = try RebirthWireFixture(daemonRows: rows, listReply: shape == .malformedEnvelope ? .typeless : .ok)
        defer { daemon.stop() }
        let rig = try ContinueRig(sender: daemon.sender)
        defer { rig.close() }
        await rig.refreshAndAttach()
        try await rig.failRun()
        await rig.vm.refreshNow()
        let request = try #require(rig.vm.activateContinue(try rig.availableAction()))
        await request.value
        #expect(daemon.commands == [.object(["type": .string("list"), "all": .bool(false)])])
        #expect(rig.vm.selectedContinueAction?.status == .notSent)
    }
}

actor ContinueLatch {
    private var opened = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if !opened { await withCheckedContinuation { waiting.append($0) } }
    }

    func open() {
        opened = true
        for continuation in waiting { continuation.resume() }
        waiting.removeAll()
    }
}

actor ContinueTestSender: ContinueSessionSender {
    struct Write: Equatable, Sendable {
        let liveID: String
        let message: String
        let mode: SendMode
    }

    let listEntered = RebirthTestSignal()
    let releaseList = ContinueLatch()
    let ordinaryEntered = RebirthTestSignal()
    let releaseOrdinary = ContinueLatch()
    /// Hold `sendContinue` after the admission (prompt handed off, bubble
    /// created) until released — the echo-before-ACK window (#331).
    let outcomeEntered = RebirthTestSignal()
    let releaseOutcome = ContinueLatch()
    private(set) var continueWrites: [Write] = []
    private(set) var ordinaryWrites: [Write] = []
    private(set) var openCalls = 0
    private var beforeAdmission: (@MainActor @Sendable () -> Void)?
    private var ordinarySender: DaemonSessionSender?
    private var holdsOutcome = false
    let rows: [JSONValue]

    init(rows: [JSONValue]) { self.rows = rows }

    func setBeforeAdmission(_ callback: @escaping @MainActor @Sendable () -> Void) {
        beforeAdmission = callback
    }

    func setOrdinarySender(_ sender: DaemonSessionSender) { ordinarySender = sender }

    func holdOutcomeAfterHandoff() { holdsOutcome = true }

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        ordinaryWrites.append(.init(liveID: activeSessionId, message: message, mode: mode))
        ordinaryEntered.signal()
        await releaseOrdinary.wait()
        if let ordinarySender {
            try await ordinarySender.send(activeSessionId: activeSessionId, message: message, mode: mode)
        }
    }

    func openSavedSession(sessionPath: String) async throws -> String {
        openCalls += 1
        throw DaemonClient.ClientError.connectionClosed
    }

    func sendContinue(activeSessionId: String, message: String, admit: ContinueAdmission) async -> RebirthDeliveryOutcome {
        let sample = ContinueListSample(rows: rows, startedAt: .now)
        listEntered.signal()
        await releaseList.wait()
        let beforeAdmission = self.beforeAdmission
        let writes = await MainActor.run {
            // No actor hop between queuing a callback and production admission.
            beforeAdmission?()
            var count = 0
            _ = admit(sample) { count += 1; return true }
            return count
        }
        for _ in 0..<writes {
            continueWrites.append(.init(liveID: activeSessionId, message: message, mode: .followUp))
        }
        if holdsOutcome {
            outcomeEntered.signal()
            await releaseOutcome.wait()
        }
        return writes == 0 ? .preAdmission : .accepted
    }
}

private struct TwoPromptWireSender: ContinueSessionSender, RebirthSessionSender {
    let ordinary: DaemonSessionSender
    let followUp: DaemonSessionSender

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        try await ordinary.send(activeSessionId: activeSessionId, message: message, mode: mode)
    }

    func openSavedSession(sessionPath: String) async throws -> String {
        try await ordinary.openSavedSession(sessionPath: sessionPath)
    }

    func sendContinue(activeSessionId: String, message: String, admit: ContinueAdmission) async -> RebirthDeliveryOutcome {
        await followUp.sendContinue(activeSessionId: activeSessionId, message: message, admit: admit)
    }

    func sendRebirth(activeSessionId: String, message: String, fleetFile: FleetFile,
                     admit: RebirthAdmission) async -> RebirthDeliveryOutcome {
        await followUp.sendRebirth(activeSessionId: activeSessionId, message: message, fleetFile: fleetFile, admit: admit)
    }
}

private actor ContinueSwitchableSender: ContinueSessionSender {
    private var wire: DaemonSessionSender

    init(wire: DaemonSessionSender) { self.wire = wire }
    func setWire(_ wire: DaemonSessionSender) { self.wire = wire }

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        try await wire.send(activeSessionId: activeSessionId, message: message, mode: mode)
    }

    func openSavedSession(sessionPath: String) async throws -> String {
        throw DaemonClient.ClientError.connectionClosed
    }

    func sendContinue(activeSessionId: String, message: String, admit: ContinueAdmission) async -> RebirthDeliveryOutcome {
        await wire.sendContinue(activeSessionId: activeSessionId, message: message, admit: admit)
    }
}

actor ContinueTestLister: RawSessionLister {
    struct HeldRead: Sendable {
        let entered = RebirthTestSignal()
        let release = ContinueLatch()
    }

    private var rows: [JSONValue]
    private var wireLister: DaemonSessionLister?
    private var nextHeldRead: HeldRead?

    init(rows: [JSONValue]) { self.rows = rows }

    func setRows(_ rows: [JSONValue]) { self.rows = rows }
    func useWireList(socketPath: String) { wireLister = DaemonSessionLister(socketPath: socketPath, listTimeout: 2) }

    func holdNextRead() -> HeldRead {
        let held = HeldRead()
        nextHeldRead = held
        return held
    }

    func listSessions() async throws -> [DaemonSessionInfo] { try await listSessionRows().rows }

    func listSessionRows() async throws -> (rows: [DaemonSessionInfo], raw: [JSONValue]?) {
        if let wireLister { return try await wireLister.listSessionRows() }
        let rows = self.rows
        if let held = nextHeldRead {
            nextHeldRead = nil
            held.entered.signal()
            await held.release.wait()
        }
        return (rows.compactMap(DaemonSessionInfo.init(value:)), rows)
    }
}

final class ContinueTestAttacher: SessionAttacher, @unchecked Sendable {
    final class Handle: AttachedSessionHandle, @unchecked Sendable {
        let event: @Sendable (DaemonEventFrame) -> Void
        let disconnect: @Sendable () -> Void
        let start: @Sendable () -> Void
        private let lock = NSLock()
        private var detaches = 0
        private var blockingTimeouts: [TimeInterval] = []
        var detachCount: Int { lock.withLock { detaches } }
        var quitTimeouts: [TimeInterval] { lock.withLock { blockingTimeouts } }

        init(event: @escaping @Sendable (DaemonEventFrame) -> Void,
             disconnect: @escaping @Sendable () -> Void, start: @escaping @Sendable () -> Void) {
            self.event = event
            self.disconnect = disconnect
            self.start = start
        }

        func startDeliveringEvents() { start() }
        func detach() async { lock.withLock { detaches += 1 } }
        func detachBlocking(timeout: TimeInterval) {
            lock.withLock {
                detaches += 1
                blockingTimeouts.append(timeout)
            }
        }
    }
    final class HeldRootAttachment: @unchecked Sendable {
        let entered = RebirthTestSignal()
        let release = ContinueLatch()
        private let lock = NSLock()
        private var buffered: [DaemonEventFrame] = []
        private var delivering = false

        func push(_ frame: DaemonEventFrame, onEvent: (DaemonEventFrame) -> Void) {
            lock.withLock {
                if delivering { onEvent(frame) } else { buffered.append(frame) }
            }
        }

        func start(onEvent: (DaemonEventFrame) -> Void) {
            lock.withLock {
                for frame in buffered { onEvent(frame) }
                buffered.removeAll()
                delivering = true
            }
        }
    }
    private let lock = NSLock()
    private var handles: [String: [Handle]] = [:]

    func handle(_ liveID: String = wireLiveID) -> Handle? { lock.withLock { handles[liveID]?.last } }
    private let lineage: Bool
    private var nextHeldRoot: HeldRootAttachment?
    private var rootInstanceID = "fake-instance-1"
    private var rootMessages: [JSONValue] = []

    init(lineage: Bool = false) { self.lineage = lineage }

    func configureRootSnapshot(instanceID: String = "fake-instance-1", messages: [JSONValue] = []) {
        lock.withLock {
            rootInstanceID = instanceID
            rootMessages = messages
        }
    }

    var rootAttachmentCount: Int { lock.withLock { handles[wireLiveID]?.count ?? 0 } }

    func holdNextRootAttachment() -> HeldRootAttachment {
        lock.withLock {
            let held = HeldRootAttachment()
            nextHeldRoot = held
            return held
        }
    }

    func attach(activeSessionId: String, resumeCursor: ResumeCursor?,
                onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
                onDisconnect: @escaping @Sendable () -> Void) async throws -> AttachResult {
        let (held, handle) = lock.withLock { () -> (HeldRootAttachment?, Handle) in
            let held = activeSessionId == wireLiveID ? nextHeldRoot : nil
            if activeSessionId == wireLiveID { nextHeldRoot = nil }
            let event: @Sendable (DaemonEventFrame) -> Void
            if let held {
                event = { held.push($0, onEvent: onEvent) }
            } else {
                event = onEvent
            }
            let handle = Handle(event: event, disconnect: onDisconnect, start: { held?.start(onEvent: onEvent) })
            handles[activeSessionId, default: []].append(handle)
            return (held, handle)
        }
        let isBeta = activeSessionId == ContinueRig.betaLiveID
        let fixture = lock.withLock { (rootInstanceID, rootMessages) }
        let durableID = isBeta ? ContinueRig.betaID : wireDurableID
        let sessionFile = isBeta ? "/tmp/fake-beta.jsonl" : wireRootFile
        let name = isBeta ? "fixture-beta" : wireBotName
        let attach = realRebirthAttachHeader(activeID: activeSessionId, durableID: durableID, name: name)
        var header = attach.objectValue!
        var state = header["state"]!.objectValue!
        state["sessionFile"] = .string(sessionFile)
        header["state"] = .object(state)
        header["summary"] = continueRoot([
            "activeSessionId": .string(activeSessionId), "sessionId": .string(durableID),
            "sessionName": .string(name), "sessionFile": .string(sessionFile),
            "workerInstanceId": .string(isBeta ? "fake-instance-1" : fixture.0),
            "parentSessionPath": activeSessionId == wireLiveID && lineage ? .string(continueLineagePath) : nil,
        ])
        header["lastEventCursor"] = .object(["generation": .string(ContinueRig.generation), "sequence": .int(1)])
        header["lastEventSequence"] = .int(1)
        var snapshot = DaemonSnapshot(activeSessionId: activeSessionId, sessionFile: sessionFile,
            snapshot: .object(header), messages: isBeta ? [] : fixture.1,
            lastEventSequence: 1, lastEventGeneration: ContinueRig.generation, chunkCount: 0)
        snapshot.hasVerifiedAttachIdentity = true
        if let held {
            held.entered.signal()
            await held.release.wait()
        }
        return AttachResult(snapshot: snapshot, handle: handle)
    }

    func emit(_ frame: DaemonEventFrame) { handle()?.event(frame) }

    func disconnect() { handle()?.disconnect() }
}

private struct ContinueStatusFixture: SessionStatusController {
    func availableModels(activeSessionId: String) async throws -> [AvailableModel] { [] }
    func setModel(activeSessionId: String, provider: String, modelId: String) async throws -> AvailableModel {
        throw CancellationError()
    }
    func setThinkingLevel(activeSessionId: String, level: String) async throws {}
    func heartbeats(activeSessionId: String) async throws -> [HeartbeatJob] { [] }
    func subagents(activeSessionId: String) async throws -> [SubagentChild] { [] }
    func contextStats(activeSessionId: String) async throws -> ContextStats? { nil }
}

@MainActor
final class ContinueRig {
    nonisolated static let generation = "fake-generation-alpha"
    nonisolated static let betaID = "fake-session-beta"
    nonisolated static let betaLiveID = "live-beta"
    nonisolated static let childLiveID = "fake-live-child"
    static let root = continueRoot()
    static let lineageRoot = continueRoot(["parentSessionPath": .string(continueLineagePath)])
    static let beta = continueRoot([
        "sessionId": .string(betaID), "activeSessionId": .string(betaLiveID),
        "sessionName": .string("fixture-beta"), "sessionFile": .string("/tmp/fake-beta.jsonl"),
    ])
    static let child = continueRoot([
        "sessionId": .string("fake-session-child"), "activeSessionId": .string(childLiveID),
        "sessionFile": .string("/tmp/fake-child.jsonl"), "sessionName": .string("fixture-child"),
        "rlmDepth": .int(1), "parentSessionPath": .string(wireRootFile),
        "rlmChildId": .string("fake-child"), "taskState": .string("completed"),
    ])
    static let now = Date(timeIntervalSince1970: 1_700_000_000)

    let vm: FleetViewModel
    let attach: ContinueTestAttacher
    let sender: ContinueTestSender
    let lister: ContinueTestLister
    let roster: RosterService
    private let initialRoot: JSONValue
    private let folder: URL
    private let tab: SidebarListKind
    private var sequence: UInt64 = 1

    init(tab: SidebarListKind = .sessions, sender: (any SessionSender)? = nil, aliasInBots: Bool = false,
         rebirthEnabled: Bool = false, statusController: (any SessionStatusController)? = nil,
         lineage: Bool = false) throws {
        self.tab = tab
        let root = lineage ? Self.lineageRoot : Self.root
        initialRoot = root
        attach = ContinueTestAttacher(lineage: lineage)
        self.sender = ContinueTestSender(rows: [root])
        lister = ContinueTestLister(rows: [root, Self.beta])
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("pf-continue-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fleet = FleetFile(agentDirectory: folder)
        if tab == .bots {
            try FileManager.default.createDirectory(at: fleet.url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try RebirthWireFixture.writeRoster(rows: [wireFleetRow], to: fleet.url)
        }
        let store = StateStore(url: folder.appendingPathComponent("state.json"))
        var state = AppState()
        if aliasInBots { state.botsSessions = [wireDurableID] }
        state.voiceInput = VoiceInputConfig(endpointURL: "https://example.invalid", model: "fake-stt")
        try store.save(state)
        let fixtureFolder = folder
        roster = RosterService(fleetFile: fleet, lister: lister)
        vm = FleetViewModel(store: store,
            rosterService: roster, attacher: attach, sender: sender ?? self.sender,
            voiceRecorder: ContinueTestRecorder(url: folder.appendingPathComponent("fixture.wav")),
            statusController: statusController, killer: nil,
            sessionPath: { fixtureFolder.appendingPathComponent($0 + ".jsonl").path },
            isDemoMode: false, reconnectDelay: 0, now: { Date(timeIntervalSince1970: 1_700_000_000) })
        if rebirthEnabled { vm.enableRebirth() }
        vm.setVisibleList(tab)
    }

    func close() {
        vm.stop()
        try? FileManager.default.removeItem(at: folder)
    }

    func refreshAndAttach(includeChild: Bool = false) async {
        if includeChild { await lister.setRows([initialRoot, Self.beta, Self.child]) }
        await vm.refreshNow()
        vm.select(tab == .bots ? wireBotName : wireDurableID)
    }

    func waitForRoot(_ id: String) async throws {
        try await awaitContinueState { vm.connectionState == .attached && vm.conversation.activeSessionId == id }
    }

    func availableAction() throws -> ContinueAction {
        let action = try #require(vm.selectedContinueAction)
        try #require(action.status == .available)
        return action
    }

    func makeFrame(_ type: String, _ fields: [String: JSONValue] = [:]) -> DaemonEventFrame {
        sequence += 1
        var event = fields
        event["type"] = .string(type)
        return .init(type: "session_event", value: .object([
            "type": .string("session_event"), "activeSessionId": .string(wireLiveID), "event": .object(event),
            "meta": .object(["cursor": .object(["generation": .string(Self.generation), "sequence": .int(Int64(sequence))])]),
        ]))
    }

    func failRun(status: Int64 = 429, userEcho: String? = nil) async throws {
        try await failRun(status: status, userContent: userEcho.map(JSONValue.string))
    }

    func failRun(status: Int64 = 429, userContent: JSONValue?) async throws {
        try await waitForRoot(wireLiveID)
        emitFailedRun(status: status, userContent: userContent)
        try await waitForLatestEvent()
    }

    func emitFailedRun(status: Int64 = 429, userContent: JSONValue? = nil, echoOffset: TimeInterval = 1) {
        attach.emit(makeFrame("agent_start"))
        attach.emit(makeFrame("turn_start"))
        if let userContent {
            let message = JSONValue.object([
                "role": .string("user"), "content": userContent,
                "timestamp": .double(Self.now.addingTimeInterval(echoOffset).timeIntervalSince1970 * 1_000),
            ])
            attach.emit(makeFrame("message_start", ["message": message]))
            attach.emit(makeFrame("message_end", ["message": message]))
        }
        let error = "Fixture provider failure"
        let message = JSONValue.object([
            "role": .string("assistant"), "stopReason": .string("error"), "errorMessage": .string(error),
            "content": .array([]), "diagnostics": .array([.object([
                "type": .string("provider_stream_failure"), "details": .object(["status": .int(status)]),
            ])]),
        ])
        attach.emit(makeFrame("message_end", ["message": message]))
        attach.emit(makeFrame("turn_end", ["message": message, "toolResults": .array([])]))
        attach.emit(makeFrame("agent_end", ["messages": .array([message])]))
        attach.emit(makeFrame("auto_retry_end", ["attempt": .int(0), "success": .bool(false), "finalError": .string(error)]))
    }

    func synchronizeRootEvents() async throws {
        attach.emit(makeFrame("fixture_event_barrier"))
        try await waitForLatestEvent()
    }

    private func waitForLatestEvent() async throws {
        let expected = sequence
        try await awaitContinueState { vm.conversation.lastEventSequence == expected }
    }

    func acknowledgeOrdinary(text: String = "Fixture ordinary prompt") async throws -> String {
        let submit = Task { await vm.sendQuickReply(text) }
        await sender.ordinaryEntered.wait()
        await sender.releaseOrdinary.open()
        await submit.value
        let write = try #require(await sender.ordinaryWrites.last)
        #expect(write.liveID == wireLiveID)
        return write.message
    }

    func clearBubbleWithoutDelivery(key: String) async throws {
        vm.select(Self.betaID)
        try await waitForRoot(Self.betaLiveID)
        // The existing detached bubble heuristic accepts any newer row activity.
        // No run, echo, or daemon delivery receipt for the ordinary input is supplied.
        let newer = continueRoot(["lastActivityAt": .string("2023-11-14T22:13:30Z")])
        await lister.setRows([newer, Self.beta])
        await vm.refreshNow()
        try #require(vm.pendingMessages(for: key).isEmpty)
        vm.select(key)
        try await waitForRoot(wireLiveID)
    }
}

@MainActor
private struct ContinueTestRecorder: VoiceRecording {
    let url: URL
    func startRecording() throws -> URL { url }
    func stopRecording() throws -> URL { url }
    func cancelRecording() {}
}

private func continueRoot(_ overrides: [String: JSONValue?] = [:]) -> JSONValue {
    wireRoot(overrides.merging(["unfinishedActionCount": .int(0)]) { original, _ in original })
}

@MainActor
func awaitContinueState(_ predicate: @MainActor () -> Bool) async throws {
    // The deadline is a hang guard only. The stalling CI runner tier can
    // freeze a test process mid-run (an observed ~47 s stall, PR #417), so
    // the bound sits above that and just under the suite's one-minute
    // per-test limits; the predicates track event-driven state, so a
    // healthy run returns in milliseconds and a real hang fails here or at
    // the limit.
    let deadline = ContinuousClock.now + .seconds(55)
    while !predicate() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    try #require(predicate())
}
