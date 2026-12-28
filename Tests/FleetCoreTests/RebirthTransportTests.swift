import Darwin
import Foundation
import Testing
@testable import FleetCore

enum HeldFrame: Sendable { case hello, list }

@MainActor @Suite(.timeLimit(.minutes(1))) struct RebirthTransportTests {
    @Test(arguments: [HeldFrame.hello, .list])
    func doesNotDispatchAfterEligibilityChangesInFlight(_ frame: HeldFrame) async throws {
        let daemon = try RebirthWireFixture(holdHello: frame == .hello, holdList: frame == .list)
        defer { daemon.stop() }
        let rosterURL = try RebirthWireFixture.temporaryRoster()
        defer { try? FileManager.default.removeItem(at: rosterURL) }
        let gate = TestAdmission()
        let task = Task {
            await daemon.sender.sendRebirth(activeSessionId: wireLiveID, message: "Fake request.", fleetFile: FleetFile(url: rosterURL)) {
                proof, dispatch in
                gate.evaluate(proof, dispatch)
            }
        }
        if frame == .hello {
            await daemon.helloEntered.wait()
            #expect(daemon.commands.isEmpty)
        } else {
            await daemon.listEntered.wait()
            #expect(daemon.commandTypes == ["list"])
        }
        #expect(gate.calls == 0)
        gate.open = false
        daemon.helloRelease.signal()
        daemon.listRelease.signal()
        #expect(await task.value == .preAdmission)
        #expect(gate.calls == 1)
        #expect(daemon.commandTypes == ["list"])
    }

    @Test func listIsFollowedByFreshFleetRead() async throws {
        let daemon = try RebirthWireFixture(holdList: true)
        defer { daemon.stop() }
        let url = try RebirthWireFixture.temporaryRoster()
        defer { try? FileManager.default.removeItem(at: url) }
        let task = Task {
            await daemon.sender.sendRebirth(activeSessionId: wireLiveID, message: "Fake request.", fleetFile: FleetFile(url: url)) {
                proof, dispatch in
                guard idleRoot(proof) != nil else { return false }
                return dispatch()
            }
        }
        await daemon.listEntered.wait()
        defer { daemon.listRelease.signal() }
        try RebirthWireFixture.writeRoster(rows: [], to: url)
        daemon.listRelease.signal()
        #expect(await task.value == .preAdmission)
        #expect(daemon.commandTypes == ["list"])
    }

    @Test func synchronousHandoffDoesNotWaitForSocketResponseAndIsOneShot() async throws {
        let daemon = try RebirthWireFixture(promptReply: .hold)
        defer { daemon.stop() }
        let url = try RebirthWireFixture.temporaryRoster()
        defer { try? FileManager.default.removeItem(at: url) }
        let original = try Data(contentsOf: url)
        let gate = TestAdmission()
        let message = "Fake request."
        let task = Task {
            await daemon.sender.sendRebirth(activeSessionId: wireLiveID, message: message, fleetFile: FleetFile(url: url)) {
                proof, dispatch in
                let submitted = gate.evaluate(proof, dispatch)
                #expect(submitted)
                let duplicate = dispatch()
                #expect(!duplicate) // same closure, still only one wire prompt
                // Deliberately return false after handing off: the receipt,
                // not an unrelated return value, determines the send phase.
                return false
            }
        }
        await daemon.promptEntered.wait()
        defer { daemon.promptRelease.signal() }
        #expect(gate.calls == 1)
        #expect(daemon.commandTypes == ["list", "prompt"])
        let prompt = try #require(daemon.commands.last)
        #expect(prompt["activeSessionId"] == .string(wireLiveID))
        #expect(prompt["message"] == .string(message))
        #expect(prompt["streamingBehavior"] == .string("followUp"))
        #expect(prompt["queueIfBusy"] == .bool(true))
        #expect(daemon.commands.first?["all"] == .bool(true))
        daemon.promptRelease.signal()
        #expect(await task.value == .accepted)
        #expect(daemon.commandTypes == ["list", "prompt"])
        #expect(try Data(contentsOf: url) == original)
    }

    @Test func gateCannotReportAnUnsubmittedPromptAsDispatched() async throws {
        let daemon = try RebirthWireFixture()
        defer { daemon.stop() }
        let url = try RebirthWireFixture.temporaryRoster()
        defer { try? FileManager.default.removeItem(at: url) }
        let outcome = await daemon.sender.sendRebirth(
            activeSessionId: wireLiveID, message: "Fake request.", fleetFile: FleetFile(url: url)
        ) { _, _ in true }
        #expect(outcome == .preAdmission)
        #expect(daemon.commandTypes == ["list"])
    }

    @Test func sameConnectionErrorBeforeAndAfterPromptHasDifferentMeaning() async throws {
        let url = try RebirthWireFixture.temporaryRoster()
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FleetFile(url: url)
        let notConnected = try RebirthWireFixture(holdHello: true, greeting: "")
        defer { notConnected.stop() }
        let connection = Task {
            await notConnected.sender.sendRebirth(activeSessionId: wireLiveID, message: "Fake request.", fleetFile: file) { _, _ in
                Issue.record("Admission ran without a greeting")
                return false
            }
        }
        await notConnected.helloEntered.wait()
        notConnected.helloRelease.signal()
        #expect(await connection.value == .preHandshake)
        #expect(notConnected.commands.isEmpty)
        let noList = try RebirthWireFixture(listReply: .disconnect)
        defer { noList.stop() }
        let preAdmission = await noList.sender.sendRebirth(activeSessionId: wireLiveID, message: "Fake request.", fleetFile: file) { _, _ in
            Issue.record("Admission ran without a list response")
            return false
        }
        #expect(preAdmission == .preAdmission)
        #expect(noList.commandTypes == ["list"])
        let disconnected = try RebirthWireFixture(promptReply: .disconnect)
        defer { disconnected.stop() }
        let afterWrite = await disconnected.sender.sendRebirth(activeSessionId: wireLiveID, message: "Fake request.", fleetFile: file) { _, dispatch in
            dispatch()
        }
        #expect(afterWrite == .postDispatchUnknown)
        #expect(disconnected.commandTypes == ["list", "prompt"])
    }

    @Test(arguments: [RebirthWireFixture.ListReply.wrongCommand, .wrongID, .badShape, .typeless, .contradictory])
    func malformedListCannotAuthorizeAnyHandoff(_ reply: RebirthWireFixture.ListReply) async throws {
        let daemon = try RebirthWireFixture(listReply: reply)
        defer { daemon.stop() }
        let url = try RebirthWireFixture.temporaryRoster()
        defer { try? FileManager.default.removeItem(at: url) }
        let phase = await daemon.sender.sendRebirth(activeSessionId: wireLiveID, message: "Fake request.", fleetFile: FleetFile(url: url)) { _, _ in
            Issue.record("Admission ran with an invalid list frame")
            return false
        }
        #expect(phase == .preAdmission)
        #expect(daemon.commandTypes == ["list"])
    }

    @Test(arguments: [
        RebirthWireFixture.PromptReply.noSession, .noSessionWithID, .unknownActiveSession,
        .updateRestarting, .workerOverloaded, .wrongSession, .unknownError, .unknownCode,
        .untypedUpdateRestarting, .malformedCode, .wrongCommand, .wrongID, .typeless, .contradictory, .typedWithData,
    ])
    func promptReplyMustCorrelateAndExplicitlyRefuseAdmission(_ reply: RebirthWireFixture.PromptReply) async throws {
        let daemon = try RebirthWireFixture(promptReply: reply)
        defer { daemon.stop() }
        let url = try RebirthWireFixture.temporaryRoster()
        defer { try? FileManager.default.removeItem(at: url) }
        let phase = await daemon.sender.sendRebirth(activeSessionId: wireLiveID, message: "Fake request.", fleetFile: FleetFile(url: url)) { _, dispatch in
            dispatch()
        }
        switch reply {
        case .noSession, .noSessionWithID, .unknownActiveSession, .updateRestarting, .workerOverloaded:
            #expect(phase == .daemonRefusal)
        default:
            #expect(phase == .postDispatchUnknown)
        }
        #expect(daemon.commandTypes == ["list", "prompt"])
    }
}

@MainActor private final class TestAdmission {
    var open = true
    var calls = 0

    func evaluate(_ proof: RebirthEvidence, _ dispatch: () -> Bool) -> Bool {
        calls += 1
        guard open, idleRoot(proof) != nil else { return false }
        return dispatch()
    }
}

let wireBotName = "bot-alpha"
let wireDurableID = "fake-session-alpha"
let wireLiveID = "fake-live-alpha"
let wireRootFile = "/tmp/fake-root-alpha.jsonl"
let wireFleetRow: JSONValue = .object(["name": .string(wireBotName), "sessionId": .string(wireDurableID), "status": .string("active")])

func idleRoot(_ evidence: RebirthEvidence) -> DaemonSessionInfo? {
    evidence.idleRoot(name: wireBotName, sessionId: wireDurableID, activeSessionId: wireLiveID)
}

func wireRoot(_ overrides: [String: JSONValue?] = [:]) -> JSONValue {
    var row: [String: JSONValue] = [
        "activeSessionId": .string(wireLiveID), "sessionId": .string(wireDurableID), "sessionName": .string(wireBotName),
        "rlmDepth": .int(0), "sessionFile": .string(wireRootFile), "lifecycle": .string("live"),
        "activity": .string("idle"), "workerState": .string("ready"), "workerInstanceId": .string("fake-instance-1"),
        "isSessionActive": .bool(false), "isStreaming": .bool(false), "isRunningTools": .bool(false), "isBashRunning": .bool(false),
        "isCompacting": .bool(false), "isQuotaParked": .bool(false), "hasRunningSubagents": .bool(false),
        "sessionActions": .object(["queuedCount": .int(0), "steering": .array([]), "followUps": .array([])]),
    ]
    for (key, value) in overrides { row[key] = value }
    return .object(row)
}

// Fields consumed by the guard, in the AgentConnectionState / SessionSummary
// envelopes used by the Rust attach producer. State deliberately has no status.
func realRebirthAttachHeader(activeID: String, durableID: String, name: String?,
                             working: Bool = false, replayBusy: Bool = false, instanceID: String? = "fake-instance-1") -> JSONValue {
    let actions = JSONValue.object([
        "queuedCount": .int(replayBusy ? 1 : 0), "steering": .array([]),
        "followUps": .array(replayBusy ? [.string("Fixture queued reply")] : []),
    ])
    let path = activeID == "live-beta" ? "/tmp/fake-beta.jsonl" : "/tmp/fake-alpha.jsonl"
    let state: [String: JSONValue] = [
        "activeSessionId": .string(activeID), "sessionId": .string(durableID),
        "sessionName": .string(name), "sessionFile": .string(path),
        "isStreaming": .bool(working), "isCompacting": .bool(replayBusy),
        "isBashRunning": .bool(false), "sessionActions": actions,
    ]
    let summary = wireRoot([
        "activeSessionId": .string(activeID), "sessionId": .string(durableID), "sessionName": .string(name),
        "activity": .string(working ? "working" : "idle"), "isSessionActive": .bool(working || replayBusy),
        "workerInstanceId": instanceID.map(JSONValue.string), "sessionFile": .string(path),
        "isStreaming": .bool(working), "isCompacting": .bool(replayBusy), "sessionActions": actions,
    ])
    return .object(["activeSessionId": .string(activeID), "state": .object(state), "summary": summary])
}

final class RebirthWireFixture: FakeSocketDaemon, @unchecked Sendable {
    enum ListReply: Sendable { case ok, wrongCommand, wrongID, badShape, typeless, contradictory, disconnect }
    enum PromptReply: Sendable {
        case ok, hold, noSession, noSessionWithID, unknownActiveSession, updateRestarting, workerOverloaded
        case wrongSession, unknownError, unknownCode, untypedUpdateRestarting, malformedCode
        case wrongCommand, wrongID, typeless, contradictory, typedWithData, disconnect
    }

    enum SideQuestionReply: Sendable { case ok, typelessRefusal, malformedErrorRefusal }

    let helloEntered = RebirthTestSignal()
    let listEntered = RebirthTestSignal()
    let promptEntered = RebirthTestSignal()
    let helloRelease = DispatchSemaphore(value: 0)
    let listRelease = DispatchSemaphore(value: 0)
    let promptRelease = DispatchSemaphore(value: 0)
    private let holdHello: Bool
    private let holdList: Bool
    private let greeting: String?
    private let daemonRows: [JSONValue]
    private let listReply: ListReply
    private let promptReply: PromptReply
    private let sideQuestionReply: SideQuestionReply
    private let attachData: JSONValue
    private let lock = NSLock()
    private var received: [JSONValue] = []

    init(holdHello: Bool = false, holdList: Bool = false, greeting: String? = nil,
         daemonRows: [JSONValue] = [wireRoot()], listReply: ListReply = .ok, promptReply: PromptReply = .ok,
         attachData: JSONValue = .object([:]), sideQuestionReply: SideQuestionReply = .ok) throws {
        self.holdHello = holdHello
        self.holdList = holdList
        self.greeting = greeting
        self.daemonRows = daemonRows
        self.listReply = listReply
        self.promptReply = promptReply
        self.sideQuestionReply = sideQuestionReply
        self.attachData = attachData
        try super.init(pathPrefix: "pf-rebirth")
    }

    var sender: DaemonSessionSender {
        // A held frame may wait as long as the test. Short client deadlines
        // can expire before the test actor gets to release the wire response.
        DaemonSessionSender(socketPath: socketPath, handshakeTimeout: 60, requestTimeout: 60)
    }

    override func stop() {
        // Unblock any held frame if the test exits before releasing it.
        helloRelease.signal()
        listRelease.signal()
        promptRelease.signal()
        super.stop()
    }

    var commands: [JSONValue] { lock.withLock { received } }
    var commandTypes: [String] { commands.compactMap { $0["type"]?.stringValue } }

    override func helloLine() -> String {
        helloEntered.signal()
        if holdHello { helloRelease.wait() }
        return greeting ?? super.helloLine()
    }

    override func afterGreeting(fd: Int32) {
        if greeting?.isEmpty == true { shutdown(fd, SHUT_RDWR) }
    }

    override func handle(line: String, fd: Int32) {
        guard let frame = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)),
            let id = frame["id"], let command = frame["command"], let type = command["type"]?.stringValue
        else { return }
        lock.withLock { received.append(command) }
        var response: [String: JSONValue] = ["type": .string("response"), "id": id, "command": .string(type), "success": .bool(true)]
        switch type {
        case "attach":
            response["data"] = attachData
        case "list":
            listEntered.signal()
            if holdList { listRelease.wait() }
            response["data"] = .object(["sessions": .array(daemonRows)])
            switch listReply {
            case .ok: break
            case .wrongCommand: response["command"] = .string("get_state")
            case .wrongID: response["id"] = .string("fake-unrelated-envelope")
            case .badShape: response["data"] = .object(["sessions": .object([:])])
            case .typeless: response["type"] = nil
            case .contradictory: response["error"] = .string("Fake error.")
            case .disconnect: shutdown(fd, SHUT_RDWR); return
            }
        case "start_side_question":
            switch sideQuestionReply {
            case .ok: break
            case .typelessRefusal:
                response["type"] = nil
                response["success"] = .bool(false)
                response["error"] = .string("Fixture start refused.")
            case .malformedErrorRefusal:
                response["success"] = .bool(false)
                response["error"] = .object(["detail": .string("Fixture start refused.")])
            }
        case "abort_side_question":
            if sideQuestionReply != .ok { return } // No ACK for an unexpected cleanup RPC.
        case "prompt":
            promptEntered.signal()
            let selector = command["activeSessionId"]?.stringValue ?? ""
            switch promptReply {
            case .ok: break
            case .hold: promptRelease.wait()
            case .noSession:
                response["success"] = .bool(false)
                response["error"] = .string("no such session")
            case .noSessionWithID:
                response["success"] = .bool(false)
                response["error"] = .string("no such session: \(wireLiveID)")
            case .unknownActiveSession:
                response["success"] = .bool(false)
                response["error"] = .string("Unknown active session: \(selector)")
            case .updateRestarting, .untypedUpdateRestarting, .malformedCode, .wrongCommand, .wrongID, .typeless, .typedWithData:
                response["success"] = .bool(false)
                response["error"] = .string("Daemon is preparing an update restart")
                response["errorInfo"] = .object(["code": .string("update_restarting")])
                switch promptReply {
                case .untypedUpdateRestarting: response["errorInfo"] = nil
                case .malformedCode: response["errorInfo"] = .object(["code": .int(1)])
                case .wrongCommand: response["command"] = .string("steer")
                case .wrongID: response["id"] = .string("fake-unrelated-envelope")
                case .typeless: response["type"] = nil
                case .typedWithData: response["data"] = .object([:])
                default: break
                }
            case .workerOverloaded:
                response["success"] = .bool(false)
                response["error"] = .string("Session worker \(wireLiveID) is overloaded; retry later")
                response["errorInfo"] = .object(["code": .string("worker_overloaded")])
            case .wrongSession:
                response["success"] = .bool(false)
                response["error"] = .string("Unknown active session: fake-other-live")
            case .unknownError:
                response["success"] = .bool(false)
                response["error"] = .string("Fake prompt error.")
            case .unknownCode:
                response["success"] = .bool(false)
                response["error"] = .string("Unknown active session: \(wireLiveID)")
                response["errorInfo"] = .object(["code": .string("command_result_uncertain")])
            case .contradictory:
                response["success"] = .bool(false)
                response["error"] = .string("no such session")
                response["data"] = .object([:])
            case .disconnect: shutdown(fd, SHUT_RDWR); return
            }
        default: break
        }
        if let encoded = try? JSONEncoder().encode(JSONValue.object(response)) {
            writeAll(fd, String(decoding: encoded, as: UTF8.self) + "\n")
        }
        if response["id"] != id { shutdown(fd, SHUT_RDWR) }
    }

    static func temporaryRoster(rows: [JSONValue] = [wireFleetRow]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pf-rebirth-\(UUID().uuidString).json")
        try writeRoster(rows: rows, to: url)
        return url
    }

    static func writeRoster(rows: [JSONValue], to url: URL) throws {
        try JSONEncoder().encode(JSONValue.object(["bots": .array(rows)])).write(to: url, options: .atomic)
    }
}

/// A one-shot test signal: `signal()` releases every current and later
/// `wait()`, which returns true. The wait also honours task cancellation:
/// when a suite or test time limit cancels the waiting task, the wait
/// records an issue that points at it and returns false, instead of parking
/// a continuation the limit cannot break until the outer wrapper watchdog
/// aborts the whole run (#494). A wait inside an unstructured `Task` is not
/// cancelled by the limit; those still rely on the fixture releasing them.
/// It stays wall-clock-unbounded on purpose: under machine load a stalled
/// runner delivers the signal late, and a private deadline would false-fail
/// it. The suite time limit is the bound, so every suite or test using this
/// signal must set one.
final class RebirthTestSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var signalled = false
    private var nextID = 0
    private var cancelledBeforeWaiting: Set<Int> = []
    private var waiters: [Int: CheckedContinuation<Bool, Never>] = [:]

    /// Waits currently parked on `signal()` (used by tests that must prove
    /// a wait actually parked before signalling or cancelling it).
    var parkedWaiterCount: Int { lock.withLock { waiters.count } }

    /// Returns true once the signal has fired (before or during the wait).
    /// Returns false when the surrounding task is cancelled first, after
    /// recording an issue at `sourceLocation`. A signal that fired before
    /// the wait wins over a cancellation that preceded it.
    @discardableResult
    func wait(sourceLocation: SourceLocation = #_sourceLocation) async -> Bool {
        let id = lock.withLock { nextID += 1; return nextID }
        let fired = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let outcome: Bool? = lock.withLock { () -> Bool? in
                    if signalled {
                        // A signal that fired first wins even over an earlier
                        // cancellation; its cancelled-id is simply dead weight.
                        cancelledBeforeWaiting.remove(id)
                        return true
                    }
                    if cancelledBeforeWaiting.remove(id) != nil { return false }
                    waiters[id] = continuation
                    return nil
                }
                if let outcome { continuation.resume(returning: outcome) }
            }
        } onCancel: {
            let waiter = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
                if let waiter = waiters.removeValue(forKey: id) { return waiter }
                if !signalled { cancelledBeforeWaiting.insert(id) }
                return nil
            }
            waiter?.resume(returning: false)
        }
        if !fired {
            Issue.record(
                "Test signal wait was cancelled before the signal fired; the awaited code never reached it.",
                sourceLocation: sourceLocation
            )
        }
        return fired
    }

    func signal() {
        let released = lock.withLock {
            signalled = true
            let released = waiters
            waiters = [:]
            return released
        }
        for waiter in released.values { waiter.resume(returning: true) }
    }
}
