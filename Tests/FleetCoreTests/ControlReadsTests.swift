import Foundation
import Testing
@testable import FleetCore

@MainActor private final class FixtureControlFacts: ControlAppFacts {
    let controlBuildCommit: String? = String(repeating: "a", count: 40)
    let controlFrontmost = true
    let controlOpenDialog: String? = "rebirth"
}

@MainActor struct ControlReadsTests {
    @Test func readsCurrentSidebarAndBoundedRootWithoutChangingState() async throws {
        let dir = try ControlTestDirectory()
        defer { dir.remove() }
        var sessions = DemoFixtures.defaultSessions()
        let alpha = try #require(sessions.firstIndex { $0.activeSessionId == "fake-session-alpha" })
        let child = try #require(sessions.firstIndex { $0.activeSessionId == "fake-sub-research" })
        let draft = "DRAFT_ONLY_CANARY 🦊"
        let childText = "CHILD_ONLY_CANARY"
        let argText = "TOOL_ARGUMENT_ONLY_CANARY"
        let outputText = "TOOL_OUTPUT_ONLY_CANARY"
        sessions[child].messages.append(message(childText))
        sessions[alpha].messages = (0..<101).map { message("root-fixture-\($0)") } + [
            .object(["role": .string("assistant"), "content": .array([
                .object(["type": .string("toolCall"), "id": .string("control-test"),
                         "name": .string("bash"), "arguments": .object(["command": .string(argText)])])
            ])]),
            .object(["role": .string("toolResult"), "toolCallId": .string("control-test"), "toolName": .string("bash"),
                     "content": .string(outputText), "isError": .bool(false)]),
            message(String(repeating: "a", count: 4_000) + "LONG_TRUNCATED_CANARY")
        ]
        let demo = try DemoEnvironment(agentDirectory: dir.url, stateURL: dir.stateURL, sessions: sessions,
                                       resetFleetFile: true, enablePeriodicDemoEvents: false)
        defer { demo.stop() }
        let facts = FixtureControlFacts()
        let vm = demo.makeViewModel()
        defer { vm.stopBlocking() }
        let fleetFile = FleetFile(agentDirectory: dir.url).url
        let fixture = try String(contentsOf: fleetFile, encoding: .utf8)
            .replacingOccurrences(of: "\"labels\": [\"ops\"]", with: "\"labels\": [\"ops\", \"cron\"]")
            .replacingOccurrences(of: "\"previousNames\": [\"bot-gamma-old\"]", with: "\"labels\": [\"long-running\"], \"previousNames\": [\"bot-gamma-old\"]")
        try Data(fixture.utf8).write(to: fleetFile, options: .atomic)
        let roster = await vm.refreshNow()
        #expect(roster.failure == nil)
        let initiallySelected = try #require(vm.selectedEntry)
        // Safety witness for a fresh state: the existing VM is allowed to
        // attach to its initial selection. Don't use this startup path on a
        // real daemon for the manual rows gate.
        #expect(initiallySelected.isOnline)
        try await waitUntil { !demo.server.recordedAttachCursors().isEmpty }
        vm.setShownInBots(true, for: try #require(roster.sessions.first { $0.sessionId == "fake-session-research" }))
        vm.setVisibleList(.sessions)
        vm.togglePin("fake-session-research")
        try #require(vm.select(key: "bot-alpha", in: .bots))
        try await waitUntil { vm.transcriptSource == .live && vm.conversation.items.count > 100 }
        vm.setDraft(draft, for: "bot-alpha")
        let tree = try #require(vm.selectedSubagentTree)
        let node = try #require(tree.childNodes.first { $0.id == "fake-sub-research" })
        vm.selectSubagentNode(node.id)
        try await waitUntil { vm.childConversation.items.contains {
                if case .user(let msg) = $0 { return msg.text == childText }
                return false
            }
        }
        try #require(vm.isViewingSubagentChild)
        let beta = try #require(sessions.first { $0.activeSessionId == "fake-session-beta" })
        var updated = beta
        updated.lastActivityAt = beta.lastActivityAt.addingTimeInterval(60)
        demo.server.upsertSession(updated)
        await vm.refreshNow()
        let stateBytes = try Data(contentsOf: dir.stateURL)
        let attrsBefore = try FileManager.default.attributesOfItem(atPath: dir.stateURL.path)
        let beforeState = vm.state
        let selected = vm.selectedEntry?.listID
        let unread = vm.unreadByList
        let calls = demo.server.recordedAttachCursors()
        let readServer = ControlSocketServer(path: dir.path, reads: .init(viewModel: vm, app: facts))
        try await readServer.start()
        defer { readServer.stop() }
        let (status, _) = try await request(dir.path, "/v1/status")
        #expect(status["apiVersion"] as? Int == 1)
        #expect(status["mode"] as? String == "demo")
        #expect(status["buildCommit"] as? String == facts.controlBuildCommit)
        #expect(status["frontmost"] as? Bool == true)
        #expect(status["openDialog"] as? String == "rebirth")
        #expect((status["permission"] as? [String: Any])?["expiresAt"] is NSNull)
        #expect((status["selection"] as? [String: String])?["key"] == "bot-alpha")
        let (all, _) = try await request(dir.path, "/v1/rows")
        let rows = try #require(all["rows"] as? [[String: Any]])
        #expect(rows.allSatisfy { $0["actions"] is NSNull })
        let tabCounts = try #require(status["tabCounts"] as? [String: [String: Int]])
        for tab in SidebarListKind.allCases {
            let (response, _) = try await request(dir.path, "/v1/rows?tab=\(tab.rawValue)")
            let filtered = try #require(response["rows"] as? [[String: Any]])
            #expect(filtered.allSatisfy { $0["tab"] as? String == tab.rawValue })
            #expect(filtered.compactMap { $0["key"] as? String } == vm.presentedEntries(in: tab).map(\.key))
            #expect(filtered.compactMap { $0["key"] as? String } == rows.filter {
                $0["tab"] as? String == tab.rawValue
            }.compactMap { $0["key"] as? String })
            #expect(tabCounts[tab.rawValue]?["total"] == vm.tabCounts(for: tab).total)
        }
        let projected = try #require(rows.first { $0["tab"] as? String == "bots" && $0["kind"] as? String == "sessions" })
        #expect(projected["shownInBots"] as? Bool == true)
        #expect(projected["section"] as? String == "sessions")
        let native = try #require(rows.first { $0["tab"] as? String == "sessions" && $0["key"] as? String == projected["key"] as? String })
        #expect(native["section"] as? String == "pinned")
        let active = try #require(rows.first { $0["key"] as? String == "bot-alpha" })
        #expect(active["selected"] as? Bool == true)
        #expect(active["working"] as? Bool == false) // The child is running, not the root.
        #expect(active["unread"] as? Bool == false)
        let cron = try #require(rows.first { $0["key"] as? String == "bot-beta" })
        #expect(cron["tab"] as? String == "cron")
        #expect(cron["unread"] as? Bool == true)
        #expect(rows.contains { $0["tab"] as? String == "longRunning" })
        let (conversation, wire) = try await request(dir.path, "/v1/conversation?last=1000")
        #expect(conversation["viewingSubagent"] as? Bool == true)
        #expect(conversation["source"] as? String == "live")
        #expect(conversation["draftLength"] as? Int == draft.count)
        let items = try #require(conversation["items"] as? [[String: Any]])
        #expect(items.count == 100)
        #expect(items.last?["truncated"] as? Bool == true)
        #expect((items.last?["text"] as? String)?.count == 4_000)
        #expect(items.contains { $0["kind"] as? String == "activityGroup" && $0["text"] as? String == "ran 1 tool" })
        for canary in [draft, childText, argText, outputText, "LONG_TRUNCATED_CANARY"] { #expect(!wire.contains(canary)) }
        let (_, zeroWire) = try await request(dir.path, "/v1/conversation?last=0")
        #expect(!zeroWire.contains("root-fixture"))
        #expect(vm.state == beforeState)
        #expect(vm.selectedEntry?.listID == selected)
        #expect(vm.unreadByList == unread)
        #expect(vm.selectedSubagentNodeID == node.id)
        #expect(demo.server.recordedAttachCursors() == calls)
        #expect(demo.server.recordedSends().isEmpty)
        #expect(demo.server.recordedCreates().isEmpty)
        #expect(demo.server.recordedKills().isEmpty)
        #expect(try Data(contentsOf: dir.stateURL) == stateBytes)
        let attrsAfter = try FileManager.default.attributesOfItem(atPath: dir.stateURL.path)
        for key: FileAttributeKey in [.modificationDate, .systemFileNumber, .size] {
            #expect(attrsBefore[key] as? NSObject == attrsAfter[key] as? NSObject)
        }
    }

    @Test func daemonDiagnosticsAreNeverReturned() async throws {
        let dir = try ControlTestDirectory()
        defer { dir.remove() }
        var sessions = DemoFixtures.defaultSessions()
        let alphaID = "fake-session-alpha"
        let alpha = try #require(sessions.firstIndex { $0.activeSessionId == alphaID })
        let savedCanary = "SNAPSHOT_ERROR_ONLY_CANARY"
        let liveCanary = "TURN_ERROR_ONLY_CANARY"
        let refusedCanary = "DAEMON_REFUSAL_ONLY_CANARY"
        sessions[alpha].messages.append(.object([
            "role": .string("assistant"), "stopReason": .string("aborted"), "errorMessage": .string(savedCanary)
        ]))
        let demo = try DemoEnvironment(agentDirectory: dir.url, stateURL: dir.stateURL, sessions: sessions,
                                       resetFleetFile: true, enablePeriodicDemoEvents: false)
        defer { demo.stop() }
        let vm = demo.makeViewModel()
        defer { vm.stopBlocking() }
        let facts = FixtureControlFacts()
        await vm.refreshNow()
        try #require(vm.select(key: "bot-alpha", in: .bots))
        let errors: () -> [String] = { vm.conversation.items.compactMap { item in
            if case .error(let value) = item { return value.message }
            return nil
        } }
        try await waitUntil("root attachment and snapshot diagnostic") {
            vm.connectionState == .attached && vm.conversation.activeSessionId == alphaID
                && errors().contains(savedCanary)
        }
        demo.server.pushEvent(activeSessionId: alphaID, event: .object([
            "type": .string("turn_end"), "error": .string(liveCanary)
        ]))
        try await waitUntil("live turn diagnostic") { errors().contains(liveCanary) }
        try #require(errors().contains(savedCanary))
        let prompt = "UNSENT_PROMPT_ONLY_CANARY"
        demo.server.setSendFailure(refusedCanary + " " + prompt)
        vm.setDraft(prompt, for: "bot-alpha")
        await vm.sendMessage()
        try #require(vm.currentSendError?.contains(refusedCanary) == true)
        try #require(vm.currentSendError?.contains(prompt) == true)
        let control = ControlSocketServer(path: dir.path, reads: .init(viewModel: vm, app: facts))
        try await control.start()
        defer { control.stop() }
        let (status, statusWire) = try await request(dir.path, "/v1/status")
        let (conversation, conversationWire) = try await request(dir.path, "/v1/conversation")
        #expect((status["notices"] as? [String])?.contains("send") == true)
        let items = try #require(conversation["items"] as? [[String: Any]])
        let summaries = items.filter { $0["kind"] as? String == "error" }.compactMap { $0["text"] as? String }
        #expect(summaries.contains("Turn failed"))
        #expect(summaries.contains("Turn aborted"))
        for canary in [savedCanary, liveCanary, refusedCanary, prompt] {
            #expect(!statusWire.contains(canary))
            #expect(!conversationWire.contains(canary))
        }
    }

    @Test func freshViewHasNullSelectionAndDoesNotLoadOnDemand() async throws {
        let dir = try ControlTestDirectory()
        defer { dir.remove() }
        let demo = try DemoEnvironment(agentDirectory: dir.url, stateURL: dir.stateURL, enablePeriodicDemoEvents: false)
        defer { demo.stop() }
        let vm = demo.makeViewModel()
        let facts = FixtureControlFacts()
        let control = ControlSocketServer(path: dir.path, reads: .init(viewModel: vm, app: facts))
        try await control.start()
        defer { control.stop() }
        let (conversation, _) = try await request(dir.path, "/v1/conversation")
        #expect(conversation["selection"] is NSNull)
        #expect(conversation["source"] as? String == "none")
        #expect((conversation["items"] as? [Any])?.isEmpty == true)
        #expect(demo.server.recordedAttachCursors().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: dir.stateURL.path))
    }

    private func message(_ text: String) -> JSONValue {
        .object(["role": .string("user"), "content": .string(text)])
    }

    private func request(_ path: String, _ target: String) async throws -> ([String: Any], String) {
        let wire = try await Task.detached {
            try ControlTestClient.request(path, "GET \(target) HTTP/1.1\r\nHost: localhost\r\n\r\n")
        }.value
        #expect(wire.hasPrefix("HTTP/1.1 200 "))
        let split = try #require(wire.range(of: "\r\n\r\n"))
        let object = try JSONSerialization.jsonObject(with: Data(wire[split.upperBound...].utf8))
        return (try #require(object as? [String: Any]), wire)
    }

    private func waitUntil(
        _ phase: String = "read fixture readiness", _ condition: () -> Bool
    ) async throws {
        // Like FleetViewModelTests, bound a stall rather than concurrent CI scheduling.
        let deadline = ContinuousClock.now.advanced(by: .seconds(55))
        while !condition() {
            try #require(ContinuousClock.now < deadline, "Timed out waiting for \(phase)")
            try await Task.sleep(for: .milliseconds(15))
        }
    }
}
