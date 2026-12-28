import Foundation
import Observation
import Testing
@testable import FleetCore

@MainActor
@Suite struct RebirthActionTests {
    @Test(arguments: SidebarListKind.botLists)
    func rebirthEligibilityTracksSelectedLiveIdleBot(tab: SidebarListKind) async throws {
        let rig = try RebirthRig(attachBusy: true)
        defer { rig.close() }
        let idle = RebirthRig.root
        rig.vm.setVisibleList(tab)
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot(kind: tab, root: RebirthRig.edit(idle, "activity", .string("working"))))
        try await rig.waitForAttachment()
        #expect(rig.vm.selectedRebirthItem == nil)

        // No new attach or live agent_end is needed once a fresh list proves idle.
        let snapshot = RebirthRig.snapshot(kind: tab)
        rig.vm.applyRosterSnapshot(snapshot)
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
        rig.vm.setDraft("Unsent", for: "bot-alpha")
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
        for (key, value) in [
            ("isStreaming", JSONValue.bool(true)), ("isRunningTools", .bool(true)),
            ("isBashRunning", .bool(true)), ("isCompacting", .bool(true)),
            ("isQuotaParked", .bool(true)), ("hasRunningSubagents", .bool(true)),
            ("activity", .null), ("sessionActions", .null),
        ] {
            rig.vm.applyRosterSnapshot(RebirthRig.snapshot(kind: tab, root: RebirthRig.edit(idle, key, value)))
            #expect(rig.vm.selectedRebirthItem == nil, "\(key)")
        }
        rig.vm.applyRosterSnapshot(snapshot)
        try await rig.push("agent_start")
        #expect(rig.vm.selectedRebirthItem == nil) // attached work + an idle roster
        try await rig.push("agent_end")
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
        rig.vm.applyRosterSnapshot(.init(bots: snapshot.bots, renames: [], fetchedAt: .now, failure: .fleetFileUnreadable("fixture")))
        #expect(rig.vm.stageRebirth() == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func productionRebirthIsOffByDefault() async throws {
        try await withRebirthPreference(nil) { demo, defaults in
            let vm = try await attachedFixture(demo, defaults: defaults)
            defer { vm.stop() }
            #expect(vm.selectedRebirthItem == nil)
            #expect(vm.stageRebirth() == nil)

            // Changing the preference does not enable an already attached model.
            defaults.set(true, forKey: "rebirthRequestsEnabled")
            #expect(vm.selectedRebirthItem == nil)
            #expect(vm.stageRebirth() == nil)
            #expect(demo.server.recordedSends().isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func productionRebirthFollowsThePreference(_ enabled: Bool) async throws {
        try await withRebirthPreference(enabled) { demo, defaults in
            let vm = try await attachedFixture(demo, defaults: defaults)
            defer { vm.stop() }
            #expect(vm.selectedRebirthItem == (enabled ? .available(name: "bot-alpha") : nil))
            #expect((vm.stageRebirth() != nil) == enabled)
            #expect(demo.server.recordedSends().isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func demoModeIgnoresTheRebirthPreference(_ enabled: Bool) async throws {
        try await withRebirthPreference(enabled) { demo, defaults in
            let vm = try await attachedFixture(demo, defaults: defaults, isDemoMode: true)
            defer { vm.stop() }
            #expect(vm.selectedRebirthItem == nil)
            #expect(vm.stageRebirth() == nil)

            let demoVM = demo.makeViewModel()
            defer { demoVM.stop() }
            await demoVM.refreshNow()
            demoVM.select("bot-delta")
            try await requireAttached(demoVM)
            #expect(demoVM.selectedRebirthItem == .available(name: "bot-delta"))
            #expect(demo.server.recordedSends().isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func productionRebirthIsAvailableWithAnActiveHeartbeat() async throws {
        try await withRebirthPreference(true, hasHeartbeat: true) { demo, defaults in
            let vm = try await attachedFixture(demo, defaults: defaults)
            defer { vm.stop() }
            await vm.loadHeartbeats()
            #expect(vm.selectedEntry?.status?.hasRegisteredCronJob == true)
            #expect(vm.heartbeatJobs.map(\.status) == ["active"])
            #expect(vm.selectedRebirthItem == .available(name: "bot-alpha"))
            #expect(vm.stageRebirth() != nil)
            #expect(demo.server.recordedSends().isEmpty)
        }
    }

    private func withRebirthPreference(
        _ preference: Bool?, hasHeartbeat: Bool = false,
        test: @MainActor (DemoEnvironment, UserDefaults) async throws -> Void
    ) async throws {
        let root = try RebirthRig.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "local.prime-fleet.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        if let preference { defaults.set(preference, forKey: "rebirthRequestsEnabled") }
        let session = DemoSession(
            activeSessionId: "fake-session-alpha", sessionName: "bot-alpha",
            status: SessionStatus(hasRegisteredCronJob: hasHeartbeat),
            heartbeats: hasHeartbeat ? [HeartbeatJob(label: "fake-check", status: "active")] : []
        )
        let demo = try DemoEnvironment(agentDirectory: root, stateURL: root.appendingPathComponent("state.json"),
            sessions: [session], enablePeriodicDemoEvents: false, includeRebirthFixture: true)
        defer { demo.stop() }
        try await test(demo, defaults)
    }

    private func attachedFixture(_ demo: DemoEnvironment, defaults: UserDefaults, isDemoMode: Bool = false) async throws -> FleetViewModel {
        let vm = FleetViewModel.makeProduction(agentDirectory: demo.agentDirectory,
            stateStore: StateStore(url: demo.stateURL), cliPath: demo.cliPath, socketPath: demo.server.socketPath,
            isDemoMode: isDemoMode, userDefaults: defaults)
        let snapshot = await vm.refreshNow()
        // This bot must otherwise satisfy the real roster and attach gates.
        do {
            try #require(snapshot.rebirthEvidence?.idleRoot(name: "bot-alpha", sessionId: "fake-session-alpha",
                                                           activeSessionId: "fake-session-alpha") != nil)
            vm.select("bot-alpha")
            try await requireAttached(vm)
            return vm
        } catch {
            vm.stop()
            throw error
        }
    }

    private func requireAttached(_ vm: FleetViewModel) async throws {
        try await waitForRebirthState { vm.connectionState != .attaching }
        try #require(vm.connectionState == .attached)
    }

    private func pushWitnessEvent(in rig: RebirthRig, _ type: String, details: [String: JSONValue]) async throws {
        let activeID = try #require(rig.vm.selectedEntry?.activeSessionId)
        let sequence = await rig.attacher.push(type, activeID: activeID, details: details,
                                              cursorGeneration: "fixture-generation")
        try await waitForRebirthState { rig.vm.conversation.lastEventSequence == sequence }
    }

    private func waitForRebirthState(until predicate: @MainActor () -> Bool) async throws {
        while true {
            try Task.checkCancellation()
            let changes = AsyncStream<Void>.makeStream()
            defer { changes.continuation.finish() }
            if withObservationTracking(predicate, onChange: { changes.continuation.yield(()) }) { return }
            var events = changes.stream.makeAsyncIterator()
            guard await events.next() != nil else { throw CancellationError() }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func productionPresentationAndAdmissionStayOff() async throws {
        let rig = try RebirthRig(fixtureEnabled: false)
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await requireAttached(rig.vm)
        #expect(rig.vm.selectedRebirthItem == nil)
        #expect(rig.vm.stageRebirth() == nil)
        // An unstaged token is rejected before the busy or final admission checks.
        let forged = RebirthConfirmation(name: "bot-alpha", sessionId: "fixture-alpha", activeSessionId: "live-alpha",
            row: .init(.bots, "bot-alpha"), attachmentGeneration: 0)
        #expect(rig.vm.confirmRebirth(forged) == nil)
        #expect(await rig.sender.dispatchCount == 0)
    }

    enum AdmissionChange: CaseIterable, Sendable {
        case selectAwayAndBack, reconnect, localWork, attachedIdentityChange, serviceTier, finalListWork, thinkingLevel, finalListModel, finalListInstance
    }

    @Test(arguments: AdmissionChange.allCases)
    func rebirthCancelAndStaleConfirmationDoNotDispatch(change: AdmissionChange) async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await rig.waitForAttachment()
        let cancelled = try #require(rig.vm.stageRebirth())
        rig.vm.cancelRebirth(cancelled)
        #expect(rig.vm.confirmRebirth(cancelled) == nil)
        let confirmed = try #require(rig.vm.stageRebirth())
        let request = try #require(rig.vm.confirmRebirth(confirmed))
        rig.vm.cancelRebirth(confirmed) // Dismissal must not cancel the successful claim.
        #expect(rig.vm.confirmRebirth(confirmed) == nil)
        await rig.sender.arrived.wait()
        var final = RebirthRig.evidence()
        switch change {
        case .selectAwayAndBack:
            rig.vm.setVisibleList(.sessions)
            rig.vm.setVisibleList(.bots)
        case .reconnect:
            rig.vm.retryAttach()
        case .localWork:
            try await rig.push("compaction_start")
        case .attachedIdentityChange:
            try await rig.push("session_info_changed")
            rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        case .serviceTier:
            try await rig.push("service_tier_changed", details: ["serviceTier": .string("priority")])
            rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        case .finalListInstance:
            final = RebirthRig.evidence(root: RebirthRig.edit(RebirthRig.root, "workerInstanceId", .string("fake-instance-2")))
        case .finalListWork:
            final = RebirthRig.evidence(root: RebirthRig.edit(RebirthRig.root, "isQuotaParked", .bool(true)))
        case .thinkingLevel:
            await rig.vm.setThinkingLevel(to: .high)
        case .finalListModel:
            final = RebirthRig.evidence(root: RebirthRig.edit(RebirthRig.root, "model", .object(["id": .string("new-model")])))
        }
        await rig.sender.configure(evidence: final)
        await rig.sender.admit.open()
        await request.value
        #expect(await rig.sender.dispatchCount == 0)
        #expect(await rig.sender.openCount == 0)
        #expect(rig.vm.selectedRebirthItem != .requesting)
    }

    @Test func reconnectSnapshotKeepsTheTranscriptAndReportsHeaderWork() async throws {
        let rig = try RebirthRig(reconnectReplay: true)
        defer { rig.close() }
        let alreadyStartedIdleList = RebirthRig.snapshot()
        rig.vm.applyRosterSnapshot(alreadyStartedIdleList)
        try await rig.waitForAttachment()
        let transcript = rig.vm.conversation.items
        #expect(!transcript.isEmpty)
        #expect(!rig.vm.conversation.isWorking)
        let confirmation = try #require(rig.vm.stageRebirth())
        let request = try #require(rig.vm.confirmRebirth(confirmation))
        await rig.sender.arrived.wait()

        await rig.attacher.disconnect()
        await rig.attacher.replayArrived.wait()
        #expect(rig.vm.stageRebirth() == nil)
        await rig.attacher.releaseReplay.open()
        try await rig.waitForAttachment()
        // The reconnect installs a fresh full snapshot (#331): the identical
        // transcript keeps the published revision, and the new header's
        // queued/compacting work gates rebirth even though the streaming bit
        // stays false (the header carries no working status).
        #expect(rig.vm.conversation.items == transcript)
        #expect(!rig.vm.conversation.isWorking)
        #expect(rig.vm.stageRebirth() == nil) // Fresh snapshot header reports work.
        rig.vm.applyRosterSnapshot(alreadyStartedIdleList) // An overlapping idle poll began before it.
        #expect(rig.vm.stageRebirth() == nil)
        await rig.sender.admit.open()
        await request.value
        #expect(await rig.sender.dispatchCount == 0)

        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        #expect(rig.vm.selectedRebirthNotice == .notSent(.sessionChanged))
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
        #expect(rig.vm.stageRebirth() != nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func rootReconnectAdmitsOnlyCurrentGenerationFramesAndReplacesUnknownOnes() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        // Attach 1 commits generation g1 at sequence 10.
        await rig.attacher.setSnapshotCursor(generation: "g1", sequence: 10)
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await rig.waitForAttachment()
        try await waitForRebirthState { rig.vm.conversation.lastEventSequence == 10 }

        // Explicit sequences drive the admission table; the applied cursor is
        // the observable (an admitted frame moves the watermark, an ignored
        // one does not). The barrier type is opaque: cursor-only, no UI side
        // effect, and it proves the earlier frame was already delivered.
        func push(_ generation: String, _ sequence: UInt64, _ type: String) async -> UInt64 {
            await rig.attacher.push(type, activeID: "live-alpha", details: [:],
                                    cursorGeneration: generation, sequence: sequence)
        }
        func barrier(_ sequence: UInt64) async throws {
            _ = try await push("g2", sequence, "fixture_event_barrier")
            try await waitForRebirthState { rig.vm.conversation.lastEventSequence == sequence }
        }

        // The current generation above the watermark is used: g1:11 moves it.
        _ = try await push("g1", 11, "agent_start")
        try await waitForRebirthState { rig.vm.conversation.lastEventSequence == 11 }

        // Reconnect: hold the second attach, commit generation g2 at 20.
        await rig.attacher.holdNextAttach()
        await rig.attacher.disconnect()
        await rig.attacher.heldAttachArrived.wait()
        await rig.attacher.setSnapshotCursor(generation: "g2", sequence: 20)
        await rig.attacher.releaseHeldAttach.open()
        try await rig.waitForAttachment()
        try await waitForRebirthState { rig.vm.conversation.lastEventSequence == 20 }

        // A late g1 frame (sequence above the old watermark) is ignored
        // outright: no projection, no watermark move.
        _ = try await push("g1", 12, "agent_start")
        try await barrier(21)
        #expect(rig.vm.conversation.lastEventSequence == 21)

        // An old-socket callback at the committed watermark is ignored.
        _ = try await push("g2", 20, "agent_start")
        try await barrier(22)
        #expect(rig.vm.conversation.lastEventSequence == 22)

        // A foreign generation must not move the watermark even above it.
        _ = try await push("g1", 30, "agent_start")
        try await barrier(23)
        #expect(rig.vm.conversation.lastEventSequence == 23) // not 30

        // The current generation above the watermark is used once; a
        // duplicate at the new watermark is ignored.
        _ = try await push("g2", 24, "agent_start")
        try await waitForRebirthState { rig.vm.conversation.lastEventSequence == 24 }
        _ = try await push("g2", 24, "agent_start")
        try await barrier(25)
        #expect(rig.vm.conversation.lastEventSequence == 25)

        // An unknown generation means the worker was replaced (#331): the
        // frame itself is never used, and exactly one immediate fresh full
        // attach starts through the reconnect path.
        let attachesBefore = await rig.attacher.attachCount
        await rig.attacher.holdNextAttach()
        _ = try await push("g3", 40, "agent_start")
        try await waitForRebirthState {
            if case .reconnecting = rig.vm.connectionState { return true }
            return false
        }
        await rig.attacher.heldAttachArrived.wait()
        #expect(rig.vm.conversation.lastEventSequence == 25) // g3:40 was not used
        await rig.attacher.setSnapshotCursor(generation: "g3", sequence: 50)
        await rig.attacher.releaseHeldAttach.open()
        try await rig.waitForAttachment()
        try await waitForRebirthState { rig.vm.conversation.lastEventSequence == 50 }
        #expect(await rig.attacher.attachCount == attachesBefore + 1) // one fresh attach
        _ = try await push("g3", 51, "agent_start")
        try await waitForRebirthState { rig.vm.conversation.lastEventSequence == 51 }
    }

    @Test(.timeLimit(.minutes(1)))
    func generationRingCapsAtFourAndAnEvictedGenerationBecomesUnknown() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        // Commit g1, then g2…g5 through held reconnects: the ring keeps the
        // last four committed generations (g2–g5) and evicts g1.
        await rig.attacher.setSnapshotCursor(generation: "g1", sequence: 10)
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await rig.waitForAttachment()
        try await waitForRebirthState { rig.vm.conversation.lastEventGeneration == "g1" }
        // Plain reconnects commit one generation each (the cursor is set
        // before the drop, so the fresh attach always carries it).
        var sequence: UInt64 = 10
        for generation in ["g2", "g3", "g4", "g5"] {
            sequence += 10
            await rig.attacher.setSnapshotCursor(generation: generation, sequence: sequence)
            await rig.attacher.disconnect()
            try await rig.waitForAttachment()
            try await waitForRebirthState { rig.vm.conversation.lastEventGeneration == generation }
        }

        // A frame of the evicted g1 is unknown, not ignored: one fresh full
        // attach starts (had g1 stayed in the ring, nothing would attach).
        let attachesBefore = await rig.attacher.attachCount
        await rig.attacher.holdNextAttach()
        _ = await rig.attacher.push("agent_start", activeID: "live-alpha", details: [:],
                                    cursorGeneration: "g1", sequence: 99)
        await rig.attacher.heldAttachArrived.wait()
        #expect(await rig.attacher.attachCount == attachesBefore + 1)
        await rig.attacher.setSnapshotCursor(generation: "g6", sequence: 100)
        await rig.attacher.releaseHeldAttach.open()
        try await rig.waitForAttachment()
        try await waitForRebirthState { rig.vm.conversation.lastEventGeneration == "g6" }
    }

    enum UnverifiedAttach: CaseIterable, Sendable {
        case emptyData, mismatchingID, missingID, missingActivity, unknownActivity, wrongStateID, missingInstance

        var data: JSONValue {
            if self == .emptyData { return .object([:]) }
            var header = realRebirthAttachHeader(activeID: "live-alpha", durableID: "fixture-alpha", name: "bot-alpha").objectValue!
            var summary = header["summary"]!.objectValue!
            if self == .missingActivity { summary.removeValue(forKey: "activity") }
            if self == .unknownActivity { summary["activity"] = .string("not-known") }
            if self == .missingInstance { summary.removeValue(forKey: "workerInstanceId") }
            header["summary"] = .object(summary)
            if self == .wrongStateID {
                var state = header["state"]!.objectValue!
                state["sessionId"] = .string("different-durable-id")
                header["state"] = .object(state)
            }
            var data: [String: JSONValue] = ["snapshot": .object(header)]
            if self != .missingID {
                data["activeSessionId"] = .string(self == .mismatchingID ? "different-worker" : "live-alpha")
            }
            return .object(data)
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func rustShapedAttachUsesSummaryActivityNotStateStatus(working: Bool) async throws {
        let header = realRebirthAttachHeader(activeID: "live-alpha", durableID: "fixture-alpha",
                                             name: "bot-alpha", working: working)
        #expect(header["state"]?["status"] == nil)
        let daemon = try RebirthWireFixture(attachData: .object([
            "activeSessionId": .string("live-alpha"), "snapshot": header,
        ]))
        defer { daemon.stop() }
        let rig = try await RebirthRig.withWireSnapshot(from: daemon)
        defer { rig.close() }
        #expect(rig.vm.selectedRebirthItem == (working ? nil : .available(name: "bot-alpha")))
        #expect(daemon.commandTypes == ["attach"])
    }

    @Test(.timeLimit(.minutes(1)), arguments: UnverifiedAttach.allCases)
    func rebirthCannotUsePermissiveOrdinaryAttach(shape: UnverifiedAttach) async throws {
        let daemon = try RebirthWireFixture(attachData: shape.data)
        defer { daemon.stop() }
        let rig = try await RebirthRig.withWireSnapshot(from: daemon)
        defer { rig.close() }
        #expect(rig.vm.connectionState == .attached) // ordinary attach is unchanged
        #expect(rig.vm.selectedRebirthItem == nil)
        #expect(rig.vm.stageRebirth() == nil)
        #expect(daemon.commandTypes == ["attach"])
    }

    @Test func liveChildWorkAfterFinalListPreventsWireHandoff() async throws {
        let daemon = try RebirthWireFixture(daemonRows: [RebirthRig.root])
        defer { daemon.stop() }
        let readArrived = RebirthLatch()
        let releaseRead = RebirthLatch()
        let sender = DaemonSessionSender(socketPath: daemon.socketPath) { _ in
            await readArrived.open()
            await releaseRead.wait()
            return [RebirthRig.fleetRow]
        }
        let rig = try RebirthRig(wireSender: sender)
        defer { rig.close() }
        let olderIdleList = RebirthRig.snapshot()
        rig.vm.applyRosterSnapshot(olderIdleList)
        try await rig.waitForAttachment()
        let confirmation = try #require(rig.vm.stageRebirth())
        let request = try #require(rig.vm.confirmRebirth(confirmation))
        await readArrived.wait() // The connected sender already read and decoded the idle final list.
        #expect(daemon.commandTypes == ["list"])
        try await rig.push("rlm_child_update", details: ["child": .object([
            "id": .string("fake-child"), "sessionName": .string("Fixture child"), "status": .string("running"),
        ])])
        #expect(!rig.vm.conversation.isWorking) // Child work is independent of the root's turn.
        rig.vm.applyRosterSnapshot(olderIdleList) // A poll started before the live event cannot clear it.
        await releaseRead.open()
        await request.value
        #expect(daemon.commandTypes == ["list"])
        #expect(rig.vm.stageRebirth() == nil)

        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        #expect(rig.vm.selectedRebirthNotice == .notSent(.admissionDenied))
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
        #expect(rig.vm.stageRebirth() != nil)
    }

    enum AttachedPromptStart: CaseIterable, Sendable {
        case heartbeatPrompt, legacyHeartbeat, userPrompt

        var message: JSONValue {
            if self == .userPrompt {
                return .object(["role": .string("user"), "content": .string("Fixture external prompt")])
            }
            return .object([
                "role": .string("custom"), "content": .string("Fixture heartbeat"),
                "customType": .string(self == .heartbeatPrompt ? "heartbeat_prompt" : "heartbeat"),
            ])
        }
    }

    struct AttachedWorkFrame: Sendable {
        let type: String
        let details: [String: JSONValue]
        static let cases = AttachedPromptStart.allCases.flatMap { prompt in
            ["message_start", "message_end"].map { Self(type: $0, details: ["message": prompt.message]) }
        } + [
            Self(type: "bash_start", details: ["command": .string("echo fixture"), "excludeFromContext": .bool(false)]),
            Self(type: "compaction_summary_delta", details: ["delta": .string("Fixture summary fragment")]),
            Self(type: "auto_retry_start", details: ["attempt": .int(1), "maxAttempts": .int(2),
                                                     "delayMs": .int(1_000), "errorMessage": .string("Fixture retry")]),
            Self(type: "session_action_update", details: ["actions": .object([
                "queuedCount": .int(1), "steering": .array([]),
                "followUps": .array([.string("Agent message received: Fixture relay")]),
            ])]),
            Self(type: "session_action_update", details: ["actions": .object([
                "queuedCount": .int(1), "steering": .array([]), "followUps": .array([]),
            ])]),
            Self(type: "session_action_update", details: ["actions": .object([
                "queuedCount": .int(0), "steering": .array([.string("Fixture steering")]), "followUps": .array([]),
            ])]),
            Self(type: "session_action_update", details: ["actions": .object([
                "queuedCount": .int(0), "steering": .array([]), "followUps": .array([.string("Fixture follow-up")]),
            ])]),
            Self(type: "session_action_update", details: ["actions": .object([
                "queuedCount": .int(0), "steering": .array([]), "followUps": .array([]),
                "active": .object(["kind": .string("turn"), "phase": .string("preparing")]),
            ])]),
        ] + KernelNotice.allCases.flatMap { notice in
            ["message_start", "message_end"].map { Self(type: $0, details: ["message": notice.message]) }
        }
    }

    enum KernelNotice: CaseIterable, Sendable {
        case bashCompletion, factoryProgress

        var message: JSONValue {
            let timestamp = JSONValue.double(Date.now.timeIntervalSince1970 * 1_000)
            switch self {
            case .bashCompletion:
                return .object([
                    "role": .string("custom"), "customType": .string("async_bash_completion"),
                    "content": .string("[bash-done pid:42 exit:0]\n\nCommand: \"echo fixture\""),
                    "display": .bool(true), "timestamp": timestamp,
                    "details": .object(["pid": .int(42), "command": .string("echo fixture"), "exitCode": .int(0)]),
                ])
            case .factoryProgress:
                return .object([
                    "role": .string("custom"), "customType": .string("factory_progress_notice"),
                    "content": .string("[factory-progress run:fixture-run] finished: Fixture milestone"),
                    "display": .bool(true), "timestamp": timestamp,
                    "details": .object(["runId": .string("fixture-run"), "kind": .string("finished"),
                                        "detail": .string("Fixture milestone")]),
                ])
            }
        }
    }

    @Test(arguments: KernelNotice.allCases)
    func injectedKernelNoticeThenFailedRunAndRetryVetoHandoff(_ notice: KernelNotice) async throws {
        let daemon = try RebirthWireFixture(daemonRows: [RebirthRig.root])
        defer { daemon.stop() }
        let readArrived = RebirthLatch()
        let releaseRead = RebirthLatch()
        let sender = DaemonSessionSender(socketPath: daemon.socketPath) { _ in
            await readArrived.open()
            await releaseRead.wait()
            return [RebirthRig.fleetRow]
        }
        let rig = try RebirthRig(wireSender: sender)
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        let confirmation = try #require(rig.vm.stageRebirth())
        let request = try #require(rig.vm.confirmRebirth(confirmation))
        await readArrived.wait()
        #expect(daemon.commandTypes == ["list"])
        // Notice was admitted queue_visible=false and picked up without actions.active.
        let message = notice.message
        try await rig.push("agent_start")
        try await rig.push("message_start", details: ["message": message])
        try await rig.push("message_end", details: ["message": message])
        try await rig.push("turn_end", details: ["error": .string("Fixture transient failure")])
        try await rig.push("agent_end")
        try await rig.push("auto_retry_start", details: ["attempt": .int(1), "maxAttempts": .int(2),
            "delayMs": .int(1_000), "errorMessage": .string("Fixture transient failure")])
        #expect(!rig.vm.conversation.isWorking)
        await releaseRead.open()
        await request.value
        #expect(daemon.commandTypes == ["list"])
        #expect(rig.vm.stageRebirth() == nil)
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        #expect(rig.vm.selectedRebirthNotice == .notSent(.admissionDenied))
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test(arguments: AttachedWorkFrame.cases)
    func attachedWorkAfterFinalListPreventsWireHandoff(_ frame: AttachedWorkFrame) async throws {
        let daemon = try RebirthWireFixture(daemonRows: [RebirthRig.root])
        defer { daemon.stop() }
        let readArrived = RebirthLatch()
        let releaseRead = RebirthLatch()
        let sender = DaemonSessionSender(socketPath: daemon.socketPath) { _ in
            await readArrived.open()
            await releaseRead.wait()
            return [RebirthRig.fleetRow]
        }
        let rig = try RebirthRig(wireSender: sender)
        defer { rig.close() }
        let olderIdleList = RebirthRig.snapshot()
        rig.vm.applyRosterSnapshot(olderIdleList)
        try await rig.waitForAttachment()
        let confirmation = try #require(rig.vm.stageRebirth())
        let request = try #require(rig.vm.confirmRebirth(confirmation))
        await readArrived.wait()
        #expect(daemon.commandTypes == ["list"])
        try await rig.push(frame.type, details: frame.details)
        #expect(!rig.vm.conversation.isWorking)
        rig.vm.applyRosterSnapshot(olderIdleList)
        await releaseRead.open()
        await request.value
        #expect(daemon.commandTypes == ["list"])
        #expect(rig.vm.stageRebirth() == nil)
        if frame.type == "compaction_summary_delta" { try await rig.push("compaction_end") }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        #expect(rig.vm.selectedRebirthNotice == .notSent(.admissionDenied))
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test(arguments: [false, true])
    func spokenSideQuestionTranscriptionBlocksOnlyItsCapturedSession(cancel: Bool) async throws {
        let transcriber = HeldRebirthTranscriber()
        let rig = try RebirthRig(voiceTranscriber: transcriber)
        defer { rig.close() }
        let other = RebirthRig.edit(RebirthRig.edit(RebirthRig.edit(RebirthRig.root,
            "sessionId", .string("fixture-beta")), "activeSessionId", .string("live-beta")),
            "sessionFile", .string("/tmp/fake-beta.jsonl"))
        let alpha = RebirthRig.snapshot()
        let beta = RebirthRig.snapshot(name: "bot-beta", root: RebirthRig.edit(other, "workerInstanceId", .string("fake-instance-beta")))
        var combined = RosterSnapshot(bots: alpha.bots + beta.bots, renames: [], fetchedAt: .now)
        combined.rebirthEvidence = RebirthEvidence(
            fleetRows: alpha.rebirthEvidence!.fleetRows + beta.rebirthEvidence!.fleetRows,
            daemonRows: alpha.rebirthEvidence!.daemonRows + beta.rebirthEvidence!.daemonRows
        )
        rig.vm.applyRosterSnapshot(combined)
        rig.vm.select("bot-alpha")
        try await waitUntil { rig.vm.connectionState == .attached }
        let target = try #require(rig.vm.selectedEntry)
        rig.vm.toggleSideQuestionMode()
        rig.vm.startVoiceRecording(for: target)
        await rig.vm.stopAndSendVoiceRecording()
        await transcriber.entered.wait()
        #expect(rig.vm.voiceInputState == .idle)
        #expect(rig.vm.stageRebirth() == nil)

        rig.vm.select("bot-beta")
        try await waitUntil { rig.vm.connectionState == .attached }
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-beta"))
        let voiceTask = try #require(rig.vm.voiceTranscriptionTasks.last)
        if cancel { voiceTask.cancel() }
        await transcriber.release.open()
        await voiceTask.value
        rig.vm.select("bot-alpha")
        try await waitUntil { rig.vm.connectionState == .attached }
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
        #expect(await rig.sender.dispatchCount == 0)
    }

    @Test(arguments: [false, true])
    func clearingSideQuestionDoesNotReleaseLiveWorkDuringAbortOrAfterRefusal(abortFails: Bool) async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        await rig.sender.configureSideAbortFailure(abortFails)
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await rig.waitForAttachment()
        await rig.vm.submitSideQuestion("Fixture side question")
        #expect(rig.vm.sideQuestions.isRunning)
        #expect(rig.vm.stageRebirth() == nil)
        let clear = Task { await rig.vm.clearSideQuestions() }
        await rig.sender.abortArrived.wait()
        #expect(rig.vm.sideQuestions.turns.isEmpty)
        #expect(rig.vm.stageRebirth() == nil)
        await rig.sender.releaseAbort.open()
        await clear.value
        #expect(rig.vm.stageRebirth() == nil) // The ACK or refusal is not a terminal event.
        if abortFails {
            await rig.sender.emitSideQuestion(.running)
            #expect(rig.vm.stageRebirth() == nil)
        }
        await rig.sender.emitSideQuestion(abortFails ? .complete : .cancelled)
        try await waitUntil { rig.vm.selectedRebirthItem == .available(name: "bot-alpha") }
        #expect(rig.vm.sideQuestions.turns.isEmpty)
        #expect(await rig.sender.dispatchCount == 0)
    }

    @Test func successorBindingAfterFinalListPreventsHandoffToOldSelector() async throws {
        let daemon = try RebirthWireFixture(daemonRows: [RebirthRig.root])
        defer { daemon.stop() }
        let readArrived = RebirthLatch()
        let releaseRead = RebirthLatch()
        let sender = DaemonSessionSender(socketPath: daemon.socketPath) { _ in
            await readArrived.open()
            await releaseRead.wait()
            return [RebirthRig.fleetRow]
        }
        let rig = try RebirthRig(wireSender: sender)
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await rig.waitForAttachment()
        let confirmation = try #require(rig.vm.stageRebirth())
        let request = try #require(rig.vm.confirmRebirth(confirmation))
        await readArrived.wait()
        await rig.attacher.pushBinding(previousID: "live-alpha", successorID: "next-fixture-worker")
        try await rig.push("fixture_event_barrier")
        await releaseRead.open()
        await request.value
        #expect(daemon.commandTypes == ["list"])
        #expect(rig.vm.stageRebirth() == nil)
    }

    @Test func externalSideQuestionAfterFinalListPreventsWireHandoff() async throws {
        let daemon = try RebirthWireFixture(daemonRows: [RebirthRig.root])
        defer { daemon.stop() }
        let readArrived = RebirthLatch()
        let releaseRead = RebirthLatch()
        let sender = DaemonSessionSender(socketPath: daemon.socketPath) { _ in
            await readArrived.open()
            await releaseRead.wait()
            return [RebirthRig.fleetRow]
        }
        let rig = try RebirthRig(wireSender: sender)
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await rig.waitForAttachment()
        let confirmation = try #require(rig.vm.stageRebirth())
        let request = try #require(rig.vm.confirmRebirth(confirmation))
        await readArrived.wait()
        try await rig.pushSideQuestion(.running, runID: "external-run")
        // A terminal event for another run or another worker is not proof.
        try await rig.pushSideQuestion(.complete, runID: "unrelated-run")
        try await rig.pushSideQuestion(.complete, runID: "external-run", activeID: "different-worker")
        await releaseRead.open()
        await request.value
        #expect(daemon.commandTypes == ["list"])
        #expect(rig.vm.sideQuestions.turns.isEmpty)
        #expect(rig.vm.stageRebirth() == nil)
        try await rig.pushSideQuestion(.complete, runID: "external-run")
        #expect(rig.vm.selectedRebirthNotice == .notSent(.admissionDenied))
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test(arguments: [false, true])
    func droppedSideQuestionStreamDoesNotProveTermination(clearFirst: Bool) async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await rig.waitForAttachment()
        await rig.vm.submitSideQuestion("Fixture side question")
        let runID = try #require(rig.vm.sideQuestions.activeRunId)
        if clearFirst {
            let clear = Task { await rig.vm.clearSideQuestions() }
            await rig.sender.abortArrived.wait()
            await rig.sender.releaseAbort.open()
            await clear.value
            #expect(rig.vm.sideQuestions.turns.isEmpty)
        }
        await rig.sender.dropSideQuestionStream()
        if !clearFirst {
            try await waitUntil { rig.vm.sideQuestions.turns.last?.status == .error }
        }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot()) // Idle main list does not prove BTW stopped.
        #expect(rig.vm.stageRebirth() == nil)
        try await rig.pushSideQuestion(.cancelled, runID: runID)
        #expect(rig.vm.stageRebirth() != nil)
    }

    @Test(arguments: [false, true])
    func competingRetireAndRebirthHaveOneLocalWinner(retireFirst: Bool) async throws {
        let killer = HeldRebirthKiller()
        let rig = try RebirthRig(killer: killer, lister: ArchiveRebirthLister(root: RebirthRig.root))
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await rig.waitForAttachment()
        let target = try #require(rig.vm.selectedEntry)
        let confirmation = try #require(rig.vm.stageRebirth())
        let request = try #require(rig.vm.confirmRebirth(confirmation))
        await rig.sender.arrived.wait()

        if retireFirst {
            rig.vm.requestRetireBot(target.key)
            let retire = try #require(rig.vm.beginRetireBot(rig.vm.pendingRetireBot))
            await killer.arrived.wait()
            #expect(rig.vm.pendingRetireBot == nil)
            await rig.sender.admit.open()
            await rig.sender.reply.open()
            await request.value
            #expect(await rig.sender.dispatchCount == 0)
            await killer.release.open()
            await retire.value
        } else {
            await rig.sender.admit.open()
            await rig.sender.dispatched.wait()
            rig.vm.requestRetireBot(target.key)
            #expect(rig.vm.pendingRetireBot == nil)
            #expect(rig.vm.beginRetireBot(rig.vm.pendingRetireBot) == nil)
            #expect(await killer.calls == 0)
            await rig.sender.reply.open()
            await request.value
        }
    }

    enum ConvertedLocalWork: CaseIterable, Sendable { case send, acknowledgedSend, sideQuestion, recording, voiceSTT, spokenSTT, clipBatch }

    @Test(.timeLimit(.minutes(1)), arguments: ConvertedLocalWork.allCases)
    func liveOnlyConversionKeepsInFlightLocalWork(work: ConvertedLocalWork) async throws {
        let transcriber = HeldRebirthTranscriber(hold: work != .clipBatch)
        let rig = try RebirthRig(voiceTranscriber: transcriber)
        defer { rig.close() }
        let plain = SidebarEntry(kind: .sessions, key: "live-alpha", sessionId: "live-alpha",
                                 hasDurableSessionId: false, activeSessionId: "live-alpha", isOnline: true)
        rig.vm.applyRosterSnapshot(RosterSnapshot(bots: [], sessions: [plain], renames: [], fetchedAt: .now))
        rig.vm.setVisibleList(.sessions)
        rig.vm.select(plain.key)
        try await waitUntil { rig.vm.connectionState == .attached }
        var ordinarySend: Task<Void, Never>?
        switch work {
        case .send, .acknowledgedSend:
            ordinarySend = Task { await rig.vm.sendQuickReply("Fixture send") }
            await rig.sender.normalSendArrived.wait()
            if work == .acknowledgedSend {
                await rig.sender.releaseNormalSend.open()
                await ordinarySend?.value
                #expect(!rig.vm.isSending(plain.key))
                #expect(!rig.vm.pendingMessages(for: plain.key).isEmpty)
            }
        case .sideQuestion:
            await rig.vm.submitSideQuestion("Fixture BTW")
        case .recording, .voiceSTT, .spokenSTT, .clipBatch:
            if work == .spokenSTT { rig.vm.toggleSideQuestionMode() }
            if work == .clipBatch { rig.vm.toggleMultiClipVoiceMode() }
            rig.vm.startVoiceRecording(for: plain)
            if work != .recording {
                await rig.vm.stopAndSendVoiceRecording()
                await transcriber.entered.wait()
            }
            if work == .clipBatch {
                await rig.vm.awaitPendingVoiceTranscriptions()
                try #require(rig.vm.readyUnsentVoiceClips(for: plain.key).count == 1)
                ordinarySend = Task { await rig.vm.sendUnsentVoiceClips(for: plain.key) }
                await rig.sender.normalSendArrived.wait()
            }
        }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        rig.vm.setVisibleList(.bots)
        rig.vm.select("bot-alpha")
        try await waitUntil { rig.vm.connectionState == .attached }
        #expect(rig.vm.selectedEntry?.durableSessionId == "fixture-alpha")
        #expect(rig.vm.stageRebirth() == nil)

        switch work {
        case .send, .clipBatch:
            await rig.sender.releaseNormalSend.open()
            await ordinarySend?.value
            if let wire = await rig.sender.lastNormalWireMessage {
                try await rig.push("message_end", details: ["message": .object([
                    "role": .string("user"), "content": .string(wire),
                    "timestamp": .double(Date.now.timeIntervalSince1970 * 1_000),
                ])])
                rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
            }
        case .acknowledgedSend:
            let wire = try #require(await rig.sender.lastNormalWireMessage)
            try await rig.push("message_end", details: ["message": .object([
                "role": .string("user"), "content": .string("Unrelated fixture echo"),
            ])])
            rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
            #expect(rig.vm.stageRebirth() == nil)
            try await rig.push("message_end", details: ["message": .object([
                "role": .string("user"), "content": .string(wire),
                "timestamp": .double(Date.now.timeIntervalSince1970 * 1_000),
            ])])
            rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        case .sideQuestion:
            await rig.sender.emitSideQuestion(.complete)
        case .recording:
            rig.vm.cancelVoiceRecording()
        case .voiceSTT, .spokenSTT:
            await transcriber.release.open()
            await rig.vm.awaitPendingVoiceTranscriptions()
        }
        try await waitUntil { rig.vm.selectedRebirthItem == .available(name: "bot-alpha") }
    }

    enum SlashDeliveryWitness: CaseIterable, Sendable { case customEcho, expandedSkill, plainTextControl }

    @Test(arguments: SlashDeliveryWitness.allCases)
    func slashDeliveryDoesNotRequireAnUntransformedUserEcho(_ witness: SlashDeliveryWitness) async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        let text = switch witness {
        case .customEcho: "/goal status"
        case .expandedSkill: "/skill:fixture"
        case .plainTextControl: "Fixture plain prompt"
        }
        let send = Task { await rig.vm.sendQuickReply(text) }
        await rig.sender.normalSendArrived.wait()
        let begunBeforeAck = RebirthRig.snapshot()
        await rig.sender.releaseNormalSend.open()
        await send.value
        rig.vm.applyRosterSnapshot(begunBeforeAck)
        #expect(rig.vm.stageRebirth() == nil)
        if witness == .customEcho {
            try await rig.push("message_end", details: ["message": .object([
                "role": .string("custom"), "customType": .string("session_slash_command"),
                "content": .string(text), "display": .bool(true),
                "timestamp": .double(Date.now.timeIntervalSince1970 * 1_000),
                "details": .object(["command": .object([
                    "name": .string("goal"), "args": .string("status"), "text": .string(text),
                ])]),
            ])])
        } else {
            if witness == .expandedSkill {
                try await rig.push("message_end", details: ["message": .object([
                    "role": .string("user"), "content": .array([.object([
                        "type": .string("text"), "text": .string("<skill name=\"fixture\">Fixture skill context</skill>"),
                    ])]),
                ])])
            }
            rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        }
        #expect(rig.vm.selectedRebirthItem == (witness == .plainTextControl ? nil : .available(name: "bot-alpha")))
    }

    @Test func retryEndClearsOnlyItsRetryWork() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        try await rig.push("auto_retry_start", details: ["attempt": .int(1), "maxAttempts": .int(2),
            "delayMs": .int(1_000), "errorMessage": .string("Fixture retry")])
        try await rig.push("agent_end")
        #expect(rig.vm.stageRebirth() == nil)
        try await rig.push("auto_retry_end", details: ["success": .bool(false), "attempt": .int(1)])
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test func turnWithoutAgentEndClearsOnLaterIdleEvidence() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        let older = RebirthRig.snapshot()
        rig.vm.applyRosterSnapshot(older)
        try await waitUntil { rig.vm.connectionState == .attached }
        try await rig.push("turn_start")
        rig.vm.applyRosterSnapshot(older)
        #expect(rig.vm.stageRebirth() == nil)
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        #expect(rig.vm.conversation.isWorking) // No synthetic agent_end was emitted.
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test(arguments: [SideQuestionStatus.complete, .cancelled, .error])
    func navigationKeepsExactTerminalFromOldRoot(_ status: SideQuestionStatus) async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        let roster = try RebirthRig.twoRoots()
        rig.vm.applyRosterSnapshot(roster)
        rig.vm.select("bot-alpha")
        try await waitUntil { rig.vm.connectionState == .attached }
        let alpha = try #require(await rig.attacher.handles.last)
        let oldFrames = try #require(rig.vm.rootFrameCoalescer)
        try await rig.pushSideQuestion(.running, runID: "fake-side-run")
        rig.vm.select("bot-beta")
        try await waitUntil { rig.vm.connectionState == .attached }
        let beta = try #require(await rig.attacher.handles.last)
        try #require(alpha !== beta)
        #expect(alpha.detachCount == 0)
        let betaItems = rig.vm.conversation.items
        let betaGate = rig.vm.selectedRebirthItem
        try await deliverBTW([sideQuestionFrame(status.rawValue, runID: "fake-side-run", liveID: "live-alpha")],
                             to: alpha.event, through: oldFrames)
        try await waitForAttachmentFixture { alpha.detachCount == 1 }
        #expect(beta.detachCount == 0)
        #expect(rig.vm.conversation.items == betaItems)
        #expect(rig.vm.selectedRebirthItem == betaGate)
        #expect(await rig.sender.dispatchCount == 0)
        rig.vm.select("bot-alpha")
        try await waitUntil { rig.vm.connectionState == .attached }
        rig.vm.applyRosterSnapshot(try RebirthRig.twoRoots())
        #expect(rig.vm.selectedEntry?.activeSessionId == "live-alpha")
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
        await rig.sender.configure(evidence: try RebirthRig.twoRoots().rebirthEvidence)
        let confirmation = try #require(rig.vm.stageRebirth())
        let request = try #require(rig.vm.confirmRebirth(confirmation))
        await rig.sender.admit.open()
        await rig.sender.reply.open()
        await request.value
        #expect(await rig.sender.dispatchCount == 1)
    }

    @Test func noTerminalEvenAfterEmptyAttachAndIdleListDoesNotClearGate() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(try RebirthRig.twoRoots())
        rig.vm.select("bot-alpha")
        try await waitUntil { rig.vm.connectionState == .attached }
        let alpha = try #require(await rig.attacher.handles.last)
        try await rig.pushSideQuestion(.running, runID: "fake-side-run")
        rig.vm.select("bot-beta")
        try await waitUntil { rig.vm.connectionState == .attached }
        rig.vm.applyRosterSnapshot(try RebirthRig.twoRoots())
        rig.vm.select("bot-alpha")
        try await waitUntil { rig.vm.connectionState == .attached }
        for _ in 0..<2 {
            rig.vm.applyRosterSnapshot(try RebirthRig.twoRoots())
            #expect(rig.vm.stageRebirth() == nil)
        }
        #expect(alpha.detachCount == 0)
        alpha.disconnect()
        try await waitForAttachmentFixture { alpha.detachCount == 1 }
        #expect(rig.vm.connectionState == .attached)
        #expect(rig.vm.stageRebirth() == nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func unidentifiedListenerRejectsTerminalConflictingWithKnownLocalRun(retained: Bool) async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        let roster = try RebirthRig.twoRoots()
        rig.vm.applyRosterSnapshot(roster)
        rig.vm.select("bot-alpha")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        await rig.vm.submitSideQuestion("Fixture known-store question")
        let runID = try #require(rig.vm.sideQuestions.activeRunId)
        let known = try #require(await rig.attacher.handles.last)

        await rig.attacher.setVerifiedIdentity(false)
        rig.vm.applyRosterSnapshot(RebirthRig.unidentifiedAlpha(in: roster))
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached && known.detachCount == 1 }
        #expect(rig.vm.selectedEntry?.durableSessionId == nil)
        let unidentified = try #require(await rig.attacher.handles.last)
        let frames = try #require(rig.vm.rootFrameCoalescer)
        if retained {
            rig.vm.select("bot-beta")
            try await waitForAttachmentFixture { rig.vm.conversation.activeSessionId == "live-beta" }
        }
        try await deliverBTW([sideQuestionFrame("complete", runID: runID, liveID: "live-alpha", durableID: "fixture-beta")],
                             to: unidentified.event, through: frames)
        await rig.attacher.setVerifiedIdentity(true)
        if !retained {
            // Navigating now must still retain the unidentified listener:
            // the conflicting frame could not have removed its only marker.
            rig.vm.select("bot-beta")
            try await waitForAttachmentFixture { rig.vm.conversation.activeSessionId == "live-beta" }
        }
        rig.vm.applyRosterSnapshot(try RebirthRig.twoRoots())
        rig.vm.select("bot-alpha")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        #expect(rig.vm.stageRebirth() == nil)
        #expect(unidentified.detachCount == 0)
        try await deliverBTW([sideQuestionFrame("complete", runID: runID, liveID: "live-alpha", durableID: "fixture-alpha")],
                             to: unidentified.event, through: frames)
        try await waitForAttachmentFixture { unidentified.detachCount == 1 }
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test(.timeLimit(.minutes(1)))
    func oldRootAppliesTerminalReceivedBeforeEOFDuringReattach() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(try RebirthRig.twoRoots())
        rig.vm.select("bot-alpha")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        let old = try #require(await rig.attacher.handles.last)
        let frames = try #require(rig.vm.rootFrameCoalescer)
        let runID = "fake-terminal-before-eof"
        try await deliverBTW([sideQuestionFrame("running", runID: runID, liveID: "live-alpha")],
                             to: old.event, through: frames)
        rig.vm.select("bot-beta")
        try await waitForAttachmentFixture { rig.vm.conversation.activeSessionId == "live-beta" }
        await rig.attacher.holdNextAttach()
        rig.vm.select("bot-alpha")
        await rig.attacher.heldAttachArrived.wait()
        #expect(old.detachCount == 0)
        // Keep the terminal behind a separate coalescer turn without a sleep.
        frames.flushBudget = 0
        let rounds = frames.flushRounds
        let expected = frames.framesDelivered + 2
        old.event(sideQuestionFrame("running", runID: runID, liveID: "live-alpha"))
        old.event(sideQuestionFrame("cancelled", runID: runID, liveID: "live-alpha"))
        old.disconnect()
        #expect(!frames.handoffIfDrained { true })
        try await waitForAttachmentFixture { frames.framesDelivered == expected && old.detachCount == 1 }
        #expect(frames.flushRounds == rounds + 2)
        #expect(rig.vm.connectionState == .attaching)
        #expect(rig.vm.stageRebirth() == nil)
        await rig.attacher.releaseHeldAttach.open()
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
        #expect(old.detachCount == 1)
    }

    @Test(arguments: [false, true])
    func terminalQueuedWithNavigationSettlesInEitherOrder(navigateFirst: Bool) async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(try RebirthRig.twoRoots())
        rig.vm.select("bot-alpha")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        let old = try #require(await rig.attacher.handles.last)
        let frames = try #require(rig.vm.rootFrameCoalescer)
        try await deliverBTW([sideQuestionFrame("running", runID: "fake-queued", liveID: "live-alpha")],
                             to: old.event, through: frames)
        let expected = frames.framesDelivered + 1
        old.event(sideQuestionFrame("cancelled", runID: "fake-queued", liveID: "live-alpha"))
        if !navigateFirst { try await waitForAttachmentFixture { frames.framesDelivered == expected } }
        rig.vm.select("bot-beta")
        try await waitForAttachmentFixture { frames.framesDelivered == expected && old.detachCount == 1 }
        try await waitForAttachmentFixture { rig.vm.conversation.activeSessionId == "live-beta" }
        await rig.attacher.holdNextAttach()
        rig.vm.select("bot-alpha")
        await rig.attacher.heldAttachArrived.wait()
        #expect(rig.vm.stageRebirth() == nil)
        await rig.attacher.releaseHeldAttach.open()
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
        #expect(old.detachCount == 1)
    }

    @Test func retainedTerminalRejectsInvalidRoutesRunsAndStatuses() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(try RebirthRig.twoRoots())
        rig.vm.select("bot-alpha")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        let old = try #require(await rig.attacher.handles.last)
        let frames = try #require(rig.vm.rootFrameCoalescer)
        let first = "fake-first-run", second = "fake-second-run"
        try await deliverBTW([sideQuestionFrame("running", runID: first, liveID: "live-alpha"),
                              sideQuestionFrame("running", runID: second, liveID: "live-alpha")],
                             to: old.event, through: frames)
        rig.vm.select("bot-beta")
        try await waitForAttachmentFixture { rig.vm.conversation.activeSessionId == "live-beta" }
        try await deliverBTW([
            sideQuestionFrame("complete", runID: first, liveID: "live-beta"),
            sideQuestionFrame("complete", runID: first, liveID: "live-alpha", durableID: "fixture-beta"),
            sideQuestionFrame("complete", runID: "fake-untracked", liveID: "live-alpha"),
            sideQuestionFrame("complete", runID: "", liveID: "live-alpha"),
            sideQuestionFrame("unknown", runID: first, liveID: "live-alpha"),
            .init(type: "side_question_event", value: .object([
                "activeSessionId": .string("live-alpha"), "event": .object(["id": .string(first)]),
            ])),
            sideQuestionFrame("running", runID: "fake-untracked", liveID: "live-alpha"),
            sideQuestionFrame("complete", runID: second, liveID: "live-alpha"),
        ], to: old.event, through: frames)
        #expect(old.detachCount == 0)
        rig.vm.select("bot-alpha")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        #expect(rig.vm.stageRebirth() == nil)
        try await deliverBTW([sideQuestionFrame("error", runID: first, liveID: "live-alpha")],
                             to: old.event, through: frames)
        try await waitForAttachmentFixture { old.detachCount == 1 }
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test(arguments: [false, true])
    func onlyNewestObserverCanSettleItsReusedKeyAndDistinctGenerationsStayHeld(refinesRoute: Bool) async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        let roster = try RebirthRig.twoRoots()
        await rig.attacher.setVerifiedIdentity(!refinesRoute)
        rig.vm.applyRosterSnapshot(refinesRoute ? RebirthRig.unidentifiedAlpha(in: roster) : roster)
        rig.vm.select("bot-alpha")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        let old = try #require(await rig.attacher.handles.last)
        let oldFrames = try #require(rig.vm.rootFrameCoalescer)
        let shared = "fake-shared-run", unique = "fake-old-run"
        try await deliverBTW([sideQuestionFrame("running", runID: shared, liveID: "live-alpha"),
                              sideQuestionFrame("running", runID: unique, liveID: "live-alpha")],
                             to: old.event, through: oldFrames)
        rig.vm.select("bot-beta")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        if refinesRoute {
            await rig.attacher.setVerifiedIdentity(true)
            rig.vm.applyRosterSnapshot(try RebirthRig.twoRoots())
        }
        rig.vm.select("bot-alpha")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        let newer = try #require(await rig.attacher.handles.last)
        let newFrames = try #require(rig.vm.rootFrameCoalescer)
        try #require(old !== newer)
        try await deliverBTW([sideQuestionFrame("running", runID: shared, liveID: "live-alpha")],
                             to: newer.event, through: newFrames)
        rig.vm.select("bot-beta")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        #expect(old.detachCount == 0 && newer.detachCount == 0)
        if !refinesRoute {
            try await deliverBTW([sideQuestionFrame("complete", runID: shared, liveID: "live-alpha")],
                                 to: old.event, through: oldFrames)
        }
        // The old listener must detach after its independent run completes,
        // even if it never receives the transferred run's terminal.
        try await deliverBTW([sideQuestionFrame("complete", runID: unique, liveID: "live-alpha")],
                             to: old.event, through: oldFrames)
        try await waitForAttachmentFixture { old.detachCount == 1 }
        #expect(newer.detachCount == 0)
        rig.vm.select("bot-alpha")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        let revisit = try #require(await rig.attacher.handles.last)
        rig.vm.select("bot-beta")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached && revisit.detachCount == 1 }
        rig.vm.select("bot-alpha")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        // The detached token is inert. The newer generation still owns shared.
        try await deliverBTW([sideQuestionFrame("complete", runID: shared, liveID: "live-alpha")],
                             to: old.event, through: oldFrames)
        #expect(rig.vm.stageRebirth() == nil)
        try await deliverBTW([sideQuestionFrame("complete", runID: shared, liveID: "live-alpha")],
                             to: newer.event, through: newFrames)
        try await waitForAttachmentFixture { newer.detachCount == 1 }
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
        // The daemon may reuse an ID after termination: no tombstones.
        try await rig.pushSideQuestion(.running, runID: shared)
        #expect(rig.vm.stageRebirth() == nil)
        try await rig.pushSideQuestion(.complete, runID: shared)
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
        #expect(old.detachCount == 1 && newer.detachCount == 1 && revisit.detachCount == 1)
    }

    @Test func observationOnlyRunningDoesNotPruneValidRetainedListener() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(try RebirthRig.twoRoots())
        rig.vm.select("bot-alpha")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        let retained = try #require(await rig.attacher.handles.last)
        let retainedFrames = try #require(rig.vm.rootFrameCoalescer)
        let runID = "fake-run-with-retained-listener"
        let running = sideQuestionFrame("running", runID: runID, liveID: "live-alpha")
        let terminal = sideQuestionFrame("complete", runID: runID, liveID: "live-alpha")
        try await deliverBTW([running], to: retained.event, through: retainedFrames)
        #expect(rig.vm.stageRebirth() == nil)

        rig.vm.select("bot-beta")
        try await waitForAttachmentFixture { rig.vm.conversation.activeSessionId == "live-beta" && rig.vm.connectionState == .attached }
        #expect(retained.detachCount == 0)
        rig.vm.select("bot-alpha")
        try await waitForAttachmentFixture { rig.vm.conversation.activeSessionId == "live-alpha" && rig.vm.connectionState == .attached }
        let newer = try #require(await rig.attacher.handles.last)
        let newerFrames = try #require(rig.vm.rootFrameCoalescer)
        try #require(retained !== newer)
        // Invalidate only the foreground socket. The retained socket has not
        // seen a topology event, so it remains eligible to settle the run.
        try await deliverBTW([
            .init(type: "session_binding", value: .object([
                "previousActiveSessionId": .string("live-alpha"), "activeSessionId": .string("live-new"),
            ])),
            running,
            terminal,
        ], to: newer.event, through: newerFrames)

        rig.vm.select("bot-beta")
        try await waitForAttachmentFixture { rig.vm.conversation.activeSessionId == "live-beta" && newer.detachCount == 1 }
        #expect(retained.detachCount == 0)
        try await deliverBTW([terminal], to: retained.event, through: retainedFrames)
        try await waitForAttachmentFixture { retained.detachCount == 1 }
        rig.vm.select("bot-alpha")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
        #expect(retained.detachCount == 1 && newer.detachCount == 1)
    }

    @Test(arguments: [false, true])
    func observationOnlyEchoRefreshesRetainedRunWithoutTakingOwnership(applyDelayedProof: Bool) async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        let roster = try RebirthRig.twoRoots()
        await rig.attacher.setVerifiedIdentity(false)
        rig.vm.applyRosterSnapshot(RebirthRig.unidentifiedAlpha(in: roster))
        rig.vm.select("bot-alpha")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        let retained = try #require(await rig.attacher.handles.last)
        let retainedFrames = try #require(rig.vm.rootFrameCoalescer)
        let runID = "fake-run-with-refined-store"
        try await deliverBTW([sideQuestionFrame("running", runID: runID, liveID: "live-alpha")],
                             to: retained.event, through: retainedFrames)
        // Sample a stop after the first running event, but release the result
        // only after the next running event has been delivered on another socket.
        var savedAlpha = try #require(RebirthRig.root.objectValue)
        savedAlpha.removeValue(forKey: "workerState")
        let delayed = try RebirthRig.twoRoots(alpha: .object(savedAlpha))
        let proof = try #require(delayed.rebirthEvidence)
        try #require(proof.provesWorkerStopped(durableID: nil, liveID: "live-alpha"))
        try #require(proof.provesWorkerStopped(durableID: "fixture-alpha", liveID: "live-alpha"))

        rig.vm.select("bot-beta")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        rig.vm.select("bot-alpha")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        let newer = try #require(await rig.attacher.handles.last)
        let newerFrames = try #require(rig.vm.rootFrameCoalescer)
        try #require(newer !== retained)
        try await deliverBTW([
            .init(type: "session_binding", value: .object([
                "previousActiveSessionId": .string("live-alpha"), "activeSessionId": .string("live-alpha-rebound"),
            ])),
            sideQuestionFrame("running", runID: runID, liveID: "live-alpha", durableID: "fixture-alpha"),
        ], to: newer.event, through: newerFrames)

        rig.vm.select("bot-beta")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached && newer.detachCount == 1 }
        if applyDelayedProof { rig.vm.applyRosterSnapshot(delayed) }
        await rig.attacher.setVerifiedIdentity(true)
        let rebound = RebirthRig.edit(RebirthRig.root, "activeSessionId", .string("live-alpha-rebound"))
        var newRoster = try RebirthRig.twoRoots(alpha: rebound)
        // Update selection/idle state without a fresh stop-proof list sample.
        newRoster.rebirthListStartedAt = nil
        rig.vm.applyRosterSnapshot(newRoster)
        rig.vm.select("bot-alpha")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        #expect(retained.detachCount == 0)
        #expect(rig.vm.stageRebirth() == nil) // Now only the durable identity matches.
        try await deliverBTW([sideQuestionFrame("complete", runID: runID, liveID: "live-alpha", durableID: "fixture-other")],
                             to: retained.event, through: retainedFrames)
        #expect(rig.vm.stageRebirth() == nil)
        try await deliverBTW([sideQuestionFrame("complete", runID: runID, liveID: "live-alpha", durableID: "fixture-alpha")],
                             to: retained.event, through: retainedFrames)
        try await waitForAttachmentFixture { retained.detachCount == 1 }
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test(.timeLimit(.minutes(1)))
    func runningBehindUnknownWorkerGenerationVetoesAfterEmptyReattach() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        await rig.attacher.setSnapshotCursor(generation: "fake-before-replacement", sequence: 10)
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        let old = try #require(await rig.attacher.handles.last)
        let frames = try #require(rig.vm.rootFrameCoalescer)
        let runID = "fake-run-during-replacement"
        frames.flushBudget = 60 // Keep these two fixture frames in one actor turn.
        let rounds = frames.flushRounds
        await rig.attacher.holdNextAttach()
        try await deliverBTW([
            .init(type: "session_event", value: .object([
                "activeSessionId": .string("live-alpha"), "event": .object(["type": .string("fixture_event_barrier")]),
                "meta": .object(["cursor": .object([
                    "generation": .string("fake-after-replacement"), "sequence": .int(1),
                ])]),
            ])),
            sideQuestionFrame("running", runID: runID, liveID: "live-alpha"),
        ], to: old.event, through: frames)
        #expect(frames.flushRounds == rounds + 1)
        await rig.attacher.heldAttachArrived.wait()
        #expect(old.detachCount == 1)
        await rig.attacher.setSnapshotCursor(generation: "fake-after-replacement", sequence: 1)
        await rig.attacher.releaseHeldAttach.open()
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        #expect(rig.vm.conversation.items.isEmpty)
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        #expect(rig.vm.stageRebirth() == nil)
        try await rig.pushSideQuestion(.complete, runID: runID)
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test func runningAfterTopologyNoticeVetoesAfterNavigation() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(try RebirthRig.twoRoots())
        rig.vm.select("bot-alpha")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        let old = try #require(await rig.attacher.handles.last)
        let frames = try #require(rig.vm.rootFrameCoalescer)
        let runID = "fake-run-after-topology-notice"
        try await deliverBTW([
            .init(type: "session_binding", value: .object([
                "previousActiveSessionId": .string("live-alpha"), "activeSessionId": .string("live-new"),
            ])),
            sideQuestionFrame("running", runID: runID, liveID: "live-alpha"),
            sideQuestionFrame("complete", runID: runID, liveID: "live-alpha"),
        ], to: old.event, through: frames)
        rig.vm.select("bot-beta")
        try await waitForAttachmentFixture { rig.vm.conversation.activeSessionId == "live-beta" && old.detachCount == 1 }
        rig.vm.select("bot-alpha")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        rig.vm.applyRosterSnapshot(try RebirthRig.twoRoots())
        #expect(rig.vm.stageRebirth() == nil)
        try await rig.pushSideQuestion(.complete, runID: runID)
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test(arguments: ["session_binding", "session_replaced", "session_resynced", "session_attached", "session_detached"],
                     [false, true])
    func topologyNoticeRevokesRouteInEitherNavigationOrder(_ type: String, navigateFirst: Bool) async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(try RebirthRig.twoRoots())
        rig.vm.select("bot-alpha")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        let old = try #require(await rig.attacher.handles.last)
        let frames = try #require(rig.vm.rootFrameCoalescer)
        let runID = "fake-invalidated-route"
        try await deliverBTW([sideQuestionFrame("running", runID: runID, liveID: "live-alpha")],
                             to: old.event, through: frames)
        if navigateFirst { rig.vm.select("bot-beta") }
        try await deliverBTW([.init(type: type, value: .object([
            "activeSessionId": .string("live-alpha"), "previousActiveSessionId": .string("live-alpha"),
        ]))], to: old.event, through: frames)
        if !navigateFirst {
            try await deliverBTW([sideQuestionFrame("complete", runID: runID, liveID: "live-alpha")],
                                 to: old.event, through: frames)
            rig.vm.select("bot-beta")
        }
        try await waitForAttachmentFixture { rig.vm.conversation.activeSessionId == "live-beta" && old.detachCount == 1 }
        try await deliverBTW([sideQuestionFrame("complete", runID: runID, liveID: "live-alpha")],
                             to: old.event, through: frames)
        rig.vm.select("bot-alpha")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        #expect(rig.vm.stageRebirth() == nil)
        try await rig.pushSideQuestion(.complete, runID: runID)
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test(arguments: ["session_closed", "session_binding", "daemon_closing", "session_event"])
    func retainedRootRouteLossDoesNotSettleItsRuns(_ type: String) async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        await rig.attacher.setSnapshotCursor(generation: "fake-original-generation", sequence: 0)
        rig.vm.applyRosterSnapshot(try RebirthRig.twoRoots())
        rig.vm.select("bot-alpha")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        let old = try #require(await rig.attacher.handles.last)
        let frames = try #require(rig.vm.rootFrameCoalescer)
        try await rig.pushSideQuestion(.running, runID: "fake-route-loss-run")
        rig.vm.select("bot-beta")
        try await waitForAttachmentFixture { rig.vm.conversation.activeSessionId == "live-beta" }
        let beta = try #require(await rig.attacher.handles.last)
        #expect(old.detachCount == 0)
        try await deliverBTW([.init(type: type, value: .object([
            "activeSessionId": .string("live-alpha"), "reason": .string("killed"),
            "previousActiveSessionId": .string("live-alpha"),
            "meta": .object(["cursor": .object([
                "generation": .string("fake-successor-generation"), "sequence": .int(1),
            ])]),
        ]))], to: old.event, through: frames)
        try await waitForAttachmentFixture { old.detachCount == 1 }
        #expect(beta.detachCount == 0)
        #expect(rig.vm.connectionState == .attached)
        #expect(rig.vm.conversation.activeSessionId == "live-beta")
        try await deliverBTW([sideQuestionFrame("complete", runID: "fake-route-loss-run", liveID: "live-alpha")],
                             to: old.event, through: frames)
        rig.vm.select("bot-alpha")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        #expect(rig.vm.stageRebirth() == nil)
        #expect(old.detachCount == 1)
    }

    @Test func retainedTerminalCannotClearIndependentMainWork() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(try RebirthRig.twoRoots())
        rig.vm.select("bot-alpha")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        let old = try #require(await rig.attacher.handles.last)
        let frames = try #require(rig.vm.rootFrameCoalescer)
        try await rig.pushSideQuestion(.running, runID: "fake-busy-main-run")
        rig.vm.select("bot-beta")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        rig.vm.select("bot-alpha")
        try await waitForAttachmentFixture { rig.vm.connectionState == .attached }
        try await rig.push("turn_start")
        try await deliverBTW([sideQuestionFrame("complete", runID: "fake-busy-main-run", liveID: "live-alpha")],
                             to: old.event, through: frames)
        try await waitForAttachmentFixture { old.detachCount == 1 }
        #expect(rig.vm.stageRebirth() == nil)
        #expect(await rig.sender.dispatchCount == 0)
        try await rig.push("turn_end")
        rig.vm.applyRosterSnapshot(try RebirthRig.twoRoots())
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test(arguments: [false, true])
    func detachedExternalSideQuestionWaitsForTerminalOrWorkerReplacement(_ workerRestarted: Bool) async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        let older = RebirthRig.snapshot()
        rig.vm.applyRosterSnapshot(older)
        try await waitUntil { rig.vm.connectionState == .attached }
        let held = try #require(await rig.attacher.handles.last)
        try await rig.pushSideQuestion(.running, runID: "external-fixture-run")
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        #expect(rig.vm.stageRebirth() == nil) // Same connected worker: list lacks BTW status.
        rig.vm.setVisibleList(.sessions)
        rig.vm.applyRosterSnapshot(older)
        rig.vm.setVisibleList(.bots)
        try await waitUntil { rig.vm.connectionState == .attached }
        #expect(rig.vm.stageRebirth() == nil)
        rig.vm.setVisibleList(.sessions)
        let root = workerRestarted ? RebirthRig.edit(RebirthRig.root, "activeSessionId", .string("new-fixture-worker")) : RebirthRig.root
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot(root: root))
        rig.vm.setVisibleList(.bots)
        try await waitUntil { rig.vm.connectionState == .attached }
        if !workerRestarted {
            #expect(held.detachCount == 0)
            #expect(rig.vm.stageRebirth() == nil)
            try await rig.pushSideQuestion(.complete, runID: "external-fixture-run")
        }
        try await waitForAttachmentFixture { held.detachCount == 1 }
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test(arguments: [false, true])
    func dedicatedCompletedAnswerAndHistorySurviveMainTerminalFirst(fixtureEnabled: Bool) async throws {
        let rig = try RebirthRig(fixtureEnabled: fixtureEnabled)
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        await rig.vm.submitSideQuestion("Fixture first question")
        let runID = try #require(rig.vm.sideQuestions.activeRunId)
        try await rig.pushSideQuestion(.complete, runID: runID)
        await rig.sender.emitSideQuestion(.complete, answer: "Fixture completed answer")
        try await waitUntil { rig.vm.sideQuestions.turns.last?.status == .complete }
        #expect(rig.vm.sideQuestions.turns.last?.answer == "Fixture completed answer")
        #expect(rig.vm.sideQuestions.turns.last?.errorMessage == nil)
        await rig.vm.submitSideQuestion("Fixture follow-up question")
        #expect(await rig.sender.lastSideQuestionPrevious == [
            SideQuestionPreviousTurn(question: "Fixture first question", answer: "Fixture completed answer"),
        ])
        await rig.sender.emitSideQuestion(.cancelled)
    }

    @Test(arguments: [false, true], [SideQuestionStatus.cancelled, .complete])
    func dedicatedTerminalProjectsAfterMainSessionClosed(fixtureEnabled: Bool, terminal: SideQuestionStatus) async throws {
        let rig = try RebirthRig(fixtureEnabled: fixtureEnabled)
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        await rig.vm.submitSideQuestion("Fixture question before close")
        await rig.attacher.pushClosed(activeID: "live-alpha", reason: "killed")
        try await waitUntil { rig.vm.selectedEntry == nil }
        await rig.sender.emitSideQuestion(terminal, answer: "Fixture terminal answer")
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        rig.vm.select("bot-alpha")
        try await waitUntil { rig.vm.sideQuestions.turns.last?.status == terminal }
        #expect(rig.vm.sideQuestions.turns.last?.answer == "Fixture terminal answer")
        #expect(rig.vm.sideQuestions.turns.last?.errorMessage == nil)
    }

    @Test(arguments: [false, true])
    func retryInvalidatesContextOnlyForFixtureRebirth(fixtureEnabled: Bool) async throws {
        let rig = try RebirthRig(fixtureEnabled: fixtureEnabled)
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        await rig.vm.loadContextStats()
        let original = try #require(rig.vm.contextStats)
        await rig.attacher.holdNextAttach()
        rig.vm.retryAttach()
        await rig.attacher.heldAttachArrived.wait()
        #expect(rig.vm.contextStats == (fixtureEnabled ? nil : original))
        await rig.attacher.releaseHeldAttach.open()
        try await waitUntil { rig.vm.connectionState == .attached }
    }

    @Test(arguments: [RebirthWireFixture.SideQuestionReply.typelessRefusal, .malformedErrorRefusal])
    func ordinarySideQuestionCorrelatedRefusalDoesNotSendCleanupAbort(_ reply: RebirthWireFixture.SideQuestionReply) async throws {
        let daemon = try RebirthWireFixture(sideQuestionReply: reply)
        defer { daemon.stop() }
        let rig = try RebirthRig(fixtureEnabled: false, wireSender: daemon.sender)
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        await rig.vm.submitSideQuestion("Fixture refused question")
        #expect(rig.vm.sideQuestions.turns.last?.status == .error)
        let expected = DaemonClient.ClientError.daemonRefusal("start_side_question",
            reply == .typelessRefusal ? "Fixture start refused." : nil)
        #expect(rig.vm.sideQuestions.turns.last?.errorMessage == String(describing: expected))
        #expect(daemon.commandTypes == ["attach", "start_side_question"])
    }

    @Test(arguments: [false, true], [false, true])
    func ordinaryStopAndClearKeepOriginalRouteAfterMainSessionClosed(fixtureEnabled: Bool, clear: Bool) async throws {
        let rig = try RebirthRig(fixtureEnabled: fixtureEnabled)
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        await rig.vm.submitSideQuestion("Fixture question with dedicated terminal held")
        let runID = try #require(rig.vm.sideQuestions.activeRunId)
        await rig.attacher.pushClosed(activeID: "live-alpha", reason: "killed")
        try await waitUntil { rig.vm.selectedEntry == nil }
        let successor = RebirthRig.edit(RebirthRig.root, "activeSessionId", .string("live-successor"))
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot(root: successor))
        rig.vm.select("bot-alpha")
        #expect(rig.vm.selectedEntry?.activeSessionId == "live-successor")
        #expect(rig.vm.sideQuestions.activeRunId == runID)
        await rig.sender.releaseAbort.open()
        if clear {
            await rig.vm.clearSideQuestions()
            #expect(rig.vm.sideQuestions.turns.isEmpty)
        } else {
            await rig.vm.abortSideQuestion()
        }
        #expect(await rig.sender.lastAbortLiveID == "live-alpha")
        #expect(await rig.sender.lastAbortRunID == runID)
        await rig.sender.emitSideQuestion(.cancelled)
    }

    @Test func mainTerminalCannotBeUndoneByBufferedDedicatedRunningAndDrop() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        await rig.sender.holdSideQuestionStart()
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        let submit = Task { await rig.vm.submitSideQuestion("Fixture dual-stream BTW") }
        await rig.sender.sideStartArrived.wait()
        let runID = try #require(rig.vm.sideQuestions.activeRunId)
        // The main subscriber sees terminal first. The fixture releases a
        // dedicated stream with older progress buffered ahead of its failure.
        await rig.sender.bufferProgressBeforeSideStartResponse()
        try await rig.pushSideQuestion(.complete, runID: runID)
        #expect(rig.vm.stageRebirth() == nil) // Local start RPC still held.
        await rig.sender.releaseSideStart.open()
        await submit.value
        try await waitUntil { rig.vm.sideQuestions.turns.last?.status == .error }
        #expect(rig.vm.sideQuestions.turns.last?.answer == "Stale dedicated progress")
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test(arguments: [false, true], [false, true])
    func unverifiedAttachSideQuestionSettlesAfterNameBecomesVerified(renaming: Bool, instanceStampPresent: Bool) async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        if !instanceStampPresent { await rig.attacher.setInstanceID(nil) }
        if renaming {
            await rig.attacher.setSnapshotName("previous-fixture-name")
            rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        } else {
            await rig.attacher.setSnapshotName(nil)
            let plain = SidebarEntry(kind: .sessions, key: "fixture-alpha", sessionId: "fixture-alpha",
                                     activeSessionId: "live-alpha", isOnline: true)
            rig.vm.applyRosterSnapshot(RosterSnapshot(bots: [], sessions: [plain], renames: [], fetchedAt: .now))
            rig.vm.setVisibleList(.sessions)
        }
        try await waitUntil { rig.vm.connectionState == .attached }
        try await rig.pushSideQuestion(.running, runID: "fixture-name-change")
        await rig.attacher.setInstanceID("fake-instance-1")
        await rig.attacher.setSnapshotName("bot-alpha")
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        if renaming { rig.vm.retryAttach() } else { rig.vm.setVisibleList(.bots) }
        try await waitUntil { rig.vm.connectionState == .attached }
        #expect(rig.vm.stageRebirth() == nil)
        try await rig.pushSideQuestion(.complete, runID: "fixture-name-change")
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test func dedicatedTerminalSettlesIdentityOnlyAttachedSideQuestionWithoutMainTerminal() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        await rig.attacher.setSnapshotName("fixture-worker-previous-name")
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        await rig.vm.submitSideQuestion("Fixture local question during rename")
        let runID = try #require(rig.vm.sideQuestions.activeRunId)
        try await rig.pushSideQuestion(.running, runID: runID)
        rig.vm.setVisibleList(.sessions) // Miss the main subscriber terminal.
        await rig.sender.emitSideQuestion(.complete)
        await rig.attacher.setSnapshotName("bot-alpha")
        rig.vm.setVisibleList(.bots)
        try await waitUntil { rig.vm.connectionState == .attached }
        try await waitUntil { rig.vm.sideQuestions.turns.last?.status == .complete }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test func nameGapSubscriptionDoesNotMisattributeSuccessorRunningFrame() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        await rig.attacher.setSnapshotName("fixture-worker-previous-name")
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        // Same selector: this unstamped frame can be from the recovered B
        // process, even though the original subscriber attached to A.
        await rig.attacher.setSnapshotName("bot-alpha")
        await rig.attacher.setInstanceID("fake-instance-2")
        try await rig.pushSideQuestion(.running, runID: "fixture-successor-run")
        let successor = RebirthRig.edit(RebirthRig.root, "workerInstanceId", .string("fake-instance-2"))
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot(root: successor))
        rig.vm.retryAttach()
        try await waitUntil { rig.vm.connectionState == .attached }
        #expect(rig.vm.stageRebirth() == nil)
        try await rig.pushSideQuestion(.complete, runID: "fixture-successor-run")
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test(arguments: [false, true])
    func ordinarySideQuestionAbortAndClearRouteWhileRebirthIsHardOff(clear: Bool) async throws {
        let rig = try RebirthRig(fixtureEnabled: false)
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        await rig.vm.submitSideQuestion("Fixture ordinary BTW")
        let runID = try #require(rig.vm.sideQuestions.activeRunId)
        let abort = Task {
            if clear { await rig.vm.clearSideQuestions() } else { await rig.vm.abortSideQuestion() }
        }
        await rig.sender.abortArrived.wait()
        #expect(await rig.sender.lastAbortLiveID == "live-alpha")
        #expect(await rig.sender.lastAbortRunID == runID)
        await rig.sender.releaseAbort.open()
        await abort.value
        await rig.sender.emitSideQuestion(.cancelled)
        if clear { #expect(rig.vm.sideQuestions.turns.isEmpty) }
        else { try await waitUntil { rig.vm.sideQuestions.turns.last?.status == .cancelled } }
        #expect(rig.vm.stageRebirth() == nil)
    }

    @Test func identicalExternalRunIDsStaySeparateAcrossRoots() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        let alpha = RebirthRig.snapshot()
        let betaRoot = RebirthRig.edit(RebirthRig.edit(RebirthRig.root,
            "sessionId", .string("fixture-beta")), "activeSessionId", .string("live-beta"))
        let betaPath = RebirthRig.edit(betaRoot, "sessionFile", .string("/tmp/fake-beta.jsonl"))
        let beta = RebirthRig.snapshot(name: "bot-beta", root: RebirthRig.edit(betaPath, "workerInstanceId", .string("fake-instance-beta")))
        let alphaProof = try #require(alpha.rebirthEvidence)
        let betaProof = try #require(beta.rebirthEvidence)
        var roster = RosterSnapshot(bots: alpha.bots + beta.bots, renames: [], fetchedAt: .now)
        roster.rebirthEvidence = RebirthEvidence(fleetRows: alphaProof.fleetRows + betaProof.fleetRows,
                                                 daemonRows: alphaProof.daemonRows + betaProof.daemonRows)
        rig.vm.applyRosterSnapshot(roster)
        rig.vm.select("bot-alpha")
        try await waitUntil { rig.vm.connectionState == .attached }
        try await rig.pushSideQuestion(.running, runID: "same-fixture-run")
        rig.vm.select("bot-beta")
        try await waitUntil { rig.vm.connectionState == .attached }
        try await rig.pushSideQuestion(.running, runID: "same-fixture-run")
        rig.vm.select("bot-alpha")
        try await waitUntil { rig.vm.connectionState == .attached }
        #expect(rig.vm.stageRebirth() == nil)
        try await rig.pushSideQuestion(.complete, runID: "same-fixture-run")
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
        rig.vm.select("bot-beta")
        try await waitUntil { rig.vm.connectionState == .attached }
        #expect(rig.vm.stageRebirth() == nil)
        try await rig.pushSideQuestion(.complete, runID: "same-fixture-run")
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-beta"))
    }

    @Test func savedOnlyBootListCannotReapUnknownOwnerAcknowledgedAfterTheSample() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        // The listed live row exists before the main attach completes. Delay
        // that attach so our local start has no verified worker-instance stamp.
        await rig.attacher.holdNextAttach()
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        await rig.attacher.heldAttachArrived.wait()
        await rig.sender.holdSideQuestionStart()
        let submit = Task { await rig.vm.submitSideQuestion("Fixture BTW during adoption") }
        await rig.sender.sideStartArrived.wait()
        // During supervisor boot, list(all: true) can sample the saved row
        // before adoption registers the durable worker. Hold that response.
        let heldSavedList = RebirthRig.snapshot(root: .object([
            "id": .string("fixture-alpha"), "sessionId": .string("fixture-alpha"),
            "activeSessionId": .string("fixture-alpha"), "sessionFile": .string("/tmp/fake-alpha.jsonl"),
            "sessionName": .string("bot-alpha"), "rlmDepth": .int(0), "lifecycle": .string("live"),
            "activity": .string("idle"), "isSessionActive": .bool(false),
            "isStreaming": .bool(false), "isCompacting": .bool(false),
            "attachedClients": .int(0), "messageCount": .int(1),
            "sessionActions": .object(["queuedCount": .int(0), "steering": .array([]), "followUps": .array([])]),
        ]))
        let savedEvidence = try #require(heldSavedList.rebirthEvidence)
        #expect(savedEvidence.provesWorkerStopped(durableID: "fixture-alpha", liveID: "live-alpha"))
        await rig.attacher.setInstanceID("fake-instance-2")
        await rig.attacher.releaseHeldAttach.open()
        await rig.sender.releaseSideStart.open()
        await submit.value // ACK from successor; no .running yet.
        rig.vm.applyRosterSnapshot(heldSavedList)
        let successor = RebirthRig.edit(RebirthRig.root, "workerInstanceId", .string("fake-instance-2"))
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot(root: successor))
        try await waitUntil { rig.vm.connectionState == .attached }
        #expect(rig.vm.stageRebirth() == nil) // ACK, not the older saved sample, wins.
        await rig.sender.emitSideQuestion(.running, answer: "Fixture progress")
        try await waitUntil { rig.vm.sideQuestions.turns.last?.answer == "Fixture progress" }
        #expect(rig.vm.stageRebirth() == nil)
        await rig.sender.emitSideQuestion(.complete)
        try await waitUntil { rig.vm.selectedRebirthItem == .available(name: "bot-alpha") }
    }

    @Test func delayedPredecessorListCannotReapLocalACKWithChangedAttach() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        await rig.sender.holdSideQuestionStart()
        let submit = Task { await rig.vm.submitSideQuestion("Fixture RPC before worker replacement") }
        await rig.sender.sideStartArrived.wait()
        let stale = RebirthRig.snapshot()
        await rig.attacher.setInstanceID("fake-instance-2")
        rig.vm.retryAttach()
        try await waitUntil { rig.vm.connectionState == .attached }
        await rig.sender.releaseSideStart.open()
        await submit.value // The dedicated stream hasn't supplied a running event.
        rig.vm.applyRosterSnapshot(stale)
        let successor = RebirthRig.edit(RebirthRig.root, "workerInstanceId", .string("fake-instance-2"))
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot(root: successor))
        #expect(rig.vm.connectionState == .attached)
        #expect(await rig.attacher.attachCount == 2)
        #expect(rig.vm.stageRebirth() == nil)
        await rig.sender.emitSideQuestion(.complete)
        try await waitUntil { rig.vm.selectedRebirthItem == .available(name: "bot-alpha") }
    }

    @Test(arguments: [false, true])
    func delayedPreAttachListCannotReapSuccessorSideQuestion(local: Bool) async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        let predecessor = RebirthRig.snapshot()
        rig.vm.applyRosterSnapshot(predecessor)
        try await waitUntil { rig.vm.connectionState == .attached }
        // A refresh started and sampled old A, but its response is held.
        let heldList = RebirthRig.snapshot()
        let releaseHeldList = RebirthLatch()
        let pendingList = Task {
            await releaseHeldList.wait()
            rig.vm.applyRosterSnapshot(heldList)
        }
        await rig.attacher.setInstanceID("fake-instance-2")
        rig.vm.retryAttach()
        try await waitUntil { rig.vm.connectionState == .attached }
        let attachedBefore = await rig.attacher.attachCount
        let runID: String
        if local {
            await rig.vm.submitSideQuestion("Fixture successor local BTW")
            runID = try #require(rig.vm.sideQuestions.activeRunId)
        } else {
            runID = "fixture-successor-external-btw"
        }
        try await rig.pushSideQuestion(.running, runID: runID)
        await releaseHeldList.open()
        await pendingList.value
        #expect(rig.vm.connectionState == .attached)
        #expect(await rig.attacher.attachCount == attachedBefore)
        let successor = RebirthRig.edit(RebirthRig.root, "workerInstanceId", .string("fake-instance-2"))
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot(root: successor))
        #expect(rig.vm.stageRebirth() == nil)
        try await rig.pushSideQuestion(.complete, runID: runID)
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test func delayedDedicatedTerminalRetiresUnboundMainEchoAfterLocalACKInstanceStops() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        await rig.vm.submitSideQuestion("Fixture question delivered on both sockets")
        let runID = try #require(rig.vm.sideQuestions.activeRunId)
        await rig.sender.emitSideQuestion(.running, answer: "Fixture progress")
        try await rig.pushSideQuestion(.running, runID: runID)
        try await waitUntil { rig.vm.sideQuestions.turns.last?.answer == "Fixture progress" }
        await rig.attacher.setInstanceID("fake-instance-2")
        let successor = RebirthRig.edit(RebirthRig.root, "workerInstanceId", .string("fake-instance-2"))
        let recovered = RebirthRig.snapshot(root: successor)
        let proof = try #require(recovered.rebirthEvidence)
        #expect(proof.provesWorkerStopped(durableID: "fixture-alpha", liveID: "live-alpha", instanceID: "fake-instance-1"))
        #expect(!proof.provesWorkerStopped(durableID: "fixture-alpha", liveID: "live-alpha"))
        rig.vm.applyRosterSnapshot(recovered)
        try await waitUntil { rig.vm.connectionState == .attached }
        #expect(await rig.attacher.attachCount == 2)
        #expect(rig.vm.stageRebirth() == nil)
        await rig.sender.emitSideQuestion(.complete, answer: "Fixture late dedicated answer")
        try await waitUntil { rig.vm.sideQuestions.turns.last?.status == .complete }
        #expect(rig.vm.sideQuestions.turns.last?.answer == "Fixture late dedicated answer")
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test(arguments: [false, true], [false, true])
    func sameLiveIDWorkerRecoveryRequiresNewAttachmentAndReapsPredecessorBTW(local: Bool, withPathlessNeighbour: Bool) async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        if local {
            await rig.vm.submitSideQuestion("Fixture predecessor BTW")
            await rig.sender.dropSideQuestionStream()
            try await waitUntil { rig.vm.sideQuestions.turns.last?.status == .error }
        } else {
            try await rig.pushSideQuestion(.running, runID: "old-fixture-run")
        }
        #expect(rig.vm.stageRebirth() == nil)
        await rig.attacher.setInstanceID("fake-instance-2")
        let root = RebirthRig.edit(RebirthRig.root, "workerInstanceId", .string("fake-instance-2"))
        let neighbour = wireRoot([
            "id": .string("pathless-live"), "activeSessionId": .string("pathless-live"),
            "sessionId": .string("pathless-session"), "sessionName": nil,
            "sessionFile": .string(""), "runtimeKind": .string("top-level"),
        ])
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot(root: root, otherRows: withPathlessNeighbour ? [neighbour] : []))
        #expect(rig.vm.stageRebirth() == nil) // The predecessor attachment cannot authorize.
        try await waitUntil { rig.vm.connectionState == .attached }
        #expect(await rig.attacher.attachCount == 2)
        #expect(rig.vm.selectedEntry?.activeSessionId == "live-alpha")
        #expect(rig.vm.selectedEntry?.sessionId == "fixture-alpha")
        if !local {
            #expect(rig.vm.stageRebirth() == nil) // The broadcast was not instance-stamped.
            try await rig.pushSideQuestion(.complete, runID: "old-fixture-run")
        }
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test func localSideQuestionStartRemainsBusyAcrossSameIDRecovery() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        await rig.sender.holdSideQuestionStart()
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        let submit = Task { await rig.vm.submitSideQuestion("Fixture start before worker recovery") }
        await rig.sender.sideStartArrived.wait()
        await rig.attacher.setInstanceID("fake-instance-2")
        let root = RebirthRig.edit(RebirthRig.root, "workerInstanceId", .string("fake-instance-2"))
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot(root: root))
        try await waitUntil { rig.vm.connectionState == .attached }
        #expect(await rig.attacher.attachCount == 2)
        #expect(rig.vm.stageRebirth() == nil)
        #expect(await rig.sender.dispatchCount == 0)
        await rig.sender.releaseSideStart.open()
        await submit.value
        #expect(rig.vm.stageRebirth() == nil)
        await rig.sender.emitSideQuestion(.complete)
        try await waitUntil { rig.vm.selectedRebirthItem == .available(name: "bot-alpha") }
    }

    @Test(arguments: [RebirthWireFixture.PromptReply.unknownActiveSession, .updateRestarting, .workerOverloaded, .unknownError])
    func realOrdinaryPromptRefusalOnlyReleasesProvenNonAdmission(_ reply: RebirthWireFixture.PromptReply) async throws {
        let daemon = try RebirthWireFixture(daemonRows: [RebirthRig.root], promptReply: reply)
        defer { daemon.stop() }
        let rig = try RebirthRig(wireSender: daemon.sender)
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        rig.vm.setDraft("Fixture original text", for: "bot-alpha")
        await rig.vm.sendMessage(for: "bot-alpha")
        #expect(daemon.commandTypes == ["prompt"])
        #expect(rig.vm.draft(for: "bot-alpha") == "Fixture original text")
        #expect(rig.vm.sendError(for: "bot-alpha") != nil)
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        #expect(rig.vm.selectedRebirthItem == (reply == .unknownError ? nil : .available(name: "bot-alpha")))
    }

    @Test(arguments: [false, true])
    func ordinaryPromptRPCAndPendingProofSurviveSameIDRecovery(echoBeforeAck: Bool) async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        let send = Task { await rig.vm.sendQuickReply("Fixture ordinary send before worker recovery") }
        await rig.sender.normalSendArrived.wait()
        await rig.attacher.setInstanceID("fake-instance-2")
        let root = RebirthRig.edit(RebirthRig.root, "workerInstanceId", .string("fake-instance-2"))
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot(root: root))
        try await waitUntil { rig.vm.connectionState == .attached }
        #expect(rig.vm.stageRebirth() == nil)
        let wire = try #require(await rig.sender.lastNormalWireMessage)
        let echo = userPromptFixture(wire, timestamp: try await nextWireMillisecond())
        if echoBeforeAck {
            try await rig.push("message_end", details: ["message": echo])
            rig.vm.applyRosterSnapshot(RebirthRig.snapshot(root: root))
            #expect(rig.vm.stageRebirth() == nil) // The local RPC is still open.
        }
        await rig.sender.releaseNormalSend.open()
        await send.value
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot(root: root))
        if !echoBeforeAck {
            #expect(rig.vm.stageRebirth() == nil)
            try await rig.push("message_end", details: ["message": echo])
            rig.vm.applyRosterSnapshot(RebirthRig.snapshot(root: root))
        }
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test func successorHistoryCannotReusePredecessorEchoForAnotherSend() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        await rig.sender.releaseNormalSend.open()
        await rig.vm.sendQuickReply("Fixture identical recovery prompt")
        await rig.sender.holdNextNormalSend()
        let send = Task { await rig.vm.sendQuickReply("Fixture identical recovery prompt") }
        await rig.sender.nextSendArrived.wait()
        let wire = try #require(await rig.sender.lastNormalWireMessage)
        let stamp = try await nextWireMillisecond()
        let oldEcho = userPromptFixture(wire, timestamp: stamp)
        try await rig.push("message_end", details: ["message": oldEcho], cursorGeneration: "fixture-predecessor")
        await rig.attacher.setInstanceID("fake-instance-2")
        await rig.attacher.setSnapshotMessages([oldEcho])
        let successor = RebirthRig.edit(RebirthRig.root, "workerInstanceId", .string("fake-instance-2"))
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot(root: successor))
        try await waitUntil { rig.vm.connectionState == .attached }
        await rig.sender.releaseNextSend.open()
        await send.value
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot(root: successor))
        #expect(rig.vm.stageRebirth() == nil) // The old persisted echo was already spent.
        let newEcho = userPromptFixture(wire, timestamp: try await nextWireMillisecond(after: stamp))
        try await rig.push("message_end", details: ["message": newEcho], cursorGeneration: "fixture-successor")
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot(root: successor))
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test func compactingHintClearsOnlyWithLaterStrictIdleWithoutEndFrame() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        let older = RebirthRig.snapshot()
        rig.vm.applyRosterSnapshot(older)
        try await rig.waitForAttachment()
        try await rig.push("compaction_start")
        rig.vm.applyRosterSnapshot(older)
        #expect(rig.vm.stageRebirth() == nil)
        let compacting = RebirthRig.edit(RebirthRig.root, "isCompacting", .bool(true))
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot(root: compacting))
        #expect(rig.vm.stageRebirth() == nil)
        // An external abort can suppress compaction_end; the later list is proof.
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test func pendingPromptSurvivesCloseWhileRPCCouldStillArrive() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        let send = Task { await rig.vm.sendQuickReply("Fixture prompt while worker closes") }
        await rig.sender.normalSendArrived.wait()
        await rig.attacher.setInstanceID("fake-instance-2")
        let successor = RebirthRig.edit(RebirthRig.root, "workerInstanceId", .string("fake-instance-2"))
        await rig.attacher.pushClosed(activeID: "live-alpha", reason: "killed")
        try await waitUntil { rig.vm.selectedEntry == nil }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot(root: successor))
        rig.vm.select("bot-alpha")
        try await waitUntil { rig.vm.connectionState == .attached }
        await rig.sender.releaseNormalSend.open()
        await send.value
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot(root: successor))
        #expect(rig.vm.stageRebirth() == nil)
        let wire = try #require(await rig.sender.lastNormalWireMessage)
        try await rig.push("message_end", details: ["message": userPromptFixture(wire, timestamp: try await nextWireMillisecond())])
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot(root: successor))
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test func stoppedWorkerReleasesUnknownLocalSideQuestion() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        await rig.vm.submitSideQuestion("Fixture BTW")
        await rig.sender.dropSideQuestionStream()
        try await waitUntil { rig.vm.sideQuestions.turns.last?.status == .error }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        #expect(rig.vm.stageRebirth() == nil)
        let successor = RebirthRig.edit(RebirthRig.root, "activeSessionId", .string("new-fixture-worker"))
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot(root: successor))
        try await waitUntil { rig.vm.connectionState == .attached && rig.vm.conversation.activeSessionId == "new-fixture-worker" }
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test(arguments: [false, true])
    func identicalSendsNeedDistinctEchoWitnesses(firstEchoWasLive: Bool) async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        let first = Task { await rig.vm.sendQuickReply("Identical fixture prompt") }
        await rig.sender.normalSendArrived.wait()
        await rig.sender.releaseNormalSend.open()
        await first.value
        await rig.vm.sendQuickReply("Identical fixture prompt")
        let wire = try #require(await rig.sender.lastNormalWireMessage)
        #expect(rig.vm.pendingMessages(for: "bot-alpha").count == 2)
        let stamp = try await nextWireMillisecond()
        let echo1 = userPromptFixture(wire, timestamp: stamp)
        if firstEchoWasLive {
            try await rig.push("message_end", details: ["message": echo1])
            rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
            #expect(rig.vm.stageRebirth() == nil)
        }
        await rig.attacher.setSnapshotMessages([echo1])
        for _ in 0..<2 {
            rig.vm.setVisibleList(.sessions)
            rig.vm.setVisibleList(.bots)
            try await waitUntil { rig.vm.connectionState == .attached }
            #expect(rig.vm.stageRebirth() == nil)
        }
        try await rig.push("message_end", details: ["message": echo1])
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        #expect(rig.vm.stageRebirth() == nil) // Live repeat cannot reuse the history witness.
        let echo2 = userPromptFixture(wire, timestamp: try await nextWireMillisecond(after: stamp))
        try await rig.push("message_end", details: ["message": echo2])
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func pairedEndAfterReattachIsNotASecondWitness(historyHasEcho: Bool) async throws {
        let dispatch = Date(timeIntervalSince1970: 1_750_000_000)
        let rig = try RebirthRig(now: { dispatch })
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await requireAttached(rig.vm)
        let send = Task { await rig.vm.sendQuickReply("Identical fixture prompt") }
        await rig.sender.normalSendArrived.wait()
        await rig.sender.releaseNormalSend.open()
        await send.value
        await rig.vm.sendQuickReply("Identical fixture prompt")
        let wire = try #require(await rig.sender.lastNormalWireMessage)
        let stamp = Int64(dispatch.timeIntervalSince1970 * 1_000)
        let echo = userPromptFixture(wire, timestamp: stamp)
        try await pushWitnessEvent(in: rig, "message_start", details: ["message": echo])
        if historyHasEcho { await rig.attacher.setSnapshotMessages([echo]) }
        rig.vm.retryAttach()
        try await requireAttached(rig.vm)
        try await pushWitnessEvent(in: rig, "message_end", details: ["message": echo])
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        #expect(rig.vm.selectedRebirthItem == nil)
        let second = userPromptFixture(wire, timestamp: stamp + 1)
        try await pushWitnessEvent(in: rig, "message_end", details: ["message": second])
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    enum QueueObservation: CaseIterable, Sendable { case removed, stillQueued, malformed, wrongWorker }

    @Test(arguments: QueueObservation.allCases)
    func ackedPromptOmittedFromQueueNeedsLaterIdleProof(_ observation: QueueObservation) async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        try await rig.push("agent_start")
        let send = Task { await rig.vm.sendQuickReply("Fixture queued then removed", mode: .followUp) }
        await rig.sender.normalSendArrived.wait()
        await rig.sender.releaseNormalSend.open()
        await send.value
        let wire = try #require(await rig.sender.lastNormalWireMessage)
        let olderIdle = RebirthRig.snapshot()
        let removed: [String: JSONValue] = ["queuedCount": .int(0), "steering": .array([]), "followUps": .array([])]
        let queued: [String: JSONValue] = ["queuedCount": .int(1), "steering": .array([]), "followUps": .array([.string(wire)])]
        try await rig.push("session_action_update", details: ["actions": .object(queued)])
        switch observation {
        case .removed:
            try await rig.push("session_action_update", details: ["actions": .object(removed)])
        case .stillQueued:
            break
        case .malformed:
            try await rig.push("session_action_update", details: ["actions": .object(["queuedCount": .int(0)])])
        case .wrongWorker:
            try await rig.push("session_action_update", details: ["actions": .object(removed)], activeID: "other-worker")
        }
        #expect(rig.vm.stageRebirth() == nil)
        rig.vm.applyRosterSnapshot(olderIdle)
        #expect(rig.vm.stageRebirth() == nil)
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        #expect(rig.vm.selectedRebirthItem == (observation == .removed ? .available(name: "bot-alpha") : nil))
        #expect(await rig.sender.dispatchCount == 0)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func sameMillisecondBatchedEchoesNeedIdleHistoryProof(fromHistory: Bool) async throws {
        let dispatch = Date(timeIntervalSince1970: 1_750_000_000)
        let rig = try RebirthRig(now: { dispatch })
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await requireAttached(rig.vm)
        let send = Task { await rig.vm.sendQuickReply("Identical fixture prompt") }
        await rig.sender.normalSendArrived.wait()
        await rig.sender.releaseNormalSend.open()
        await send.value
        await rig.vm.sendQuickReply("Identical fixture prompt")
        let wire = try #require(await rig.sender.lastNormalWireMessage)
        let echo = userPromptFixture(wire, timestamp: Int64(dispatch.timeIntervalSince1970 * 1_000))
        if fromHistory {
            await rig.attacher.setSnapshotMessages([echo, echo])
            rig.vm.setVisibleList(.sessions)
            rig.vm.setVisibleList(.bots)
            try await requireAttached(rig.vm)
            #expect(rig.vm.stageRebirth() == nil)
        } else {
            try await pushWitnessEvent(in: rig, "message_start", details: ["message": echo])
            try await pushWitnessEvent(in: rig, "message_end", details: ["message": echo])
            rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
            #expect(rig.vm.stageRebirth() == nil)
            try await pushWitnessEvent(in: rig, "message_start", details: ["message": echo])
            try await pushWitnessEvent(in: rig, "message_end", details: ["message": echo])
            rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
            #expect(rig.vm.stageRebirth() == nil) // Same content and millisecond: one witness.
            await rig.attacher.setSnapshotMessages([echo, echo])
            rig.vm.retryAttach()
            try await requireAttached(rig.vm)
        }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test func livePromptEchoAcceptsDispatchMillisecondButNotAnOlderMillisecond() async throws {
        let dispatch = Date(timeIntervalSince1970: 1_750_000_000.000_7)
        let millisecond = Int64(dispatch.timeIntervalSince1970 * 1_000)
        let rig = try RebirthRig(now: { dispatch })
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        let send = Task { await rig.vm.sendQuickReply("Fixture same-millisecond prompt") }
        await rig.sender.normalSendArrived.wait()
        await rig.sender.releaseNormalSend.open()
        await send.value
        let wire = try #require(await rig.sender.lastNormalWireMessage)
        try await rig.push("message_end", details: ["message": userPromptFixture(wire, timestamp: millisecond - 1)])
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        #expect(rig.vm.stageRebirth() == nil)
        try await rig.push("message_end", details: ["message": userPromptFixture(wire, timestamp: millisecond)])
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test func selectedWorkerRestartIgnoresStaleOrdinaryBubbleWithoutRewritingIt() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        let send = Task { await rig.vm.sendQuickReply("Fixture prompt held in user interface") }
        await rig.sender.normalSendArrived.wait()
        await rig.sender.releaseNormalSend.open()
        await send.value
        #expect(rig.vm.pendingMessages(for: "bot-alpha").count == 1)
        #expect(rig.vm.stageRebirth() == nil)
        let root = RebirthRig.edit(RebirthRig.root, "activeSessionId", .string("new-fixture-worker"))
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot(root: root))
        try await waitUntil { rig.vm.connectionState == .attached && rig.vm.conversation.activeSessionId == "new-fixture-worker" }
        #expect(rig.vm.selectedKey == "bot-alpha")
        #expect(rig.vm.conversation.items.isEmpty)
        #expect(rig.vm.pendingMessages(for: "bot-alpha").count == 1)
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
        #expect(await rig.sender.dispatchCount == 0)
    }

    enum PendingResolution: CaseIterable, Sendable { case snapshotEcho, stopped, restarted }

    @Test(.timeLimit(.minutes(1)), arguments: PendingResolution.allCases)
    func ackedPromptEvidenceClearsOnlyOnVerifiedHistoryOrWorkerStop(_ resolution: PendingResolution) async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await waitUntil { rig.vm.connectionState == .attached }
        let olderIdle = RebirthRig.snapshot()
        let send = Task { await rig.vm.sendQuickReply("Fixture prompt before detach") }
        await rig.sender.normalSendArrived.wait()
        await rig.sender.releaseNormalSend.open()
        await send.value
        let wire = try #require(await rig.sender.lastNormalWireMessage)
        let historical = JSONValue.object([
            "role": .string("user"), "content": .string(wire), "timestamp": .double(1_700_000_000_000),
        ])
        let delivered = JSONValue.object([
            "role": .string("user"), "content": .string(wire), "timestamp": .double(Date.now.timeIntervalSince1970 * 1_000),
        ])
        #expect(rig.vm.stageRebirth() == nil)
        rig.vm.setVisibleList(.sessions)
        rig.vm.applyRosterSnapshot(olderIdle)
        await rig.attacher.setSnapshotMessages([historical])
        rig.vm.setVisibleList(.bots)
        try await waitUntil { rig.vm.connectionState == .attached }
        #expect(rig.vm.stageRebirth() == nil)
        rig.vm.setVisibleList(.sessions)
        switch resolution {
        case .snapshotEcho:
            await rig.attacher.setSnapshotMessages([historical, delivered])
        case .stopped:
            var offline = RebirthRig.root.objectValue!
            offline.removeValue(forKey: "workerState")
            rig.vm.applyRosterSnapshot(RebirthRig.snapshot(root: .object(offline)))
            rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        case .restarted:
            let restarted = RebirthRig.edit(RebirthRig.root, "activeSessionId", .string("new-fixture-worker"))
            rig.vm.applyRosterSnapshot(RebirthRig.snapshot(root: restarted))
        }
        rig.vm.setVisibleList(.bots)
        try await waitUntil { rig.vm.connectionState == .attached }
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func savedPathOnlyOpenBlocksRebirthWhileIdentityIsUnknown(send: Bool) async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        await rig.sender.configureHeldWake()
        let saved = SidebarEntry(kind: .sessions, key: "fake-saved-alias", sessionId: "fake-saved-alias",
                                 hasDurableSessionId: false, isOnline: false, savedSessionPath: "/tmp/fake-alpha.jsonl")
        rig.vm.applyRosterSnapshot(RosterSnapshot(bots: [], sessions: [saved], renames: [], fetchedAt: .now))
        rig.vm.setVisibleList(.sessions)
        rig.vm.select(saved.key)
        let operation = Task {
            if send { await rig.vm.sendQuickReply("Fixture ordinary send") }
            else { await rig.vm.wake(saved.key) }
        }
        await rig.sender.wakeArrived.wait()
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        rig.vm.setVisibleList(.bots)
        rig.vm.select("bot-alpha")
        try await waitUntil { rig.vm.connectionState == .attached }
        #expect(!rig.vm.isWaking("bot-alpha"))
        #expect(rig.vm.stageRebirth() == nil)
        await rig.sender.releaseWake.open()
        await operation.value
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    enum SavedPathVoiceWork: CaseIterable, Sendable { case recording, clipSTT, spokenSTT }

    @Test(.timeLimit(.minutes(1)), arguments: SavedPathVoiceWork.allCases)
    func savedPathVoiceWithUnknownIdentityRemainsBusyAfterWake(_ work: SavedPathVoiceWork) async throws {
        let transcriber = HeldRebirthTranscriber()
        let rig = try RebirthRig(voiceTranscriber: transcriber)
        defer { rig.close() }
        await rig.sender.configureHeldWake()
        let saved = SidebarEntry(kind: .sessions, key: "fake-saved-alias", sessionId: "fake-saved-alias",
                                 hasDurableSessionId: false, isOnline: false, savedSessionPath: "/tmp/fake-alpha.jsonl")
        rig.vm.applyRosterSnapshot(RosterSnapshot(bots: [], sessions: [saved], renames: [], fetchedAt: .now))
        rig.vm.setVisibleList(.sessions)
        rig.vm.select(saved.key)
        if work == .spokenSTT { rig.vm.toggleSideQuestionMode() }
        rig.vm.startVoiceRecording(for: saved)
        await rig.sender.wakeArrived.wait()
        if work != .recording {
            await rig.vm.stopAndSendVoiceRecording()
            await transcriber.entered.wait()
        }
        await rig.sender.releaseWake.open()
        try await waitUntil { !rig.vm.isWaking(saved.key) }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        rig.vm.setVisibleList(.bots)
        rig.vm.select("bot-alpha")
        try await waitUntil { rig.vm.connectionState == .attached }
        #expect(rig.vm.stageRebirth() == nil)
        if work == .recording { rig.vm.cancelVoiceRecording() }
        else {
            await transcriber.release.open()
            await rig.vm.awaitPendingVoiceTranscriptions()
        }
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test func standaloneWakeBlocksRebirthAcrossConversionOfTheSameSession() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        await rig.sender.configureHeldWake()
        let saved = SidebarEntry(kind: .sessions, key: "fixture-alpha", sessionId: "fixture-alpha", isOnline: false,
                                 savedSessionPath: "/tmp/fake-alpha.jsonl")
        rig.vm.applyRosterSnapshot(RosterSnapshot(bots: [], sessions: [saved], renames: [], fetchedAt: .now))
        rig.vm.setVisibleList(.sessions)
        rig.vm.select(saved.key)
        let wake = Task { await rig.vm.wake(saved.key) }
        await rig.sender.wakeArrived.wait()
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        rig.vm.setVisibleList(.bots)
        rig.vm.select("bot-alpha")
        try await waitUntil { rig.vm.connectionState == .attached }
        #expect(!rig.vm.isWaking("bot-alpha")) // A different row, same durable session.
        #expect(rig.vm.stageRebirth() == nil)
        await rig.sender.releaseWake.open()
        await wake.value
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test(arguments: [true, false])
    func archiveHeldInKillBlocksRebirthAfterSessionBecomesBot(hasDurableID: Bool) async throws {
        let root = RebirthRig.root
        let lister = ArchiveRebirthLister(root: hasDurableID ? root : RebirthRig.edit(root, "sessionId", .null))
        let killer = HeldRebirthKiller()
        let rig = try RebirthRig(killer: killer, lister: lister)
        defer { rig.close() }
        let fleetURL = FleetFile(agentDirectory: rig.folder).url
        try RebirthWireFixture.writeRoster(rows: [], to: fleetURL)
        let vm = rig.vm
        vm.setVisibleList(.sessions)
        await vm.refreshNow()
        let row = try #require(vm.selectedEntry)
        #expect(row.kind == .sessions)
        #expect(row.durableSessionId == (hasDurableID ? "fixture-alpha" : nil))
        #expect(row.activeSessionId == "live-alpha")

        let archive = Task { await vm.archiveSession(row.key) }
        defer { Task { await killer.release.open() } }
        await killer.arrived.wait()
        #expect(await killer.activeIDs == ["live-alpha"])
        #expect(vm.state.archivedSessionKeys.isEmpty)

        // An external roster writer registers the very same worker as a bot.
        try RebirthWireFixture.writeRoster(rows: [RebirthRig.fleetRow], to: fleetURL)
        await lister.setRoot(root)
        await vm.refreshNow()
        vm.setVisibleList(.bots)
        vm.select("bot-alpha")
        try await waitUntil { vm.connectionState == .attached }
        #expect(vm.selectedEntry?.durableSessionId == "fixture-alpha")
        #expect(vm.selectedEntry?.activeSessionId == "live-alpha")
        #expect(vm.selectedRebirthItem == nil)
        #expect(vm.stageRebirth() == nil)

        if hasDurableID {
            // The old live ID must not be the only guard for a known durable session.
            await lister.setRoot(RebirthRig.edit(root, "activeSessionId", .string("live-reconnected")))
            await vm.refreshNow()
            try await waitUntil { vm.connectionState == .attached }
            #expect(vm.selectedEntry?.activeSessionId == "live-reconnected")
            #expect(vm.selectedRebirthItem == nil)
        }

        await killer.release.open()
        await archive.value
        #expect(vm.selectedRebirthItem == .available(name: "bot-alpha"))
        #expect(await killer.activeIDs == ["live-alpha"])
        #expect(await rig.sender.preflightCallCount == 0)
        #expect(await rig.sender.openCount == 0)
        let state = StateStore(url: rig.folder.appendingPathComponent("state.json")).load()
        #expect(state.archivedSessionKeys == [row.key])
    }

    @Test func knownUnstartedSideQuestionReleasesButGenericErrorDoesNot() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await rig.waitForAttachment()
        await rig.sender.configureSideStartFailure(SideQuestionNotStarted(underlying: DaemonClient.ClientError.connectionClosed))
        await rig.vm.submitSideQuestion("Fixture known failure")
        let confirmation = try #require(rig.vm.stageRebirth())
        rig.vm.cancelRebirth(confirmation)
        await rig.sender.configureSideStartFailure(DaemonClient.ClientError.connectionClosed)
        await rig.vm.submitSideQuestion("Fixture ambiguous failure")
        #expect(rig.vm.stageRebirth() == nil)
    }

    @Test func renamedWorkerAfterFinalListBlocksBeforeFleetPublication() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await rig.waitForAttachment()
        let confirmation = try #require(rig.vm.stageRebirth())
        let request = try #require(rig.vm.confirmRebirth(confirmation))
        await rig.sender.arrived.wait()
        let renamed = RebirthRig.edit(RebirthRig.root, "sessionName", .string("bot-alpha-old-20300101"))
        await rig.sender.configure(evidence: RebirthEvidence(fleetRows: [RebirthRig.fleetRow], daemonRows: [renamed]))
        await rig.sender.admit.open()
        await rig.sender.reply.open()
        await request.value
        #expect(await rig.sender.dispatchCount == 0)
        #expect(rig.vm.selectedRebirthNotice == .notSent(.admissionDenied))
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test(arguments: [RebirthDeliveryOutcome.preHandshake, .preAdmission, .daemonRefusal, .postDispatchUnknown, .accepted])
    func rebirthDistinguishesRejectedFromUnknownDelivery(outcome: RebirthDeliveryOutcome) async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await rig.waitForAttachment()
        await rig.sender.configure(outcome: outcome)
        let confirmation = try #require(rig.vm.stageRebirth())
        let request = try #require(rig.vm.confirmRebirth(confirmation))
        await rig.sender.admit.open()
        await rig.sender.reply.open()
        await request.value

        switch outcome {
        case .preHandshake, .preAdmission, .daemonRefusal:
            let reason: RebirthNotice.Refusal = switch outcome {
            case .preHandshake: .connectionFailed
            case .daemonRefusal: .daemonRefused
            default: .admissionDenied
            }
            #expect(rig.vm.selectedRebirthNotice == .notSent(reason))
            #expect(rig.vm.stageRebirth() != nil)
        case .postDispatchUnknown:
            guard case .deliveryUnknown = rig.vm.selectedRebirthItem else { Issue.record("Expected unknown delivery"); return }
            #expect(rig.vm.stageRebirth() == nil)
        case .accepted:
            guard case .requested = rig.vm.selectedRebirthItem else { Issue.record("Expected accepted request"); return }
            #expect(rig.vm.stageRebirth() == nil)
        }
        #expect(rig.vm.sendError(for: "bot-alpha") == nil)
        #expect(await rig.sender.openCount == 0)
    }

    @Test(arguments: [RebirthDeliveryOutcome.accepted, .postDispatchUnknown])
    func dismissalReleasesOnlyTheCurrentIdleRequest(outcome: RebirthDeliveryOutcome) async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await rig.waitForAttachment()
        await rig.sender.configure(outcome: outcome)
        await rig.sender.admit.open()
        await rig.sender.reply.open()
        let first = try #require(rig.vm.stageRebirth())
        let initialRequest = try #require(rig.vm.confirmRebirth(first))
        await initialRequest.value
        let dismissal: RebirthDismissal
        switch rig.vm.selectedRebirthItem {
        case let .requested(.some(action)), let .deliveryUnknown(.some(action)): dismissal = action
        default: Issue.record("Expected a dismissible rebirth request"); return
        }
        #expect(rig.vm.stageRebirth() == nil)
        rig.vm.requestRetireBot("bot-alpha")
        #expect(rig.vm.pendingRetireBot == nil)
        #expect(rig.vm.lifecycleError?.contains("Dismiss the request when the bot is idle") == true)

        try await rig.push("agent_start")
        #expect(rig.vm.selectedRebirthItem == (outcome == .accepted ? .requested(dismissal: nil) : .deliveryUnknown(dismissal: nil)))
        rig.vm.dismissRebirthRequest(dismissal) // The button may have been enabled before the live frame.
        #expect(rig.vm.stageRebirth() == nil)
        try await rig.push("agent_end")
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot()) // Same durable ID, no roster replacement.
        #expect(rig.vm.selectedRebirthItem == (outcome == .accepted
            ? .requested(dismissal: dismissal) : .deliveryUnknown(dismissal: dismissal)))
        rig.vm.dismissRebirthRequest(dismissal)
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
        #expect(await rig.sender.dispatchCount == 1) // Dismiss did not send a prompt.
        rig.vm.requestRetireBot("bot-alpha")
        #expect(rig.vm.pendingRetireBot?.sessionId == rig.vm.selectedEntry?.sessionId)
        rig.vm.cancelRetireBot()
        let second = try #require(rig.vm.stageRebirth())
        let secondRequest = try #require(rig.vm.confirmRebirth(second))
        await secondRequest.value
        rig.vm.dismissRebirthRequest(dismissal) // Cannot release the newer request.
        #expect(rig.vm.stageRebirth() == nil)
        #expect(await rig.sender.dispatchCount == 2)
    }

    @Test func rebirthGuardSurvivesUntilAuthoritativeRosterReplacementWithoutDismissal() async throws {
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await rig.waitForAttachment()
        rig.vm.pin("bot-alpha")
        rig.vm.setDraft("Keep this draft", for: "bot-alpha")
        rig.vm.setSideQuestionPanelDraft("Original side draft")
        let confirmation = try #require(rig.vm.stageRebirth())
        let request = try #require(rig.vm.confirmRebirth(confirmation))
        await rig.sender.admit.open()
        await rig.sender.dispatched.wait()
        try await rig.push("agent_start")
        try await rig.push("agent_end")
        rig.vm.applyRosterSnapshot(.init(bots: RebirthRig.snapshot().bots, renames: [], fetchedAt: .now, failure: .daemonUnreachable("fixture")))
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        #expect(rig.vm.stageRebirth() == nil)
        // Authoritative rename with the same durable identity does not release it.
        await rig.attacher.setSnapshotName("bot-renamed")
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot(name: "bot-renamed", renames: [.init(from: "bot-alpha", to: "bot-renamed")]))
        try await rig.waitForAttachment()
        #expect(rig.vm.selectedRebirthItem == .requesting)
        await rig.attacher.setSnapshotName("bot-alpha")
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot(name: "bot-alpha", renames: [.init(from: "bot-renamed", to: "bot-alpha")]))
        try await rig.waitForAttachment()
        // Read and hold the old attachment's context response.
        let stats = try await rig.holdOldStats()
        let replacement = RebirthRig.edit(RebirthRig.edit(RebirthRig.root, "sessionId", .string("fixture-new")),
            "activeSessionId", .string("live-new"))
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot(root: replacement))
        #expect(rig.vm.contextStats == nil)
        try await rig.waitForAttachment()
        await rig.vm.loadContextStats()
        #expect(rig.vm.contextStats == RebirthRig.newStats)
        await rig.status.releaseOldStats.open()
        await stats.value
        #expect(rig.vm.contextStats == RebirthRig.newStats)
        #expect(rig.vm.selectedEntry?.sessionId == "fixture-new")
        #expect(rig.vm.selectedKey == "bot-alpha")
        #expect(rig.vm.isPinned("bot-alpha"))
        #expect(rig.vm.draft(for: "bot-alpha") == "Keep this draft")
        #expect(rig.vm.sideQuestions.panelDraft.isEmpty)
        #expect(rig.vm.pendingMessages(for: "bot-alpha").isEmpty)
        #expect(!rig.vm.isSending("bot-alpha"))
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
        let next = try #require(rig.vm.stageRebirth())
        await rig.sender.configure(outcome: .postDispatchUnknown)
        await rig.sender.reply.open()
        await request.value
        #expect(rig.vm.sendError(for: "bot-alpha") == nil)
        #expect(rig.vm.contextStats == RebirthRig.newStats)
        rig.vm.cancelRebirth(next)
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
    }

    @Test func rebirthResolvesOnARosterReplacementWithLineage() async throws {
        // #536: every root created by another session (`rlm.create_session`)
        // carries `parentSessionPath` lineage, so a rebirth replacement
        // normally has it. The replacement must still resolve to `.available`.
        let rig = try RebirthRig()
        defer { rig.close() }
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot())
        try await rig.waitForAttachment()
        let confirmation = try #require(rig.vm.stageRebirth())
        let request = try #require(rig.vm.confirmRebirth(confirmation))
        await rig.sender.admit.open()
        await rig.sender.dispatched.wait()
        try await rig.push("agent_start")
        try await rig.push("agent_end")
        let replacement = RebirthRig.edit(RebirthRig.edit(RebirthRig.edit(RebirthRig.root,
            "sessionId", .string("fixture-new")), "activeSessionId", .string("live-new")),
            "parentSessionPath", .string("/tmp/fake-predecessor-alpha.jsonl"))
        rig.vm.applyRosterSnapshot(RebirthRig.snapshot(root: replacement))
        try await rig.waitForAttachment()
        #expect(rig.vm.selectedEntry?.sessionId == "fixture-new")
        #expect(rig.vm.selectedRebirthItem == .available(name: "bot-alpha"))
        await rig.sender.reply.open()
        await request.value
        #expect(rig.vm.sendError(for: "bot-alpha") == nil)
    }

    @Test func rebirthConfirmUsesOneUserPromptAndNeverMutatesLifecycle() async throws {
        let root = try RebirthRig.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let unrelatedDraft = DemoSession(activeSessionId: "fake-live-draft", sessionId: "fake-saved-draft",
            sessionName: "Unrelated loaded draft", lifecycle: "draft", online: true, status: SessionStatus())
        let demo = try DemoEnvironment(agentDirectory: root, sessions: DemoFixtures.defaultSessions() + [unrelatedDraft],
            resetFleetFile: true, enablePeriodicDemoEvents: false, includeRebirthFixture: true)
        let vm = demo.makeViewModel()
        defer { vm.stop(); demo.server.stop() }
        await vm.refreshNow()
        vm.select("bot-delta")
        try await waitUntil { vm.connectionState == .attached }
        let roster = FleetFile(agentDirectory: root).url
        let before = try Data(contentsOf: roster)
        vm.setDraft("Keep draft", for: "bot-delta")
        let confirmation = try #require(vm.stageRebirth())
        let request = try #require(vm.confirmRebirth(confirmation))
        vm.cancelRebirth(confirmation)
        #expect(vm.confirmRebirth(confirmation) == nil)
        await request.value
        let sends = demo.server.recordedSends()
        let sent = try #require(sends.first)
        #expect(sends.count == 1)
        #expect(sent.activeSessionId == "fake-session-delta")
        #expect(sent.command == "prompt")
        #expect(sent.streamingBehavior == "followUp")
        #expect(sent.queueIfBusy == true)
        #expect(sent.message.hasPrefix("Use the installed FleetOS"))
        #expect(sent.message.contains("active FleetOS roster entry"))
        #expect(sent.message.contains("take no action and report why"))
        guard case .requested = vm.selectedRebirthItem else { Issue.record("Expected accepted request"); return }
        #expect(vm.draft(for: "bot-delta") == "Keep draft")
        #expect(try Data(contentsOf: roster) == before)
        #expect(demo.server.recordedCreates().isEmpty)
        #expect(demo.server.recordedNewSessionConfigs().isEmpty)
        #expect(demo.server.recordedKills().isEmpty)

        await vm.sendMessage(for: "bot-delta")
        #expect(demo.server.recordedSends().last?.streamingBehavior == "steer")
    }
}

private func userPromptFixture(_ wireText: String, timestamp: Int64) -> JSONValue {
    .object(["role": .string("user"), "timestamp": .int(timestamp),
             "content": .array([.object(["type": .string("text"), "text": .string(wireText)])])])
}

private func nextWireMillisecond(after stamp: Int64? = nil) async throws -> Int64 {
    func current() -> Int64 { Int64(Date.now.timeIntervalSince1970 * 1_000) }
    let previous = stamp ?? current()
    while current() <= previous { try await Task.sleep(for: .milliseconds(1)) }
    return current()
}

@Test(.timeLimit(.minutes(1)))
func waitUntilFailsLoudlyWhenThePredicateNeverBecomesTrue() async throws {
    // #500: a wait that can never succeed must fail at the wait itself — the
    // failure waitForAttachment and push now propagate — not continue against
    // a stale rig and misreport downstream.
    // #require records its issue before throwing, so catch manually: the
    // throw itself is the pass condition, not an expectation failure.
    var threw = false
    do { try await waitUntil(timeout: .milliseconds(200)) { false } } catch { threw = true }
    #expect(threw)
}

private struct WaitUntilTimedOut: Error, CustomStringConvertible {
    let timeout: Duration
    var description: String { "predicate did not become true within \(timeout)" }
}

@MainActor
private func waitUntil(
    timeout: Duration = .seconds(55),
    _ predicate: @MainActor () -> Bool
) async throws {
    // Stall guard, not a timing budget (#500): hosted scheduling starvation
    // expires short-bounded waiters together — PR #496's hosted run 52132102212
    // failed 7 tests in 4 suites at once, every one a 3-5 s wait expiring while
    // the same head passed 1230/1230 locally. 55 s absorbs that tier and stays
    // under this file's one-minute per-test limits.
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while !predicate() && clock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    guard predicate() else { throw WaitUntilTimedOut(timeout: timeout) }
}

@MainActor
func waitForAttachmentFixture(_ predicate: @MainActor () -> Bool) async throws {
    try await waitUntil(predicate)
}

// BTW has no conversation cursor. The MainActor cannot read the delivery
// count until the synchronous handler has returned (including ignored frames).
@MainActor
func deliverBTW(_ frames: [DaemonEventFrame], to event: (DaemonEventFrame) -> Void,
                through coalescer: DaemonFrameCoalescer) async throws {
    let expected = coalescer.framesDelivered + frames.count
    frames.forEach(event)
    try await waitForAttachmentFixture { coalescer.framesDelivered >= expected }
}

func sideQuestionFrame(_ status: String, runID: String, liveID: String,
                       durableID: String? = nil) -> DaemonEventFrame {
    var value: [String: JSONValue] = [
        "type": .string("side_question_event"), "activeSessionId": .string(liveID),
        "event": .object(["id": .string(runID), "status": .string(status),
                         "question": .string("Fixture question"), "answer": .string("")]),
    ]
    value["sessionId"] = durableID.map(JSONValue.string)
    return .init(type: "side_question_event", value: .object(value))
}

private actor RebirthLatch {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }

    /// Close the latch so the next wait actually waits (#331): a dance
    /// reuses `holdNextAttach`, and a latch left open by an earlier dance
    /// would let the held side run straight through.
    func reset() {
        opened = false
    }
}

private actor HeldRebirthSender: RebirthSessionSender {
    let admit = RebirthLatch()
    let arrived = RebirthLatch()
    let dispatched = RebirthLatch()
    let reply = RebirthLatch()
    private var evidence: RebirthEvidence
    private var outcome: RebirthDeliveryOutcome = .accepted
    let abortArrived = RebirthLatch()
    let releaseAbort = RebirthLatch()
    private var abortFails = false
    private var sideStartFailure: (any Error)?
    private var holdsSideStart = false
    private var bufferProgressBeforeStartResponse = false
    private(set) var lastSideQuestionPrevious: [SideQuestionPreviousTurn] = []
    private(set) var lastAbortLiveID: String?
    private(set) var lastAbortRunID: String?

    func bufferProgressBeforeSideStartResponse() { bufferProgressBeforeStartResponse = true }
    let sideStartArrived = RebirthLatch()
    let releaseSideStart = RebirthLatch()
    private var sideQuestion: (id: String, text: String, continuation: AsyncThrowingStream<SideQuestionTurn, Error>.Continuation)?
    private(set) var dispatchCount = 0
    private(set) var openCount = 0
    private(set) var lastNormalWireMessage: String?
    let normalSendArrived = RebirthLatch()
    let releaseNormalSend = RebirthLatch()
    let nextSendArrived = RebirthLatch()
    let releaseNextSend = RebirthLatch()
    private var holdsNextSend = false

    func holdNextNormalSend() { holdsNextSend = true }
    let wakeArrived = RebirthLatch()
    let releaseWake = RebirthLatch()
    private var holdsWake = false
    private(set) var preflightCallCount = 0

    init(evidence: RebirthEvidence) { self.evidence = evidence }

    func configure(evidence: RebirthEvidence? = nil, outcome: RebirthDeliveryOutcome? = nil) {
        if let evidence { self.evidence = evidence }
        if let outcome { self.outcome = outcome }
    }

    func sendRebirth(activeSessionId: String, message: String, fleetFile: FleetFile,
                     admit gate: RebirthAdmission) async -> RebirthDeliveryOutcome {
        preflightCallCount += 1
        await arrived.open()
        await admit.wait()
        guard outcome != .preAdmission, outcome != .preHandshake else { return outcome }
        let entered = await gate(evidence) { true }
        if !entered { return .preAdmission }
        dispatchCount += 1
        await dispatched.open()
        await reply.wait()
        return outcome
    }

    func configureSideAbortFailure(_ fail: Bool) { abortFails = fail }
    func configureSideStartFailure(_ error: any Error) { sideStartFailure = error }
    func holdSideQuestionStart() { holdsSideStart = true }

    func startSideQuestion(activeSessionId: String, sideQuestionId: String, question: String,
                           previousTurns: [SideQuestionPreviousTurn]) async throws -> AsyncThrowingStream<SideQuestionTurn, Error> {
        lastSideQuestionPrevious = previousTurns
        if holdsSideStart {
            await sideStartArrived.open()
            await releaseSideStart.wait()
        }
        if let sideStartFailure { throw sideStartFailure }
        let (stream, continuation) = AsyncThrowingStream<SideQuestionTurn, Error>.makeStream()
        if bufferProgressBeforeStartResponse {
            continuation.yield(SideQuestionTurn(id: sideQuestionId, question: question, answer: "Stale dedicated progress"))
            continuation.finish(throwing: DaemonClient.ClientError.connectionClosed)
        } else {
            sideQuestion = (sideQuestionId, question, continuation)
        }
        return stream
    }

    func abortSideQuestion(activeSessionId: String, sideQuestionId: String) async throws {
        lastAbortLiveID = activeSessionId
        lastAbortRunID = sideQuestionId
        await abortArrived.open()
        await releaseAbort.wait()
        if abortFails { throw DaemonClient.ClientError.daemonRefusal("abort_side_question", "Fixture refusal") }
    }

    func dropSideQuestionStream() {
        sideQuestion?.continuation.finish(throwing: DaemonClient.ClientError.connectionClosed)
        sideQuestion = nil
    }

    func emitSideQuestion(_ status: SideQuestionStatus, answer: String = "") {
        guard let run = sideQuestion else { return }
        run.continuation.yield(SideQuestionTurn(id: run.id, question: run.text, answer: answer, status: status))
        if status != .running { run.continuation.finish(); sideQuestion = nil }
    }

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        if message.hasPrefix("Use the installed FleetOS") {
            Issue.record("A Rebirth request must not fall back to an ordinary send")
            return
        }
        lastNormalWireMessage = message
        if holdsNextSend {
            holdsNextSend = false
            await nextSendArrived.open()
            await releaseNextSend.wait()
        } else {
            await normalSendArrived.open()
            await releaseNormalSend.wait()
        }
    }

    func configureHeldWake() { holdsWake = true }

    func openSavedSession(sessionPath: String) async throws -> String {
        openCount += 1
        if holdsWake {
            await wakeArrived.open()
            await releaseWake.wait()
        }
        throw DaemonClient.ClientError.connectionClosed
    }
}

private actor HeldRebirthKiller: SessionKiller {
    let arrived = RebirthLatch()
    let release = RebirthLatch()
    private(set) var activeIDs: [String] = []
    var calls: Int { activeIDs.count }
    func kill(activeSessionId: String) async throws {
        activeIDs.append(activeSessionId)
        await arrived.open()
        await release.wait()
    }
}

private final class RebirthAttachHandle: AttachedSessionHandle, @unchecked Sendable {
    let event: @Sendable (DaemonEventFrame) -> Void
    let disconnect: @Sendable () -> Void
    private let lock = NSLock()
    private var detaches = 0
    var detachCount: Int { lock.withLock { detaches } }

    init(event: @escaping @Sendable (DaemonEventFrame) -> Void,
         disconnect: @escaping @Sendable () -> Void) {
        self.event = event
        self.disconnect = disconnect
    }

    func startDeliveringEvents() {}
    func detach() async { recordDetach() }
    func detachBlocking(timeout: TimeInterval) { recordDetach() }
    private func recordDetach() { lock.withLock { detaches += 1 } }
}

private actor RebirthAttacher: SessionAttacher {
    let replayArrived = RebirthLatch()
    let releaseReplay = RebirthLatch()
    private(set) var handles: [RebirthAttachHandle] = []
    private var deliver: (@Sendable (DaemonEventFrame) -> Void)? { handles.last?.event }
    private var notifyDisconnect: (@Sendable () -> Void)? { handles.last?.disconnect }
    private var sequence: UInt64 = 0
    private var snapshotMessages: [JSONValue] = []
    private var snapshotName: String? = "bot-alpha"
    private var verifiesIdentity = true
    private var instanceID: String? = "fake-instance-1"
    private(set) var attachCount = 0
    private var holdsNextAttach = false
    let heldAttachArrived = RebirthLatch()
    let releaseHeldAttach = RebirthLatch()

    func holdNextAttach() async {
        // Each hold dance needs fresh latches (#331): the previous dance
        // left them open, and a sticky-open `releaseHeldAttach` would not
        // hold the next attach — it would race the cursor setup and could
        // commit a stale snapshot cursor. The flag arms only after the
        // resets so an attach arriving mid-reset cannot have its arrival
        // signal erased.
        await heldAttachArrived.reset()
        await releaseHeldAttach.reset()
        holdsNextAttach = true
    }
    private var preloadedWireSnapshot: AttachResult?
    private let initiallyBusy: Bool
    private let reconnectReplay: Bool
    private var snapshotCursorGeneration: String?
    private var snapshotCursorSequence: UInt64?

    init(initiallyBusy: Bool, reconnectReplay: Bool) {
        self.initiallyBusy = initiallyBusy
        self.reconnectReplay = reconnectReplay
    }

    func disconnect() { notifyDisconnect?() }
    func setSnapshotMessages(_ messages: [JSONValue]) { snapshotMessages = messages }
    func setSnapshotName(_ name: String?) { snapshotName = name }
    func setVerifiedIdentity(_ verified: Bool) { verifiesIdentity = verified }
    func setInstanceID(_ id: String?) { instanceID = id }
    func preload(_ result: AttachResult) { preloadedWireSnapshot = result }
    /// Explicit snapshot cursor for the generation-admission tests (#331).
    func setSnapshotCursor(generation: String?, sequence: UInt64?) {
        snapshotCursorGeneration = generation
        snapshotCursorSequence = sequence
    }

    func attach(activeSessionId: String, resumeCursor: ResumeCursor?,
                onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
                onDisconnect: @escaping @Sendable () -> Void) async throws -> AttachResult {
        attachCount += 1
        if holdsNextAttach {
            holdsNextAttach = false
            await heldAttachArrived.open()
            await releaseHeldAttach.wait()
        }
        let handle = RebirthAttachHandle(event: onEvent, disconnect: onDisconnect)
        handles.append(handle)
        if let result = preloadedWireSnapshot {
            preloadedWireSnapshot = nil
            return result
        }
        // #331: the root never sends a resume cursor, so the reconnect attach
        // is simply the second attach for the same live id.
        let isReconnect = reconnectReplay && attachCount >= 2
        if isReconnect {
            await replayArrived.open()
            await releaseReplay.wait()
        }
        let durableID = activeSessionId == "live-beta" ? "fixture-beta"
            : (activeSessionId == "live-new" && !reconnectReplay ? "fixture-new" : "fixture-alpha")
        let name = activeSessionId == "live-beta" ? "bot-beta" : snapshotName
        let header = realRebirthAttachHeader(activeID: activeSessionId, durableID: durableID,
                                             name: name, working: initiallyBusy, replayBusy: isReconnect,
            instanceID: activeSessionId == "live-beta" ? "fake-instance-beta" : instanceID)
        // The reconnect snapshot repeats the fixture history (an identical
        // transcript keeps the published revision) and reports work.
        let messages: [JSONValue] = reconnectReplay
            ? [.object(["role": .string("user"), "content": .string("Fixture history")])] : snapshotMessages
        var snapshot = DaemonSnapshot(activeSessionId: activeSessionId, sessionFile: nil,
            snapshot: header, messages: messages,
            lastEventSequence: snapshotCursorSequence ?? (reconnectReplay ? 1 : nil),
            lastEventGeneration: snapshotCursorGeneration, chunkCount: 0)
        snapshot.hasVerifiedAttachIdentity = verifiesIdentity
        return AttachResult(snapshot: snapshot, handle: handle)
    }

    func pushClosed(activeID: String, reason: String) {
        deliver?(DaemonEventFrame(type: "session_closed", value: .object([
            "type": .string("session_closed"), "activeSessionId": .string(activeID), "reason": .string(reason),
        ])))
    }

    func pushBinding(previousID: String, successorID: String) {
        deliver?(DaemonEventFrame(type: "session_binding", value: .object([
            "type": .string("session_binding"), "previousActiveSessionId": .string(previousID),
            "activeSessionId": .string(successorID), "sessionId": .string("fixture-alpha"),
            "sessionFile": .string("/tmp/fake-alpha.jsonl"),
        ])))
    }

    func pushSideQuestion(_ status: SideQuestionStatus, runID: String, activeID: String) {
        deliver?(DaemonEventFrame(type: "side_question_event", value: .object([
            "type": .string("side_question_event"), "activeSessionId": .string(activeID),
            "event": .object(["id": .string(runID), "status": .string(status.rawValue),
                              "question": .string("Fixture question"), "answer": .string("")]),
        ])))
    }

    func push(_ type: String, activeID: String, details: [String: JSONValue],
              cursorGeneration: String?, sequence: UInt64? = nil) -> UInt64 {
        let seq: UInt64
        if let sequence {
            seq = sequence
            self.sequence = max(self.sequence, sequence)
        } else {
            self.sequence += 1
            seq = self.sequence
        }
        var event = details
        event["type"] = .string(type)
        var meta: [String: JSONValue] = ["sequence": .int(Int64(seq))]
        if let cursorGeneration {
            meta["cursor"] = .object(["generation": .string(cursorGeneration), "sequence": .int(Int64(seq))])
        }
        deliver?(DaemonEventFrame(type: "session_event", value: .object([
            "type": .string("session_event"), "activeSessionId": .string(activeID),
            "event": .object(event), "meta": .object(meta),
        ])))
        return seq
    }
}

@MainActor
private struct RebirthVoiceRecorder: VoiceRecording {
    let file: URL
    func startRecording() throws -> URL {
        try Data([1]).write(to: file)
        return file
    }
    func stopRecording() throws -> URL { file }
    func cancelRecording() { try? FileManager.default.removeItem(at: file) }
}

@MainActor
private final class HeldRebirthTranscriber: VoiceTranscribing {
    let entered = RebirthLatch()
    let release = RebirthLatch()
    private let hold: Bool
    init(hold: Bool = true) { self.hold = hold }
    func transcribe(audioURL: URL, config: VoiceInputConfig) async throws -> String {
        await entered.open()
        if !hold { return "Fixture voice transcript" }
        await release.wait()
        try Task.checkCancellation()
        throw VoiceInputError.transcriptionFailed("Fixture transcription failure")
    }
}

private struct EmptyRebirthLister: SessionLister {
    func listSessions() async throws -> [DaemonSessionInfo] { [] }
}

private actor ArchiveRebirthLister: RawSessionLister {
    private var root: JSONValue

    init(root: JSONValue) { self.root = root }
    func setRoot(_ root: JSONValue) { self.root = root }

    func listSessions() async throws -> [DaemonSessionInfo] {
        [DaemonSessionInfo(value: root)!]
    }

    func listSessionRows() async throws -> (rows: [DaemonSessionInfo], raw: [JSONValue]?) {
        ([DaemonSessionInfo(value: root)!], [root])
    }
}

private actor RebirthStatusFixture: SessionStatusController {
    let oldStatsArrived = RebirthLatch()
    let releaseOldStats = RebirthLatch()
    private var hold = false
    func holdOldStats() { hold = true }
    func contextStats(activeSessionId: String) async throws -> ContextStats? {
        if activeSessionId == "live-new" { return RebirthRig.newStats }
        if hold {
            await oldStatsArrived.open()
            await releaseOldStats.wait()
        }
        return ContextStats(contextTokens: 99, contextWindow: 100)
    }
    func availableModels(activeSessionId: String) async throws -> [AvailableModel] { [] }
    func setModel(activeSessionId: String, provider: String, modelId: String) async throws -> AvailableModel {
        throw DaemonClient.ClientError.connectionClosed
    }
    func setThinkingLevel(activeSessionId: String, level: String) async throws {}
    func heartbeats(activeSessionId: String) async throws -> [HeartbeatJob] { [] }
    func subagents(activeSessionId: String) async throws -> [SubagentChild] { [] }
}

@MainActor
private final class RebirthRig {
    let vm: FleetViewModel
    let sender: HeldRebirthSender
    let attacher: RebirthAttacher
    let status: RebirthStatusFixture
    let folder: URL
    nonisolated static let newStats = ContextStats(contextTokens: 7, contextWindow: 100)
    static let root: JSONValue = .object([
        "sessionId": .string("fixture-alpha"), "activeSessionId": .string("live-alpha"),
        "sessionName": .string("bot-alpha"), "workerState": .string("ready"), "rlmDepth": .int(0),
        "workerInstanceId": .string("fake-instance-1"),
        "sessionFile": .string("/tmp/fake-alpha.jsonl"), "activity": .string("idle"), "lifecycle": .string("live"),
        "isSessionActive": .bool(false), "isStreaming": .bool(false), "isRunningTools": .bool(false), "isBashRunning": .bool(false),
        "isCompacting": .bool(false), "isQuotaParked": .bool(false), "hasRunningSubagents": .bool(false),
        "sessionActions": .object(["queuedCount": .int(0), "steering": .array([]), "followUps": .array([])]),
    ])

    nonisolated static let fleetRow: JSONValue = .object([
        "name": .string("bot-alpha"), "status": .string("active"), "sessionId": .string("fixture-alpha"),
    ])

    init(fixtureEnabled: Bool = true, attachBusy: Bool = false,
         reconnectReplay: Bool = false, wireSender: DaemonSessionSender? = nil,
         voiceTranscriber: (any VoiceTranscribing)? = nil,
         killer: (any SessionKiller)? = nil, lister: any SessionLister = EmptyRebirthLister(),
         now: @escaping @Sendable () -> Date = { .now }) throws {
        folder = try Self.directory()
        sender = HeldRebirthSender(evidence: Self.evidence())
        attacher = RebirthAttacher(initiallyBusy: attachBusy, reconnectReplay: reconnectReplay)
        status = RebirthStatusFixture()
        let store = StateStore(url: folder.appendingPathComponent("state.json"))
        if voiceTranscriber != nil {
            var state = AppState()
            state.voiceInput = VoiceInputConfig(endpointURL: "https://example.invalid", model: "fake-stt")
            try store.save(state)
        }
        let fleetFile = FleetFile(agentDirectory: folder)
        if killer != nil {
            try FileManager.default.createDirectory(at: fleetFile.url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try RebirthWireFixture.writeRoster(rows: [Self.fleetRow], to: fleetFile.url)
        }
        vm = FleetViewModel(store: store,
            rosterService: RosterService(fleetFile: fleetFile, lister: lister),
            attacher: attacher,
            sender: wireSender.map { $0 as any RebirthSessionSender } ?? sender,
            voiceRecorder: RebirthVoiceRecorder(file: folder.appendingPathComponent("fake-recording.wav")),
            voiceTranscriber: voiceTranscriber ?? OpenAIVoiceTranscriber(), statusController: status,
            fleetStore: killer == nil ? nil : FleetStore(url: fleetFile.url), killer: killer,
            isDemoMode: fixtureEnabled, reconnectDelay: 0, now: now)
        if fixtureEnabled { vm.enableRebirth() }
    }

    static func withWireSnapshot(from daemon: RebirthWireFixture) async throws -> RebirthRig {
        // Wait on the real wire RPC rather than a 3 s view-model predicate.
        // Handshake, response or snapshot failures surface as the original error.
        let transport = DaemonSessionAttacher(socketPath: daemon.socketPath)
        let result = try await transport.attach(activeSessionId: "live-alpha", resumeCursor: nil,
                                                onEvent: { _ in }, onDisconnect: {})
        let rig = try RebirthRig()
        await rig.attacher.preload(result)
        let settled = AsyncStream<Void>.makeStream()
        defer { settled.continuation.finish() }
        rig.vm.applyRosterSnapshot(snapshot())
        withObservationTracking {
            _ = rig.vm.connectionState
        } onChange: {
            settled.continuation.yield(())
        }
        if rig.vm.connectionState == .attaching {
            var iterator = settled.stream.makeAsyncIterator()
            _ = await iterator.next()
        }
        try #require(rig.vm.connectionState == .attached)
        return rig
    }

    static func directory() throws -> URL {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("pf-rebirth-\(UUID())")
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        return path
    }

    func close() {
        vm.stop()
        try? FileManager.default.removeItem(at: folder)
    }

    func waitForAttachment() async throws {
        try await waitUntil { vm.connectionState == .attached }
    }

    func push(_ type: String, details: [String: JSONValue] = [:], activeID: String? = nil,
              cursorGeneration: String? = nil) async throws {
        guard let id = activeID ?? vm.selectedEntry?.activeSessionId else { return }
        let sequence = await attacher.push(type, activeID: id, details: details, cursorGeneration: cursorGeneration)
        if activeID == nil { try await waitUntil { vm.conversation.lastEventSequence == sequence } }
        else { try await push("fixture_event_barrier") }
    }

    func pushSideQuestion(_ status: SideQuestionStatus, runID: String, activeID: String? = nil) async throws {
        guard let activeID = activeID ?? vm.selectedEntry?.activeSessionId else { return }
        await attacher.pushSideQuestion(status, runID: runID, activeID: activeID)
        try await push("fixture_event_barrier") // Same event coalescer, next cursor; no UI side effect.
    }

    func holdOldStats() async throws -> Task<Void, Never> {
        await status.holdOldStats()
        let task = Task { await vm.loadContextStats() }
        await status.oldStatsArrived.wait()
        return task
    }

    static func edit(_ row: JSONValue, _ field: String, _ value: JSONValue) -> JSONValue {
        var fields = row.objectValue ?? [:]
        fields[field] = value
        return .object(fields)
    }

    static func evidence(name: String = "bot-alpha", root: JSONValue = root) -> RebirthEvidence {
        RebirthEvidence(fleetRows: [.object(["name": .string(name), "status": .string("active"), "sessionId": root["sessionId"]!])],
            daemonRows: [edit(root, "sessionName", .string(name))])
    }

    static func unidentifiedAlpha(in roster: RosterSnapshot) -> RosterSnapshot {
        let alpha = SidebarEntry(kind: .bots, key: "bot-alpha", sessionId: "fixture-alpha",
                                 hasDurableSessionId: false, activeSessionId: "live-alpha", isOnline: true)
        return RosterSnapshot(bots: [alpha] + roster.bots.filter { $0.key != alpha.key },
                              rawSessions: roster.rawSessions, renames: [], fetchedAt: .now)
    }

    static func twoRoots(alpha: JSONValue = root) throws -> RosterSnapshot {
        let beta = edit(edit(edit(edit(root, "sessionId", .string("fixture-beta")),
            "activeSessionId", .string("live-beta")), "sessionFile", .string("/tmp/fake-beta.jsonl")),
            "workerInstanceId", .string("fake-instance-beta"))
        let a = snapshot(root: alpha)
        let b = snapshot(name: "bot-beta", root: beta)
        let ap = try #require(a.rebirthEvidence)
        let bp = try #require(b.rebirthEvidence)
        var roster = RosterSnapshot(bots: a.bots + b.bots, rawSessions: a.rawSessions + b.rawSessions,
                                    renames: [], fetchedAt: .now)
        roster.rebirthEvidence = RebirthEvidence(fleetRows: ap.fleetRows + bp.fleetRows,
                                                 daemonRows: ap.daemonRows + bp.daemonRows)
        roster.rebirthListStartedAt = .now
        return roster
    }

    static func snapshot(kind: SidebarListKind = .bots, name: String = "bot-alpha", root: JSONValue = root,
                         renames: [Rename] = [], otherRows: [JSONValue] = []) -> RosterSnapshot {
        let row = DaemonSessionInfo(value: edit(root, "sessionName", .string(name)))!
        let bot = SidebarEntry(kind: kind, key: name, displayName: name, sessionId: row.sessionId!,
                               activeSessionId: row.activeSessionId, isOnline: row.hasLiveWorker, isWorking: row.activity == "working",
                               status: row.status)
        var snapshot = RosterSnapshot(bots: [bot], rawSessions: [row], renames: renames, fetchedAt: .now)
        let proof = evidence(name: name, root: root)
        snapshot.rebirthEvidence = RebirthEvidence(fleetRows: proof.fleetRows, daemonRows: proof.daemonRows + otherRows)
        snapshot.rebirthListStartedAt = .now
        return snapshot
    }
}
