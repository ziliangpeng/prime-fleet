import Foundation
import Testing
@testable import FleetCore

@MainActor
@Suite(.timeLimit(.minutes(1))) struct ContinueTransportTests {
    @Test func liveListPrecedesOneShotPromptOnTheSendingConnection() async throws {
        let rows = [wireRoot(), wireRoot([
            "activeSessionId": .string("fake-live-beta"), "sessionId": .string("fake-session-beta"),
        ])]
        let daemon = try RebirthWireFixture(holdList: true, daemonRows: rows, promptReply: .hold)
        defer { daemon.stop() }
        let boundary = ContinuousClock.now
        let gate = ContinueTestGate()
        let task = Task {
            await daemon.sender.sendContinue(activeSessionId: wireLiveID, message: continueTestMessage) { sample, dispatch in
                gate.sample = sample
                let submitted = dispatch()
                let duplicate = dispatch()
                #expect(submitted)
                #expect(!duplicate)
                // Once handed off, the receipt wins over the callback's return value.
                return false
            }
        }
        defer {
            daemon.listRelease.signal()
            daemon.promptRelease.signal()
        }
        await daemon.listEntered.wait()
        let listArrival = ContinuousClock.now
        #expect(gate.sample == nil)
        #expect(daemon.commands == [.object(["type": .string("list"), "all": .bool(false)])])
        daemon.listRelease.signal()

        await daemon.promptEntered.wait()
        let sample = try #require(gate.sample)
        #expect(sample.rows == rows)
        #expect(sample.startedAt >= boundary)
        #expect(sample.startedAt <= listArrival)
        #expect(daemon.commands == [
            .object(["type": .string("list"), "all": .bool(false)]),
            .object([
                "type": .string("prompt"), "activeSessionId": .string(wireLiveID),
                "message": .string(continueTestMessage), "streamingBehavior": .string("followUp"),
                "queueIfBusy": .bool(true),
            ]),
        ])
        daemon.promptRelease.signal()
        #expect(await task.value == .accepted)
        #expect(daemon.commandTypes == ["list", "prompt"])
    }

    @Test(arguments: [HeldFrame.hello, .list])
    func eligibilityCanCloseBeforeHandoff(_ heldFrame: HeldFrame) async throws {
        let daemon = try RebirthWireFixture(holdHello: heldFrame == .hello, holdList: heldFrame == .list)
        defer { daemon.stop() }
        let gate = ContinueTestGate()
        let task = Task {
            await daemon.sender.sendContinue(activeSessionId: wireLiveID, message: continueTestMessage) { sample, dispatch in
                gate.sample = sample
                // Deliberately return true without using dispatch when closed.
                return gate.open ? dispatch() : true
            }
        }
        if heldFrame == .hello {
            await daemon.helloEntered.wait()
            #expect(daemon.commands.isEmpty)
        } else {
            await daemon.listEntered.wait()
            #expect(daemon.commandTypes == ["list"])
        }
        #expect(gate.sample == nil)
        gate.open = false
        daemon.helloRelease.signal()
        daemon.listRelease.signal()
        #expect(await task.value == .preAdmission)
        #expect(gate.sample != nil)
        #expect(daemon.commandTypes == ["list"])
    }

    @Test func badHelloNeverIssuesList() async throws {
        let daemon = try RebirthWireFixture(greeting: "")
        defer { daemon.stop() }
        let outcome = await daemon.sender.sendContinue(activeSessionId: wireLiveID, message: continueTestMessage) { _, _ in
            Issue.record("Admission ran before hello.")
            return false
        }
        #expect(outcome == .preHandshake)
        #expect(daemon.commands.isEmpty)
    }

    @Test(arguments: [RebirthWireFixture.ListReply.wrongCommand, .wrongID, .badShape, .typeless, .contradictory, .disconnect])
    func listMustBeSuccessfulExplicitWellShapedAndCorrelated(_ reply: RebirthWireFixture.ListReply) async throws {
        let daemon = try RebirthWireFixture(listReply: reply)
        defer { daemon.stop() }
        let outcome = await daemon.sender.sendContinue(activeSessionId: wireLiveID, message: continueTestMessage) { _, _ in
            Issue.record("Admission ran on an invalid list reply.")
            return false
        }
        #expect(outcome == .preAdmission)
        #expect(daemon.commandTypes == ["list"])
        #expect(daemon.commands.first?["all"] == .bool(false))
    }

    @Test(arguments: [
        RebirthWireFixture.PromptReply.noSession, .updateRestarting, .workerOverloaded,
        .wrongSession, .unknownCode, .wrongCommand, .wrongID, .typeless, .contradictory, .disconnect,
    ])
    func onlyProvenNonAdmissionIsARefusal(_ reply: RebirthWireFixture.PromptReply) async throws {
        let daemon = try RebirthWireFixture(promptReply: reply)
        defer { daemon.stop() }
        let outcome = await daemon.sender.sendContinue(activeSessionId: wireLiveID, message: continueTestMessage) { _, dispatch in
            dispatch()
        }
        switch reply {
        case .noSession, .updateRestarting, .workerOverloaded:
            #expect(outcome == .daemonRefusal)
        default:
            #expect(outcome == .postDispatchUnknown)
        }
        #expect(daemon.commandTypes == ["list", "prompt"])
    }

    @Test(arguments: ["list", "prompt"])
    func successWithErrorInfoIsNotProof(_ command: String) async throws {
        let daemon = try ContradictorySuccessDaemon(command: command)
        defer { daemon.stop() }
        let outcome = await DaemonSessionSender(socketPath: daemon.socketPath).sendContinue(
            activeSessionId: wireLiveID, message: continueTestMessage
        ) { _, dispatch in
            #expect(command == "prompt")
            return dispatch()
        }
        #expect(outcome == (command == "list" ? .preAdmission : .postDispatchUnknown))
    }

    @Test func ordinaryDispatchObserverRunsAfterHelloAndBeforePrompt() async throws {
        let daemon = try RebirthWireFixture(holdHello: true, promptReply: .hold)
        defer { daemon.stop() }
        let gate = ContinueTestGate()
        let task = Task {
            try await daemon.sender.sendObservingDispatch(activeSessionId: wireLiveID, message: "Fake ordinary input.", mode: .steer) {
                #expect(daemon.commands.isEmpty)
                gate.open = false
            }
        }
        defer {
            daemon.helloRelease.signal()
            daemon.promptRelease.signal()
        }
        await daemon.helloEntered.wait()
        #expect(gate.open)
        daemon.helloRelease.signal()
        await daemon.promptEntered.wait()
        #expect(!gate.open)
        #expect(daemon.commandTypes == ["prompt"])
        #expect(daemon.commands.first?["streamingBehavior"] == .string("steer"))
        daemon.promptRelease.signal()
        try await task.value
    }

    @Test func cancellationAfterHandoffCannotProveNonAdmission() async throws {
        let daemon = try RebirthWireFixture(promptReply: .hold)
        defer { daemon.stop() }
        let task = Task {
            await daemon.sender.sendContinue(activeSessionId: wireLiveID, message: continueTestMessage) { _, dispatch in
                dispatch()
            }
        }
        defer { daemon.promptRelease.signal() }
        await daemon.promptEntered.wait()
        task.cancel()
        #expect(await task.value == .postDispatchUnknown)
        #expect(daemon.commandTypes == ["list", "prompt"])
    }
}

private let continueTestMessage = "[agent-effort: interactive]\nContinue from where you left off."

@MainActor private final class ContinueTestGate {
    var open = true
    var sample: ContinueListSample?
}

private final class ContradictorySuccessDaemon: FakeSocketDaemon, @unchecked Sendable {
    private let command: String

    init(command: String) throws {
        self.command = command
        try super.init(pathPrefix: "pf-continue")
    }

    override func handle(line: String, fd: Int32) {
        guard let envelope = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)),
              let id = envelope["id"], let command = envelope.at("command", "type")?.stringValue
        else { return }
        var response: [String: JSONValue] = [
            "type": .string("response"), "id": id, "command": .string(command), "success": .bool(true),
        ]
        if command == "list" { response["data"] = .object(["sessions": .array([wireRoot()])]) }
        if command == self.command { response["errorInfo"] = .object(["code": .string("worker_overloaded")]) }
        if let encoded = try? JSONEncoder().encode(JSONValue.object(response)) {
            writeAll(fd, String(decoding: encoded, as: UTF8.self) + "\n")
        }
    }
}
