import Foundation
import Testing
@testable import FleetCore

private func makeSideQuestionTestDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("pf-btw-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@MainActor
private func waitForSideQuestion(_ predicate: @MainActor () async -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(10)
    while !(await predicate()), clock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await predicate()
}

private final class SideQuestionSocket: FakeSocketDaemon, @unchecked Sendable {
    private var requested: (sessionId: String, runId: String, question: String)?
    private let deferStartAndRefuseFirstAbort: Bool
    private var refusedAbort = false
    private let lock = NSLock()
    private var receivedStart = false
    let startReplyRelease = DispatchSemaphore(value: 0)
    let laterAnswerRelease = DispatchSemaphore(value: 0)

    var hasReceivedStart: Bool { lock.withLock { receivedStart } }

    init(deferStartAndRefuseFirstAbort: Bool = false) throws {
        self.deferStartAndRefuseFirstAbort = deferStartAndRefuseFirstAbort
        try super.init(pathPrefix: "pf-btw")
    }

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
            if deferStartAndRefuseFirstAbort {
                lock.withLock { receivedStart = true }
                guard startReplyRelease.wait(timeout: .now() + 10) == .success else { return }
            }
            reply()
        case "abort_side_question":
            guard let requested,
                  requested.sessionId == command["activeSessionId"]?.stringValue,
                  requested.runId == command["sideQuestionId"]?.stringValue,
                  requested.question == "Fake question" else { return reply(success: false) }
            if deferStartAndRefuseFirstAbort, !refusedAbort {
                refusedAbort = true
                reply(success: false)
                if laterAnswerRelease.wait(timeout: .now() + 10) == .success {
                    event(sessionId: requested.sessionId, runId: requested.runId, answer: "Fake later answer", status: "running")
                }
                return
            }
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

@Test(.timeLimit(.minutes(1))) @MainActor
func deferredSideQuestionAbortFailurePreservesTheDaemonStreamAndAllowsRetry() async throws {
    let server = try SideQuestionSocket(deferStartAndRefuseFirstAbort: true)
    defer {
        server.startReplyRelease.signal()
        server.laterAnswerRelease.signal()
        server.stop()
    }
    // Generous timeouts: hosted CI runners can stretch the gated handoff far
    // beyond local times, and the daemon drops the reply when its gate expires.
    let sender = DaemonSessionSender(socketPath: server.socketPath, handshakeTimeout: 2, requestTimeout: 10)
    let start = Task {
        try await sender.startSideQuestion(activeSessionId: "live-alpha", sideQuestionId: "fake-run",
                                           question: "Fake question", previousTurns: [])
    }
    defer { start.cancel() }
    try #require(await waitForSideQuestion { server.hasReceivedStart })

    // The daemon cannot acknowledge Start until this pre-ACK stop returns.
    try await sender.abortSideQuestion(activeSessionId: "live-alpha", sideQuestionId: "fake-run")
    server.startReplyRelease.signal()
    let events = try await start.value
    var stream = events.makeAsyncIterator()
    #expect(try await stream.next()?.answer == "Fake partial answer")
    let notice = try #require(try await stream.next())
    #expect(notice.id == "fake-run")
    #expect(notice.status == .running)
    #expect(notice.answer.isEmpty)
    #expect(notice.errorMessage != nil)

    server.laterAnswerRelease.signal()
    let later = try #require(try await stream.next())
    #expect(later.status == .running)
    #expect(later.answer == "Fake later answer")
    try await sender.abortSideQuestion(activeSessionId: "live-alpha", sideQuestionId: "fake-run")
    #expect(try await stream.next()?.status == .cancelled)
    #expect(try await stream.next() == nil)
}

private actor SideQuestionTestSender: ContinueSessionSender {
    let startEntered = RebirthTestSignal()
    let releaseStart = RebirthTestSignal()
    private var holdsNextStart = false
    private var nextStartError: (any Error)?

    func holdNextStart(failingWith error: any Error) {
        holdsNextStart = true
        nextStartError = error
    }

    func sendContinue(activeSessionId: String, message: String, admit: ContinueAdmission) async -> RebirthDeliveryOutcome {
        Issue.record("Unexpected Continue write")
        return .preAdmission
    }

    struct Start: Sendable {
        let sessionId: String
        let runId: String
        let question: String
        let previous: [SideQuestionPreviousTurn]
    }

    private(set) var starts: [Start] = []
    private(set) var aborts: [String] = []
    private(set) var mainMessages: [String] = []
    private var abortError: Error?
    private var nextAbortGate: AsyncStream<Void>?
    private var streams: [String: AsyncThrowingStream<SideQuestionTurn, Error>.Continuation] = [:]

    func setAbortError(_ error: Error?) {
        abortError = error
    }

    func holdNextAbort(until gate: AsyncStream<Void>) {
        nextAbortGate = gate
    }

    func startSideQuestion(activeSessionId: String, sideQuestionId: String, question: String,
                           previousTurns: [SideQuestionPreviousTurn]) async throws -> AsyncThrowingStream<SideQuestionTurn, Error> {
        starts.append(Start(sessionId: activeSessionId, runId: sideQuestionId, question: question, previous: previousTurns))
        if holdsNextStart {
            holdsNextStart = false
            startEntered.signal()
            await releaseStart.wait()
            if let error = nextStartError {
                nextStartError = nil
                throw error
            }
        }
        let (stream, continuation) = AsyncThrowingStream<SideQuestionTurn, Error>.makeStream()
        streams[sideQuestionId] = continuation
        return stream
    }

    func abortSideQuestion(activeSessionId: String, sideQuestionId: String) async throws {
        aborts.append(sideQuestionId)
        if let gate = nextAbortGate {
            nextAbortGate = nil
            for await _ in gate {}
        }
        if let abortError { throw abortError }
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

@Test(arguments: [false, true]) @MainActor
func sideQuestionRunAndDraftAreIsolatedBySessionAcrossSidebarSwitches(mainTerminalFirst: Bool) async throws {
    let sender = SideQuestionTestSender()
    let rig = try ContinueRig(sender: sender)
    defer { rig.close() }
    await rig.refreshAndAttach()
    try await rig.waitForRoot(wireLiveID)
    let vm = rig.vm
    let originalKey = try #require(vm.selectedKey)
    let firstHandle = try #require(rig.attach.handle())
    let frames = try #require(vm.rootFrameCoalescer)
    vm.setSideQuestionPanelDraft("First draft")
    await vm.submitSideQuestion("First question")
    let first = try #require(await sender.starts.last)
    vm.select(ContinueRig.betaID)
    try await rig.waitForRoot(ContinueRig.betaLiveID)
    #expect(firstHandle.detachCount == 0)
    #expect(vm.sideQuestions.turns.isEmpty)
    #expect(vm.sideQuestions.panelDraft.isEmpty)
    vm.setSideQuestionPanelDraft("Second draft")
    if mainTerminalFirst {
        try await deliverBTW([sideQuestionFrame("complete", runID: first.runId, liveID: wireLiveID)],
                             to: firstHandle.event, through: frames)
        try await waitForAttachmentFixture { firstHandle.detachCount == 1 }
        #expect(vm.sideQuestions.turns.isEmpty)
        vm.select(originalKey)
        try await rig.waitForRoot(wireLiveID)
        #expect(vm.sideQuestions.turns.first?.status == .running)
        #expect(vm.sideQuestions.turns.first?.answer == "")
        await sender.emit(runId: first.runId, answer: "Fixture buffered progress", status: .running)
        try await waitForAttachmentFixture { vm.sideQuestions.turns.first?.answer == "Fixture buffered progress" }
        try await rig.failRun()
        await vm.refreshNow()
        _ = try rig.availableAction() // The late dedicated frame must not re-create the guard.
        vm.select(ContinueRig.betaID)
        try await rig.waitForRoot(ContinueRig.betaLiveID)
    }
    await sender.emit(runId: first.runId, answer: "Fake answer", status: .complete)
    try await waitForAttachmentFixture { firstHandle.detachCount == 1 }
    vm.select(originalKey)
    try await rig.waitForRoot(wireLiveID)
    try await waitForAttachmentFixture { vm.sideQuestions.turns.last?.status == .complete }
    #expect(vm.sideQuestions.panelDraft == "First draft")
    #expect(vm.sideQuestions.turns.first?.answer == "Fake answer")
    await vm.submitSideQuestion("Fixture follow-up question")
    #expect(await sender.starts.last?.previous == [SideQuestionPreviousTurn(question: "First question", answer: "Fake answer")])
    #expect(await sender.mainMessages.isEmpty)
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true]) @MainActor
func sideQuestionStartFailureOnlyReleasesHeldRootWhenExplicitlyNotStarted(notStarted: Bool) async throws {
    let sender = SideQuestionTestSender()
    let error = DaemonClient.ClientError.connectionClosed
    let failure: any Error = notStarted ? SideQuestionNotStarted(underlying: error) : error
    await sender.holdNextStart(failingWith: failure)
    let rig = try ContinueRig(sender: sender)
    defer { rig.close() }
    await rig.refreshAndAttach()
    try await rig.waitForRoot(wireLiveID)
    let old = try #require(rig.attach.handle())
    let start = Task { await rig.vm.submitSideQuestion("Fixture question awaiting admission") }
    await sender.startEntered.wait()
    rig.vm.select(ContinueRig.betaID)
    try await rig.waitForRoot(ContinueRig.betaLiveID)
    #expect(old.detachCount == 0)
    sender.releaseStart.signal()
    await start.value
    if notStarted { try await waitForAttachmentFixture { old.detachCount == 1 } }
    else { #expect(old.detachCount == 0) }
    rig.vm.select(wireDurableID)
    try await rig.waitForRoot(wireLiveID)
    try await rig.failRun()
    await rig.vm.refreshNow()
    if notStarted { _ = try rig.availableAction() }
    else { #expect(rig.vm.selectedContinueAction == nil) }
}

@Test(.timeLimit(.minutes(1))) @MainActor func sideQuestionTerminalDuringLocalStartKeepsDispatchVeto() async throws {
    let sender = SideQuestionTestSender()
    await sender.holdNextStart(failingWith: DaemonClient.ClientError.connectionClosed)
    let rig = try ContinueRig(sender: sender)
    defer { rig.close() }
    await rig.refreshAndAttach()
    try await rig.waitForRoot(wireLiveID)
    let old = try #require(rig.attach.handle())
    let frames = try #require(rig.vm.rootFrameCoalescer)
    let start = Task { await rig.vm.submitSideQuestion("Fixture question awaiting admission") }
    await sender.startEntered.wait()
    let runID = try #require(await sender.starts.last?.runId)
    rig.vm.select(ContinueRig.betaID)
    try await rig.waitForRoot(ContinueRig.betaLiveID)
    rig.vm.select(wireDurableID)
    try await rig.waitForRoot(wireLiveID)
    try await rig.failRun()
    await rig.vm.refreshNow()
    try await deliverBTW([sideQuestionFrame("complete", runID: runID, liveID: wireLiveID)],
                         to: old.event, through: frames)
    #expect(old.detachCount == 0)
    #expect(rig.vm.selectedContinueAction == nil)
    sender.releaseStart.signal()
    await start.value
    try await waitForAttachmentFixture { old.detachCount == 1 }
    // The episode that failed during the in-flight start was ineligible.
    #expect(rig.vm.selectedContinueAction == nil)
    try await rig.failRun(status: 502)
    await rig.vm.refreshNow()
    _ = try rig.availableAction()
}

@Test(arguments: [false, true]) @MainActor
func sideQuestionListenerStopsExactlyOnceOnAppStopOrQuit(blocking: Bool) async throws {
    let sender = SideQuestionTestSender()
    let rig = try ContinueRig(sender: sender)
    defer { rig.close() }
    await rig.refreshAndAttach()
    try await rig.waitForRoot(wireLiveID)
    let initial = try #require(rig.attach.handle())
    // No work: an ordinary navigation detaches immediately.
    rig.vm.select(ContinueRig.betaID)
    try await rig.waitForRoot(ContinueRig.betaLiveID)
    try await waitForAttachmentFixture { initial.detachCount == 1 }
    rig.vm.select(wireDurableID)
    try await rig.waitForRoot(wireLiveID)
    let retried = try #require(rig.attach.handle())
    await rig.vm.submitSideQuestion("Fixture question pending through retry")
    // A forced retry is not sidebar navigation, even with recorded work.
    rig.vm.retryAttach()
    try await rig.waitForRoot(wireLiveID)
    try await waitForAttachmentFixture { retried.detachCount == 1 }
    let retained = try #require(rig.attach.handle())
    let frames = try #require(rig.vm.rootFrameCoalescer)
    let runID = try #require(await sender.starts.last?.runId)
    rig.vm.select(ContinueRig.betaID)
    try await rig.waitForRoot(ContinueRig.betaLiveID)
    let foreground = try #require(rig.attach.handle(ContinueRig.betaLiveID))
    #expect(retained.detachCount == 0 && foreground.detachCount == 0)
    if blocking {
        let budget: TimeInterval = 0.5
        rig.vm.stopBlocking(detachTimeout: budget)
        // The root and retained handles share the original root budget.
        #expect(foreground.quitTimeouts == [budget / 2])
        #expect(retained.quitTimeouts == [budget / 2])
    } else {
        rig.vm.stop()
    }
    try await waitForAttachmentFixture { retained.detachCount == 1 && foreground.detachCount == 1 }
    try await deliverBTW([sideQuestionFrame("complete", runID: runID, liveID: wireLiveID)],
                         to: retained.event, through: frames)
    rig.vm.stop()
    #expect(initial.detachCount == 1 && retried.detachCount == 1)
    #expect(retained.detachCount == 1 && foreground.detachCount == 1)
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
    #expect(await sender.mainMessages.first == "Fake voice question")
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

private struct FakeStopFailure: Error {}

@Test @MainActor func sideQuestionFailedStopKeepsTheRunLiveAndShowsLaterOutput() async throws {
    let dir = try makeSideQuestionTestDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sender = SideQuestionTestSender()
    let vm = await makeVoiceViewModel(dir: dir, recorder: FakeVoiceRecorder(), transcriber: FakeVoiceTranscriber(),
                                      sender: sender, withVoiceInput: false, attacher: EmptyTranscriptAttacher())
    defer { vm.stop() }
    try #require(await waitForSideQuestion { vm.connectionState == .attached })
    await vm.submitSideQuestion("A fake side question")
    let runId = try #require(vm.sideQuestions.activeRunId)
    await sender.emit(runId: runId, answer: "Fake partial answer", status: .running)
    try #require(await waitForSideQuestion { vm.sideQuestions.turns.last?.answer == "Fake partial answer" })

    // The stop request fails; the run must stay live and show the failure.
    await sender.setAbortError(FakeStopFailure())
    await vm.abortSideQuestion()
    #expect(await sender.aborts == [runId])
    #expect(vm.sideQuestions.turns.last?.status == .running)
    #expect(vm.sideQuestions.isRunning)
    #expect(vm.sideQuestions.stopRequestError != nil)

    // Later output from the still-running question still applies.
    await sender.emit(runId: runId, answer: "Fake later answer", status: .running)
    try #require(await waitForSideQuestion { vm.sideQuestions.turns.last?.answer == "Fake later answer" })
    #expect(vm.sideQuestions.turns.last?.status == .running)

    // A terminal event settles the turn and clears the stop-request error.
    await sender.emit(runId: runId, answer: "Fake final answer", status: .complete)
    try #require(await waitForSideQuestion { vm.sideQuestions.turns.last?.status == .complete })
    #expect(vm.sideQuestions.turns.last?.answer == "Fake final answer")
    #expect(vm.sideQuestions.stopRequestError == nil)
}

@Test @MainActor func sideQuestionFailedStopCanBeRetried() async throws {
    let dir = try makeSideQuestionTestDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sender = SideQuestionTestSender()
    let vm = await makeVoiceViewModel(dir: dir, recorder: FakeVoiceRecorder(), transcriber: FakeVoiceTranscriber(),
                                      sender: sender, withVoiceInput: false, attacher: EmptyTranscriptAttacher())
    defer { vm.stop() }
    try #require(await waitForSideQuestion { vm.connectionState == .attached })
    await vm.submitSideQuestion("A fake side question")
    let runId = try #require(vm.sideQuestions.activeRunId)
    await sender.emit(runId: runId, answer: "Fake partial answer", status: .running)
    try #require(await waitForSideQuestion { vm.sideQuestions.turns.last?.answer == "Fake partial answer" })

    await sender.setAbortError(FakeStopFailure())
    await vm.abortSideQuestion()
    #expect(await sender.aborts == [runId])
    #expect(vm.sideQuestions.isRunning)

    // A later stop attempt succeeds and cancels the run.
    await sender.setAbortError(nil)
    await vm.abortSideQuestion()
    #expect(await sender.aborts == [runId, runId])
    try #require(await waitForSideQuestion { vm.sideQuestions.turns.last?.status == .cancelled })
    #expect(!vm.sideQuestions.isRunning)
    #expect(vm.sideQuestions.stopRequestError == nil)
}

@Test @MainActor func lateSideQuestionStopFailureDoesNotAffectTheNewRunAfterClear() async throws {
    let dir = try makeSideQuestionTestDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sender = SideQuestionTestSender()
    let vm = await makeVoiceViewModel(dir: dir, recorder: FakeVoiceRecorder(), transcriber: FakeVoiceTranscriber(),
                                      sender: sender, withVoiceInput: false, attacher: EmptyTranscriptAttacher())
    defer { vm.stop() }
    try #require(await waitForSideQuestion { vm.connectionState == .attached })
    await vm.submitSideQuestion("Fake question A")
    let first = try #require(vm.sideQuestions.activeRunId)
    await sender.emit(runId: first, answer: "Fake partial answer", status: .running)
    try #require(await waitForSideQuestion { vm.sideQuestions.turns.last?.answer == "Fake partial answer" })

    let gate = AsyncStream<Void>.makeStream()
    defer { gate.continuation.finish() }
    await sender.holdNextAbort(until: gate.stream)
    let stop = Task { await vm.abortSideQuestion() }
    try #require(await waitForSideQuestion { await sender.aborts == [first] })

    // Refuse Clear's best-effort abort too, leaving A's stream open.
    await sender.setAbortError(FakeStopFailure())
    await vm.clearSideQuestions()
    await vm.submitSideQuestion("Fake question B")
    let second = try #require(vm.sideQuestions.activeRunId)
    #expect(first != second)
    gate.continuation.finish()
    await stop.value
    #expect(vm.sideQuestions.turns == [.init(id: second, question: "Fake question B", status: .running)])
    #expect(vm.sideQuestions.stopRequestError == nil)

    // A's later stream failure is also stale; it cannot clear B's own notice.
    await vm.abortSideQuestion()
    let secondError = try #require(vm.sideQuestions.stopRequestError)
    await sender.closeStream(runId: first)
    #expect(!(await waitForSideQuestion { vm.sideQuestions.stopRequestError != secondError }))
    #expect(vm.sideQuestions.activeRunId == second)
    #expect(vm.sideQuestions.turns.last?.status == .running)
    await sender.emit(runId: second, answer: "Fake final answer", status: .complete)
}

@Test @MainActor func pendingSideQuestionStopFailureFollowsTheRunAcrossProvisionalRekey() async throws {
    let dir = try makeSideQuestionTestDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let liveID = "fake-provisional-live"
    let durableID = "fake-confirmed-session"
    let lister = FakeVoiceLister()
    let sender = SideQuestionTestSender()
    let vm = await makeVoiceViewModel(
        dir: dir, recorder: FakeVoiceRecorder(), transcriber: FakeVoiceTranscriber(), sender: sender,
        withVoiceInput: false, attacher: EmptyTranscriptAttacher(), lister: lister,
        creator: ProvisionalSideQuestionCreator(liveID: liveID)
    )
    defer { vm.stop() }
    try #require(await vm.createSession(cwd: dir.path, modelSpec: nil))
    #expect(vm.selectedEntry?.sessionId == liveID)
    await vm.submitSideQuestion("A fake side question")
    let runId = try #require(vm.sideQuestions.activeRunId)

    let gate = AsyncStream<Void>.makeStream()
    defer { gate.continuation.finish() }
    await sender.holdNextAbort(until: gate.stream)
    let stop = Task { await vm.abortSideQuestion() }
    try #require(await waitForSideQuestion { await sender.aborts == [runId] })

    lister.setSessions([DaemonSessionInfo(activeSessionId: liveID, sessionId: durableID, hasLiveWorker: true)])
    await vm.refreshNow()
    #expect(vm.selectedKey == durableID)
    #expect(vm.sideQuestions.activeRunId == runId)
    await sender.setAbortError(FakeStopFailure())
    gate.continuation.finish()
    await stop.value
    #expect(vm.sideQuestions.activeRunId == runId)
    #expect(vm.sideQuestions.turns.last?.status == .running)
    #expect(vm.sideQuestions.stopRequestError != nil)
    await sender.emit(runId: runId, answer: "Fake final answer", status: .complete)
}

@Test @MainActor func deferredSideQuestionStopNoticePreservesTheAnswerUntilSettlement() async throws {
    let dir = try makeSideQuestionTestDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sender = SideQuestionTestSender()
    let vm = await makeVoiceViewModel(dir: dir, recorder: FakeVoiceRecorder(), transcriber: FakeVoiceTranscriber(),
                                      sender: sender, withVoiceInput: false, attacher: EmptyTranscriptAttacher())
    defer { vm.stop() }
    try #require(await waitForSideQuestion { vm.connectionState == .attached })
    await vm.submitSideQuestion("A fake side question")
    let runId = try #require(vm.sideQuestions.activeRunId)
    let answer = "Fake partial answer"
    await sender.emit(runId: runId, answer: answer, status: .running)
    try #require(await waitForSideQuestion { vm.sideQuestions.turns.last?.answer == answer })
    let running = try #require(vm.sideQuestions.turns.last)
    #expect(running.status == .running)

    let notice = "Fake stop failure"
    await sender.emit(runId: runId, answer: "", status: .running, errorMessage: notice)
    try #require(await waitForSideQuestion { vm.sideQuestions.stopRequestError == notice })
    #expect(vm.sideQuestions.turns.last == running)
    #expect(vm.sideQuestions.activeRunId == runId)
    await sender.emit(runId: runId, answer: "Fake final answer", status: .complete)
    try #require(await waitForSideQuestion { vm.sideQuestions.turns.last?.status == .complete })
    #expect(vm.sideQuestions.stopRequestError == nil)
}

@Test @MainActor func sideQuestionSuccessfulStopCancelsCleanly() async throws {
    let dir = try makeSideQuestionTestDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sender = SideQuestionTestSender()
    let vm = await makeVoiceViewModel(dir: dir, recorder: FakeVoiceRecorder(), transcriber: FakeVoiceTranscriber(),
                                      sender: sender, withVoiceInput: false, attacher: EmptyTranscriptAttacher())
    defer { vm.stop() }
    try #require(await waitForSideQuestion { vm.connectionState == .attached })
    await vm.submitSideQuestion("A fake side question")
    let runId = try #require(vm.sideQuestions.activeRunId)
    await sender.emit(runId: runId, answer: "Fake partial answer", status: .running)
    try #require(await waitForSideQuestion { vm.sideQuestions.turns.last?.answer == "Fake partial answer" })

    await vm.abortSideQuestion()
    #expect(await sender.aborts == [runId])
    try #require(await waitForSideQuestion { vm.sideQuestions.turns.last?.status == .cancelled })
    #expect(!vm.sideQuestions.isRunning)
    #expect(vm.sideQuestions.stopRequestError == nil)
}
