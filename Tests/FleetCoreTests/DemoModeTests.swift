import Foundation
import Testing
@testable import FleetCore

@Suite(.timeLimit(.minutes(1)))
struct DemoModeTests {
    private let alpha = "fake-session-alpha"
    private let beta = "fake-session-beta"
    private let question = "What does the fake table show?"
    private let firstAnswer = "Ask @bot-alpha about"
    private let secondAnswer = "Ask @bot-alpha about the fake table.\n\nThen ping"
    private let finalAnswer = """
        Ask @bot-alpha about the fake table.

        ## From @bot-beta

        | Bot |
        | --- |
        | @bot-gamma |

        See [example](https://example.com).
        """

    @Test func sideQuestionCompletesAndAcceptsPreviousTurns() async throws {
        let server = try DemoDaemonServer()
        defer { server.stop() }
        let sender = DaemonSessionSender(socketPath: server.socketPath, handshakeTimeout: 2, requestTimeout: 2)
        let events = try await sender.startSideQuestion(activeSessionId: alpha, sideQuestionId: "fake-complete",
            question: question, previousTurns: [.init(question: "Earlier fake question", answer: "Earlier fake answer")])
        var stream = events.makeAsyncIterator()
        let statuses: [SideQuestionStatus] = [.running, .running, .complete]
        let answers = [firstAnswer, secondAnswer, finalAnswer]
        for (status, answer) in zip(statuses, answers) {
            let turn = try #require(try await stream.next())
            #expect(turn == .init(id: "fake-complete", question: question, answer: answer, status: status))
        }
        #expect(try await stream.next() == nil)
        let writes = try #require(server.recordedSideQuestionWrites()["fake-complete"])
        #expect(writes.map(\.status) == statuses.map(\.rawValue))
        #expect(writes.map(\.answer) == answers)
    }

    @Test func sideQuestionAbortKeepsLastWrittenPartialAndNoLaterFrames() async throws {
        let server = try DemoDaemonServer()
        defer { server.stop() }
        let sender = DaemonSessionSender(socketPath: server.socketPath, handshakeTimeout: 2, requestTimeout: 2)
        let runId = "fake-abort"
        let events = try await sender.startSideQuestion(activeSessionId: alpha, sideQuestionId: runId,
                                                        question: question, previousTurns: [])
        let deadline = ContinuousClock.now + .seconds(2)
        var stream = events.makeAsyncIterator()
        let first = try #require(try await stream.next())
        #expect(first.status == .running)
        #expect(first.answer == firstAnswer)
        try await sender.abortSideQuestion(activeSessionId: alpha, sideQuestionId: runId)
        let terminal = try #require(try await stream.next())
        #expect(terminal.status == .cancelled)
        #expect(terminal.answer == firstAnswer)
        #expect(try await stream.next() == nil)

        // The sender closes on a terminal frame; only the server log can
        // prove it didn't successfully write extra frames later.
        try await ContinuousClock().sleep(until: deadline)
        let writes = try #require(server.recordedSideQuestionWrites()[runId])
        #expect(writes.map(\.status) == ["running", "cancelled"])
        #expect(writes.map(\.answer) == [firstAnswer, firstAnswer])
    }

    @Test func disconnectedSideQuestionDoesNotWriteToReplacementClient() async throws {
        let server = try DemoDaemonServer()
        defer { server.stop() }
        let runId = "fake-disconnected"
        let oldClient = DaemonClient(socketPath: server.socketPath)
        let (oldEvents, oldSink) = AsyncStream<SideQuestionTurn>.makeStream()
        try oldClient.connect(timeout: 2, onEvent: { frame in
            if let turn = frame.sideQuestionTurn { oldSink.yield(turn) }
        })
        defer { oldClient.disconnect() }
        _ = try await oldClient.attach(activeSessionId: alpha, timeout: 2)
        let oldFD = try #require(server.connectedClientFDs().first)
        _ = try await oldClient.request(.startSideQuestion(activeSessionId: alpha, sideQuestionId: runId,
                                                           question: question, previousTurns: []), timeout: 2)
        var oldStream = oldEvents.makeAsyncIterator()
        let first = try #require(await oldStream.next())
        #expect(first.status == .running)
        #expect(first.answer == firstAnswer)
        oldClient.disconnect()
        try await waitForDisconnect(server)

        // Client and server run in the same process. Ordinarily accept() takes
        // the freed server fd. Retry in case another parallel test allocates it.
        let observed = DemoEventLog()
        var replacements: [DaemonClient] = []
        defer { for client in replacements { client.disconnect() } }
        // A focused run can require exact reuse. Parallel tests may take the
        // freed descriptor for themselves, so the full suite checks the new
        // connection even when accept() assigns a different fd.
        let requireReuse = ProcessInfo.processInfo.environment["PRIME_FLEET_TEST_REQUIRE_DEMO_FD_REUSE"] == "1"
        for _ in 0..<(requireReuse ? 8 : 1) {
            let replacement = DaemonClient(socketPath: server.socketPath)
            replacements.append(replacement)
            try replacement.connect(timeout: 2, onEvent: { observed.record($0) })
            _ = try await replacement.attach(activeSessionId: alpha, timeout: 2)
            if server.connectedClientFDs().contains(oldFD) { break }
        }
        if requireReuse {
            #expect(server.connectedClientFDs().contains(oldFD), "Expected the fake server's fd to be reused")
        }

        // A marker observed after the old run's deadline also drains every
        // earlier frame on the replacement sockets' reader threads.
        try await Task.sleep(for: .milliseconds(1400))
        server.pushEvent(activeSessionId: alpha, event: .object(["type": .string("demo_marker")]))
        let markerCount = replacements.count
        try await waitUntil { observed.frames.filter { $0.sessionEventType == "demo_marker" }.count == markerCount }
        #expect(observed.frames.compactMap(\.sideQuestionTurn).isEmpty)
        let writes = try #require(server.recordedSideQuestionWrites()[runId])
        #expect(writes.map(\.status) == ["running"])
        #expect(writes.map(\.answer) == [firstAnswer])
    }

    @Test func secondAttachmentDoesNotStartAnotherDemoLiveStream() async throws {
        let server = try DemoDaemonServer(enablePeriodicDemoEvents: true)
        defer { server.stop() }
        let primary = DaemonClient(socketPath: server.socketPath)
        let second = DaemonClient(socketPath: server.socketPath)
        defer {
            second.disconnect()
            primary.disconnect()
        }
        let observed = DemoEventLog()
        try primary.connect(timeout: 2, onEvent: { observed.record($0) })
        _ = try await primary.attach(activeSessionId: beta, timeout: 2)
        try second.connect(timeout: 2)
        _ = try await second.attach(activeSessionId: beta, timeout: 2)
        #expect(server.recordedAttachCursors().count == 2)

        try await waitUntil(timeout: .seconds(6)) { observed.frames.contains { $0.sessionEventType == "message_end" } }
        // Both duplicate updates would already be due before the first end
        // frame. The marker gives the reader a chance to process them all.
        server.pushEvent(activeSessionId: beta, event: .object(["type": .string("demo_marker")]))
        try await waitUntil { observed.frames.contains { $0.sessionEventType == "demo_marker" } }
        let reply = observed.frames.filter { ["message_update", "message_end"].contains($0.sessionEventType ?? "") }
        #expect(reply.compactMap(\.sessionEventType) == ["message_update", "message_update", "message_end"])
        #expect(reply.compactMap { $0.value["event"]?["message"]?["content"]?.arrayValue?.first?["text"]?.stringValue }
                == ["Handing off to @bot-alpha", "Handing off to @bot-alpha.\n\nNext step",
                    "Handing off to @bot-alpha.\n\nNext step"])
    }

    private func waitForDisconnect(_ server: DemoDaemonServer) async throws {
        try await waitUntil { server.connectedClientFDs().isEmpty }
    }

    private func waitUntil(timeout: Duration = .seconds(2), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }
}

private final class DemoEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [DaemonEventFrame] = []

    var frames: [DaemonEventFrame] { lock.withLock { storage } }

    func record(_ frame: DaemonEventFrame) {
        lock.withLock { storage.append(frame) }
    }
}
