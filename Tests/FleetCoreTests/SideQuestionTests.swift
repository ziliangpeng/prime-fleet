import Foundation
import Testing
@testable import FleetCore

private func makeSideQuestionTestDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("pf-btw-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@MainActor
private func waitForSideQuestion(_ predicate: () -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(2)
    while !predicate(), clock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
    return predicate()
}

private final class SideQuestionSocket: FakeSocketDaemon, @unchecked Sendable {
    private var requested: (sessionId: String, runId: String, question: String)?

    init() throws { try super.init(pathPrefix: "pf-btw") }

    override func helloLine() -> String {
        #"{"type":"daemon_hello","protocol":{"name":"prime-agent.daemon","version":9},"serverCapabilities":["chunked_snapshot","side_question_transcript"]}"# + "\n"
    }

    override func handle(line: String, fd: Int32) {
        guard let envelope = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)),
              let id = envelope["id"]?.stringValue, let command = envelope["command"],
              let type = command["type"]?.stringValue else { return }
        func write(_ json: String) { writeAll(fd, json + "\n") }
        func reply(success: Bool = true, data: String = "{}") {
            write(#"{"type":"response","id":"\#(id)","command":"\#(type)","success":\#(success),"data":\#(data)}"#)
        }
        func event(sessionId: String, runId: String, answer: String, status: String) {
            write(#"{"type":"side_question_event","activeSessionId":"\#(sessionId)","event":{"id":"\#(runId)","question":"Fake question","answer":"\#(answer)","status":"\#(status)"}}"#)
        }
        switch type {
        case "attach":
            reply(data: #"{"activeSessionId":"live-alpha","snapshot":{"state":{"sessionFile":"/tmp/fake.jsonl"},"messages":[]}}"#)
        case "start_side_question":
            guard let sessionId = command["activeSessionId"]?.stringValue,
                  let runId = command["sideQuestionId"]?.stringValue,
                  let question = command["question"]?.stringValue else { return reply(success: false) }
            requested = (sessionId, runId, question)
            event(sessionId: "live-beta", runId: runId, answer: "Wrong session", status: "complete")
            event(sessionId: sessionId, runId: "different-run", answer: "Wrong run", status: "complete")
            event(sessionId: sessionId, runId: runId, answer: "Fake partial answer", status: "running")
            reply()
        case "abort_side_question":
            guard let requested,
                  requested.sessionId == command["activeSessionId"]?.stringValue,
                  requested.runId == command["sideQuestionId"]?.stringValue,
                  requested.question == "Fake question" else { return reply(success: false) }
            event(sessionId: requested.sessionId, runId: requested.runId, answer: "Fake partial answer", status: "cancelled")
            reply()
        default:
            reply(success: false)
        }
    }
}

@Test(.timeLimit(.minutes(1))) func sideQuestionStreamsAndAbortsOverTheSameDaemonConnection() async throws {
    let server = try SideQuestionSocket()
    defer { server.stop() }
    let sender = DaemonSessionSender(socketPath: server.socketPath, handshakeTimeout: 2, requestTimeout: 2)
    let events = try await sender.startSideQuestion(activeSessionId: "live-alpha", sideQuestionId: "fake-run",
                                                    question: "Fake question", previousTurns: [])
    var stream = events.makeAsyncIterator()
    let first = try #require(await stream.next())
    #expect(first.status == .running)
    #expect(first.answer == "Fake partial answer")
    try await sender.abortSideQuestion(activeSessionId: "live-alpha", sideQuestionId: "fake-run")
    #expect(try await stream.next()?.status == .cancelled)
    #expect(try await stream.next() == nil)
}

private actor SideQuestionTestSender: SessionSender {
    struct Start: Sendable {
        let sessionId: String
        let runId: String
        let question: String
        let previous: [SideQuestionPreviousTurn]
    }

    private(set) var starts: [Start] = []
    private(set) var aborts: [String] = []
    private(set) var mainMessages: [String] = []
    private var streams: [String: AsyncThrowingStream<SideQuestionTurn, Error>.Continuation] = [:]

    func startSideQuestion(activeSessionId: String, sideQuestionId: String, question: String,
                           previousTurns: [SideQuestionPreviousTurn]) async throws -> AsyncThrowingStream<SideQuestionTurn, Error> {
        starts.append(Start(sessionId: activeSessionId, runId: sideQuestionId, question: question, previous: previousTurns))
        let (stream, continuation) = AsyncThrowingStream<SideQuestionTurn, Error>.makeStream()
        streams[sideQuestionId] = continuation
        return stream
    }

    func abortSideQuestion(activeSessionId: String, sideQuestionId: String) async throws {
        aborts.append(sideQuestionId)
        emit(runId: sideQuestionId, answer: "", status: .cancelled)
    }

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        mainMessages.append(message)
    }

    func openSavedSession(sessionPath: String) async throws -> String {
        throw DaemonClient.ClientError.unexpectedResponse("unexpected wake")
    }

    func emit(runId: String, answer: String, status: SideQuestionStatus, errorMessage: String? = nil,
              keepStreamOpen: Bool = false) {
        guard let start = starts.first(where: { $0.runId == runId }) else { return }
        streams[runId]?.yield(.init(id: runId, question: start.question, answer: answer,
                                    status: status, errorMessage: errorMessage))
        if status != .running, !keepStreamOpen { closeStream(runId: runId) }
    }

    func closeStream(runId: String) {
        streams.removeValue(forKey: runId)?.finish()
    }
}

@Test(arguments: [SideQuestionStatus.complete, .cancelled, .error]) @MainActor
func sideQuestionBotLinksAppearOnlyForTerminalAnswers(status: SideQuestionStatus) async throws {
    let dir = try makeSideQuestionTestDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sender = SideQuestionTestSender()
    let vm = await makeVoiceViewModel(dir: dir, recorder: FakeVoiceRecorder(), transcriber: FakeVoiceTranscriber(),
                                      sender: sender, withVoiceInput: false, attacher: EmptyTranscriptAttacher())
    defer { vm.stop() }
    try #require(await waitForSideQuestion { vm.connectionState == .attached })
    await vm.submitSideQuestion("A fake side question")
    let runId = try #require(vm.sideQuestions.activeRunId)
    let answer = "Ask @bot-alpha."
    await sender.emit(runId: runId, answer: answer, status: .running)
    try #require(await waitForSideQuestion { vm.sideQuestions.turns.last?.answer == answer })
    let running = try #require(vm.sideQuestions.turns.last)
    #expect(running.status == .running)
    #expect(sideQuestionBotMentions(running, using: vm.botLinkRoster).isEmpty)

    let error = status == .error ? "Fake daemon error" : nil
    await sender.emit(runId: runId, answer: answer, status: status, errorMessage: error)
    try #require(await waitForSideQuestion { vm.sideQuestions.turns.last?.status == status })
    let terminal = try #require(vm.sideQuestions.turns.last)
    #expect(terminal.errorMessage == error)
    #expect(sideQuestionBotMentions(terminal, using: vm.botLinkRoster) == ["bot-alpha"])
}

@Test @MainActor func sideQuestionBotLinksSurviveLocalStreamLossAndIgnoreAnOlderTerminalEvent() async throws {
    let dir = try makeSideQuestionTestDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sender = SideQuestionTestSender()
    let vm = await makeVoiceViewModel(dir: dir, recorder: FakeVoiceRecorder(), transcriber: FakeVoiceTranscriber(),
                                      sender: sender, withVoiceInput: false, attacher: EmptyTranscriptAttacher())
    defer { vm.stop() }
    try #require(await waitForSideQuestion { vm.connectionState == .attached })
    await vm.submitSideQuestion("A fake side question")
    let lostId = try #require(vm.sideQuestions.activeRunId)
    let answer = "Ask @bot-alpha."
    await sender.emit(runId: lostId, answer: answer, status: .running)
    try #require(await waitForSideQuestion { vm.sideQuestions.turns.last?.answer == answer })
    let running = try #require(vm.sideQuestions.turns.last)
    #expect(sideQuestionBotMentions(running, using: vm.botLinkRoster).isEmpty)
    await sender.closeStream(runId: lostId)
    try #require(await waitForSideQuestion { vm.sideQuestions.turns.last?.status == .error })
    let lost = try #require(vm.sideQuestions.turns.last)
    #expect(lost.answer == answer)
    #expect(lost.errorMessage?.contains("finished in this view") == true)
    #expect(sideQuestionBotMentions(lost, using: vm.botLinkRoster) == ["bot-alpha"])

    // Leave an older stream alive even after its first terminal event, like
    // a sender delivering a delayed terminal frame after a follow-up starts.
    await vm.submitSideQuestion("Another fake side question")
    let oldId = try #require(vm.sideQuestions.activeRunId)
    await sender.emit(runId: oldId, answer: answer, status: .cancelled, keepStreamOpen: true)
    try #require(await waitForSideQuestion { vm.sideQuestions.turns.last?.status == .cancelled })
    let old = try #require(vm.sideQuestions.turns.last)
    await vm.submitSideQuestion("A fake follow-up")
    let currentId = try #require(vm.sideQuestions.activeRunId)
    #expect(currentId != oldId)
    await sender.emit(runId: oldId, answer: "Late @bot-alpha.", status: .complete)
    await sender.emit(runId: currentId, answer: answer, status: .running)
    try #require(await waitForSideQuestion { vm.sideQuestions.turns.last?.answer == answer })
    #expect(vm.sideQuestions.turns.dropLast().last == old)
    #expect(vm.sideQuestions.activeRunId == currentId)
    let current = try #require(vm.sideQuestions.turns.last)
    #expect(sideQuestionBotMentions(current, using: vm.botLinkRoster).isEmpty)
    await sender.closeStream(runId: currentId)
}

private func sideQuestionBotMentions(_ turn: SideQuestionTurn, using roster: BotLinkRoster) -> [String] {
    let parsed = MarkdownParser.parseForBotLinks(turn.answer)
    return MarkdownMentionIndex.build(blocks: parsed.blocks, roster: roster,
                                      linkable: [.complete, .cancelled, .error].contains(turn.status),
                                      sourceGuards: parsed.botLinkGuards).mentions.map(\.name)
}

@Test func sideQuestionCommandExtraction() {
    #expect(SideQuestionInput.extractCommand(from: " /BTW\tA fake question? ") == "A fake question?")
    #expect(SideQuestionInput.extractCommand(from: "/btw\nOne\nTwo") == "One\nTwo")
    for invalid in ["/btw", "/BTW  ", "/btwing What?", "Fake text /btw What?"] {
        #expect(SideQuestionInput.extractCommand(from: invalid) == nil)
    }
}

@Test @MainActor func sideQuestionStreamsOutOfMainTranscriptAndKeepsCompletedContext() async throws {
    let dir = try makeSideQuestionTestDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sender = SideQuestionTestSender()
    let vm = await makeVoiceViewModel(dir: dir, recorder: FakeVoiceRecorder(), transcriber: FakeVoiceTranscriber(),
                                      sender: sender, withVoiceInput: false, attacher: EmptyTranscriptAttacher())
    #expect(await waitForSideQuestion { vm.connectionState == .attached })
    let key = try #require(vm.selectedKey)
    let originalItems = vm.conversation.items
    let originalWorking = vm.conversation.isWorking
    vm.setDraft("/BTW Why?", for: key)
    await vm.sendMessage()
    let first = try #require(await sender.starts.first)
    #expect(first.sessionId == "live-alpha")
    #expect(first.question == "Why?")
    #expect(first.previous.isEmpty)
    #expect(vm.draft(for: key).isEmpty)
    #expect(vm.isSideQuestionModeActive)
    #expect(vm.sideQuestions.isInlineCardVisible)
    #expect(vm.sideQuestions.isRunning)
    await vm.submitSideQuestion("No overlapping run")
    #expect(await sender.starts.count == 1)
    await sender.emit(runId: first.runId, answer: "Fake", status: .running)
    #expect(await waitForSideQuestion { vm.sideQuestions.turns.first?.answer == "Fake" })
    #expect(vm.sideQuestions.turns.first?.status == .running)
    await sender.emit(runId: first.runId, answer: "**Fake answer**", status: .complete)
    #expect(await waitForSideQuestion { !vm.sideQuestions.isRunning })
    #expect(vm.sideQuestions.turns.first?.blocks == [.paragraph("**Fake answer**")])

    vm.setSideQuestionLayoutMode(.panel)
    #expect(vm.rightInspectorTab == .btw)
    #expect(vm.isSubagentPanelVisible)
    vm.setDraft("Unsent main draft", for: key)
    vm.setSideQuestionPanelDraft("And then?")
    await vm.submitSideQuestionPanelDraft()
    #expect(vm.sideQuestions.panelDraft.isEmpty)
    #expect(vm.draft(for: key) == "Unsent main draft")
    let second = try #require(await sender.starts.last)
    #expect(second.previous == [.init(question: first.question, answer: "**Fake answer**")])
    await vm.abortSideQuestion()
    #expect(await waitForSideQuestion { vm.sideQuestions.turns.last?.status == .cancelled })

    await vm.submitSideQuestion("What else?")
    let third = try #require(await sender.starts.last)
    #expect(third.previous == second.previous)
    await sender.emit(runId: third.runId, answer: "", status: .error, errorMessage: "Fake error")
    #expect(await waitForSideQuestion { vm.sideQuestions.turns.last?.errorMessage == "Fake error" })
    #expect(vm.sideQuestions.turns.last?.status == .error)

    vm.setSideQuestionLayoutMode(.inline)
    vm.dismissSideQuestionInlineCard()
    #expect(!vm.sideQuestions.isInlineCardVisible)
    #expect(vm.sideQuestions.turns.count == 3)
    vm.exitSideQuestionMode()
    vm.setDraft("/btw", for: key)
    await vm.sendMessage()
    #expect(vm.isSideQuestionModeActive)
    #expect(vm.sideQuestions.isInlineCardVisible)
    #expect(vm.draft(for: key).isEmpty)
    #expect(await sender.starts.count == 3)
    vm.exitSideQuestionMode()
    vm.setDraft("Unsent main draft", for: key)
    vm.toggleSideQuestionMode()
    #expect(vm.draft(for: key).isEmpty)
    vm.setDraft("Inline question", for: key)
    vm.setSideQuestionLayoutMode(.panel)
    #expect(vm.sideQuestions.panelDraft == "Inline question")
    #expect(vm.draft(for: key) == "Unsent main draft")
    vm.setSideQuestionLayoutMode(.inline)
    await vm.sendMessage()
    let fourth = try #require(await sender.starts.last)
    #expect(fourth.question == "Inline question")
    await vm.clearSideQuestions()
    #expect(await sender.aborts == [second.runId, fourth.runId])
    #expect(vm.sideQuestions.turns.isEmpty)
    await vm.submitSideQuestion("Fresh question")
    let fifth = try #require(await sender.starts.last)
    #expect(fifth.previous.isEmpty)
    await vm.clearSideQuestions()
    #expect(vm.conversation.items == originalItems)
    #expect(vm.conversation.isWorking == originalWorking)
    #expect(await sender.mainMessages.isEmpty)
}

@Test @MainActor func sideQuestionRunAndDraftAreIsolatedBySessionAcrossSidebarSwitches() async throws {
    let dir = try makeSideQuestionTestDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sender = SideQuestionTestSender()
    let vm = await makeVoiceViewModel(dir: dir, recorder: FakeVoiceRecorder(), transcriber: FakeVoiceTranscriber(),
                                      sender: sender, withVoiceInput: false)
    let originalKey = try #require(vm.selectedKey)
    vm.setSideQuestionPanelDraft("First draft")
    await vm.submitSideQuestion("First question")
    let first = try #require(await sender.starts.last)
    vm.select("bot-beta")
    #expect(vm.sideQuestions.turns.isEmpty)
    #expect(vm.sideQuestions.panelDraft.isEmpty)
    vm.setSideQuestionPanelDraft("Second draft")
    await sender.emit(runId: first.runId, answer: "Fake answer", status: .complete)
    vm.select(originalKey)
    #expect(await waitForSideQuestion { vm.sideQuestions.turns.last?.status == .complete })
    #expect(vm.sideQuestions.panelDraft == "First draft")
    #expect(vm.sideQuestions.turns.first?.answer == "Fake answer")
}

@Test @MainActor func sideQuestionVoiceDestinationCanChangeWithoutInterruptingRecording() async throws {
    let dir = try makeSideQuestionTestDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sender = SideQuestionTestSender()
    let recorder = FakeVoiceRecorder()
    let transcriber = FakeVoiceTranscriber()
    transcriber.result = .success("  Fake voice question  ")
    let vm = await makeVoiceViewModel(dir: dir, recorder: recorder, transcriber: transcriber,
                                      sender: sender, withVoiceInput: true, attacher: EmptyTranscriptAttacher())
    #expect(await waitForSideQuestion { vm.connectionState == .attached })
    let key = try #require(vm.selectedKey)
    vm.setDraft("Keep this main draft", for: key)
    vm.toggleSideQuestionMode()
    await vm.toggleVoiceRecording()
    let initialRecording = vm.voiceInputState
    #expect(vm.isRecordingSideQuestion)
    vm.toggleSideQuestionMode()
    #expect(!vm.isRecordingSideQuestion)
    vm.toggleSideQuestionMode()
    #expect(vm.isRecordingSideQuestion)
    #expect(vm.voiceInputState == initialRecording)
    #expect(recorder.cancelCount == 0)
    #expect(recorder.stopCount == 0)
    await vm.toggleVoiceRecording()
    await vm.awaitPendingVoiceTranscriptions()
    #expect(await sender.starts.last?.question == "Fake voice question")
    #expect(await sender.mainMessages.isEmpty)
    #expect(vm.voiceClipsByKey[key]?.isEmpty != false)
    #expect(!FileManager.default.fileExists(atPath: try #require(recorder.recordedFiles.first).path))
    await vm.clearSideQuestions()

    await vm.toggleVoiceRecording()
    vm.toggleSideQuestionMode()
    #expect(!vm.isRecordingSideQuestion)
    #expect(recorder.stopCount == 1)
    #expect(recorder.cancelCount == 0)
    await vm.toggleVoiceRecording()
    await vm.awaitPendingVoiceTranscriptions()
    #expect(await sender.starts.count == 1)
    #expect(await sender.mainMessages.first == "[agent-effort: balanced]\nFake voice question")
    #expect(vm.voiceClipsByKey[key]?.count == 1)
    #expect(vm.draft(for: key) == "Keep this main draft")
}

@Test @MainActor func sideQuestionLayoutPersistsButNarrowWindowsUseInline() async throws {
    let dir = try makeSideQuestionTestDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try Data(#"{"version":2}"#.utf8).write(to: store.url)
    #expect(store.load().sideQuestionLayoutMode == .inline)
    let sender = SideQuestionTestSender()
    let vm = await makeVoiceViewModel(dir: dir, recorder: FakeVoiceRecorder(), transcriber: FakeVoiceTranscriber(),
                                      sender: sender, withVoiceInput: false)
    vm.setSideQuestionLayoutMode(.panel)
    #expect(store.load().sideQuestionLayoutMode == .panel)
    // Narrow landscape falls back to inline without rewriting preference.
    vm.windowSize = CGSize(width: 899, height: 600)
    #expect(vm.inspectorPlacement == .top)
    #expect(vm.effectiveSideQuestionLayout == .inline)
    #expect(store.load().sideQuestionLayoutMode == .panel)
    // Wide portrait also uses top placement and inline BTW fallback.
    vm.windowSize = CGSize(width: 1000, height: 1001)
    #expect(vm.inspectorPlacement == .top)
    #expect(vm.effectiveSideQuestionLayout == .inline)
    #expect(store.load().sideQuestionLayoutMode == .panel)
    // Landscape >= 900 restores trailing placement and panel BTW layout.
    vm.windowSize = CGSize(width: 900, height: 900)
    #expect(vm.inspectorPlacement == .trailing)
    #expect(vm.effectiveSideQuestionLayout == .panel)
    #expect(store.load().sideQuestionLayoutMode == .panel)
}

@Test @MainActor func toggleSubagentPanelWorksInTopPlacementDuringBTWFallback() async throws {
    let dir = try makeSideQuestionTestDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sender = SideQuestionTestSender()
    let vm = await makeVoiceViewModel(
        dir: dir,
        recorder: FakeVoiceRecorder(),
        transcriber: FakeVoiceTranscriber(),
        sender: sender,
        withVoiceInput: false
    )
    vm.setSubagentPanelWidth(340)
    vm.windowSize = CGSize(width: 1100, height: 700)
    vm.setSideQuestionLayoutMode(.panel)
    vm.toggleSideQuestionMode()
    #expect(vm.isSubagentPanelVisible)
    #expect(vm.rightInspectorTab == .btw)

    // Flip to portrait (.top): BTW falls back inline, preference and width stay intact.
    vm.windowSize = CGSize(width: 950, height: 1100)
    #expect(vm.inspectorPlacement == .top)
    #expect(vm.effectiveSideQuestionLayout == .inline)
    #expect(vm.isInlineSideQuestionComposerActive)
    #expect(vm.sideQuestionLayoutMode == .panel)
    #expect(vm.subagentPanelWidth == 340)

    // In .top the BTW tab is not shown, so toggling closes the inspector immediately.
    vm.toggleSubagentPanel()
    #expect(!vm.isSubagentPanelVisible)
    vm.toggleSubagentPanel()
    #expect(vm.isSubagentPanelVisible)
    #expect(vm.rightInspectorTab == .subagents)

    // Flipping back to trailing restores the BTW panel tab while BTW mode is active.
    vm.windowSize = CGSize(width: 1100, height: 700)
    #expect(vm.inspectorPlacement == .trailing)
    #expect(vm.effectiveSideQuestionLayout == .panel)
    #expect(vm.rightInspectorTab == .btw)
    #expect(vm.subagentPanelWidth == 340)
}

@Test @MainActor func toggleSubagentPanelSelectsSubagentsTabWhenBTWIsOpen() async throws {
    let dir = try makeSideQuestionTestDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sender = SideQuestionTestSender()
    let vm = await makeVoiceViewModel(
        dir: dir,
        recorder: FakeVoiceRecorder(),
        transcriber: FakeVoiceTranscriber(),
        sender: sender,
        withVoiceInput: false
    )
    vm.setSideQuestionLayoutMode(.panel)
    vm.windowSize = CGSize(width: 1100, height: 700)
    vm.toggleSideQuestionMode()
    #expect(vm.isSubagentPanelVisible)
    #expect(vm.rightInspectorTab == .btw)

    // First Cmd+Option+I switches from BTW to Subagents, exits BTW mode, and stays visible.
    vm.toggleSubagentPanel()
    #expect(vm.isSubagentPanelVisible)
    #expect(vm.rightInspectorTab == .subagents)
    #expect(!vm.isSideQuestionModeActive)

    // Resizing into top placement after switching away from BTW must not hijack composer into BTW.
    vm.windowSize = CGSize(width: 800, height: 600)
    #expect(vm.inspectorPlacement == .top)
    #expect(!vm.isSideQuestionModeActive)
    #expect(!vm.isInlineSideQuestionComposerActive)
    #expect(!vm.sideQuestions.isInlineCardVisible)
    vm.windowSize = CGSize(width: 1100, height: 700)

    // Second Cmd+Option+I closes the panel.
    vm.toggleSubagentPanel()
    #expect(!vm.isSubagentPanelVisible)

    // Opening again always selects Subagents.
    vm.rightInspectorTab = .btw
    vm.toggleSubagentPanel()
    #expect(vm.isSubagentPanelVisible)
    #expect(vm.rightInspectorTab == .subagents)
}

@Test @MainActor func toggleSubagentPanelClosesImmediatelyForChildViewAndNoSelection() async throws {
    let dir = try makeSideQuestionTestDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let rootPath = dir.appendingPathComponent("fake-root.jsonl").path
    let lister = FakeVoiceLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha", sessionId: "fake-session-alpha",
            hasLiveWorker: true, rlmDepth: 0, sessionFile: rootPath
        ),
        DaemonSessionInfo(
            activeSessionId: "fake-child", rlmDepth: 1,
            sessionFile: dir.appendingPathComponent("fake-child.jsonl").path,
            parentSessionPath: rootPath, rlmChildId: "fake-child"
        ),
    ])
    let sender = SideQuestionTestSender()
    let vm = await makeVoiceViewModel(
        dir: dir,
        recorder: FakeVoiceRecorder(),
        transcriber: FakeVoiceTranscriber(),
        sender: sender,
        withVoiceInput: false,
        lister: lister
    )
    defer { vm.stop() }
    vm.select("bot-alpha")
    vm.windowSize = CGSize(width: 1100, height: 700)
    vm.setSideQuestionLayoutMode(.panel)
    vm.toggleSideQuestionMode()
    #expect(vm.showsInspectorTabs(for: .trailing))
    #expect(!vm.showsInspectorTabs(for: .top))
    #expect(vm.isShowingBTWInspectorTab)

    // Opening a subagent child hides the BTW tab bar; the first toggle must close the inspector.
    vm.selectSubagentNode("fake-child")
    #expect(vm.isViewingSubagentChild)
    #expect(!vm.showsInspectorTabs)
    #expect(!vm.isShowingBTWInspectorTab)
    vm.toggleSubagentPanel()
    #expect(!vm.isSubagentPanelVisible)

    // With no selection, the BTW tab bar is also hidden and the first toggle closes immediately.
    vm.selectSubagentNode(nil)
    vm.toggleSubagentPanel()
    #expect(vm.isSubagentPanelVisible)
    vm.rightInspectorTab = .btw
    vm.select(nil)
    #expect(vm.selectedEntry == nil)
    #expect(!vm.showsInspectorTabs)
    #expect(!vm.isShowingBTWInspectorTab)
    vm.toggleSubagentPanel()
    #expect(!vm.isSubagentPanelVisible)
}

private struct ProvisionalSideQuestionCreator: SessionCreator {
    let liveID: String
    func createSession(config: NewSessionConfig) async throws -> CreatedSession {
        CreatedSession(activeSessionId: liveID, sessionId: nil, sessionFile: nil)
    }
}

@Test @MainActor func activeSideQuestionStreamCompletesAndAbortsAfterProvisionalRekey() async throws {
    let dir = try makeSideQuestionTestDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let liveID = "fake-provisional-live"
    let durableID = "fake-confirmed-session"
    let lister = FakeVoiceLister()
    let sender = SideQuestionTestSender()
    let vm = await makeVoiceViewModel(
        dir: dir,
        recorder: FakeVoiceRecorder(),
        transcriber: FakeVoiceTranscriber(),
        sender: sender,
        withVoiceInput: false,
        attacher: EmptyTranscriptAttacher(),
        lister: lister,
        creator: ProvisionalSideQuestionCreator(liveID: liveID)
    )
    defer { vm.stop() }
    #expect(await vm.createSession(cwd: dir.path, modelSpec: nil))
    #expect(vm.selectedEntry?.sessionId == liveID)

    vm.setDraft("/btw Stream across rekey?", for: liveID)
    await vm.sendMessage(for: liveID)
    let runId = try #require(vm.sideQuestions.activeRunId)
    #expect(vm.sideQuestions.isRunning)

    lister.setSessions([DaemonSessionInfo(activeSessionId: liveID, sessionId: durableID, hasLiveWorker: true)])
    await vm.refreshNow()
    #expect(vm.selectedKey == durableID)
    #expect(vm.sideQuestions.activeRunId == runId)

    await sender.emit(runId: runId, answer: "Partial", status: .running)
    await sender.emit(runId: runId, answer: "Final answer", status: .complete)

    for _ in 0..<50 where vm.sideQuestions.isRunning {
        try? await Task.sleep(for: .milliseconds(10))
    }
    #expect(vm.sideQuestions.turns.last?.status == .complete)
    #expect(vm.sideQuestions.turns.last?.answer == "Final answer")
    #expect(!vm.sideQuestions.isRunning)

    // Follow-up question on the rekeyed row can also abort cleanly.
    vm.setDraft("/btw Second turn", for: durableID)
    await vm.sendMessage(for: durableID)
    let secondId = try #require(vm.sideQuestions.activeRunId)
    await vm.abortSideQuestion()
    for _ in 0..<50 where vm.sideQuestions.isRunning {
        try? await Task.sleep(for: .milliseconds(10))
    }
    #expect(await sender.aborts == [secondId])
    #expect(vm.sideQuestions.turns.last?.status == .cancelled)
}
