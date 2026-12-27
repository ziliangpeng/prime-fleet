import Foundation
import Testing
@testable import FleetCore

// Unit tests and fake-Unix-socket integration tests for issues #7 and #43:
// IME-safe composer key handling, pending mode tags, sends (idle, busy steer
// and busy follow-up), pending bubble reconciliation, failure handling,
// offline wake, and per-bot drafts.
// All daemon interactions go through fakes; no real daemon is ever contacted.

private func makeTempDir(_ prefix: String = "pf-send") -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func writeFleetJSON(_ dir: URL, botsJSON: String) -> FleetFile {
    let url = dir.appendingPathComponent("fleet/fleet.json")
    try! FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    let payload = "{\"version\": 1, \"bots\": [\(botsJSON)]}"
    try! Data(payload.utf8).write(to: url)
    return FleetFile(url: url)
}

private func isoDate(_ raw: String) -> Date {
    ISO8601DateFormatter().date(from: raw)!
}

private func waitUntil(
    timeout: TimeInterval = 5,
    _ condition: @MainActor () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() {
            return true
        }
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    return await condition()
}

// MARK: - In-memory fakes

private final class FakeLister: SessionLister, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [DaemonSessionInfo]

    init(sessions: [DaemonSessionInfo] = []) {
        self.sessions = sessions
    }

    func setSessions(_ sessions: [DaemonSessionInfo]) {
        lock.withLock { self.sessions = sessions }
    }

    func listSessions() async throws -> [DaemonSessionInfo] {
        lock.withLock { sessions }
    }
}

private final class FakeHandle: AttachedSessionHandle, @unchecked Sendable {
    private let lock = NSLock()
    private let onEvent: @Sendable (DaemonEventFrame) -> Void
    private var started = false
    private(set) var detached = false

    init(onEvent: @escaping @Sendable (DaemonEventFrame) -> Void) {
        self.onEvent = onEvent
    }

    func startDeliveringEvents() {
        lock.withLock { started = true }
    }

    func detach() async {
        lock.withLock { detached = true }
    }

    func push(_ frame: DaemonEventFrame) {
        let ready = lock.withLock { started && !detached }
        if ready { onEvent(frame) }
    }
}

private final class FakeAttacher: SessionAttacher, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshots: [String: DaemonSnapshot]
    private var handles: [String: FakeHandle] = [:]
    private var attachedIds: [String] = []
    private var holdsNextAttach = false
    private var heldAttachArrived = false
    private var heldArrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var heldReleases: [CheckedContinuation<Void, Never>] = []

    init(snapshots: [String: DaemonSnapshot] = [:]) {
        self.snapshots = snapshots
    }

    func setSnapshot(_ snapshot: DaemonSnapshot, for activeSessionId: String) {
        lock.withLock { snapshots[activeSessionId] = snapshot }
    }

    func latestHandle(for activeSessionId: String) -> FakeHandle? {
        lock.withLock { handles[activeSessionId] }
    }

    func recordedAttachedIds() -> [String] {
        lock.withLock { attachedIds }
    }

    /// Hold the next attach's response until `releaseHeldAttach()` (#331
    /// wake-race tests: the roster attach is still running when the wake's
    /// open returns).
    func holdNextAttach() {
        lock.withLock { holdsNextAttach = true }
    }

    func releaseHeldAttach() {
        let held: [CheckedContinuation<Void, Never>] = lock.withLock {
            holdsNextAttach = false
            let continuations = heldReleases
            heldReleases = []
            return continuations
        }
        held.forEach { $0.resume() }
    }

    func waitHeldAttachArrived() async {
        await withCheckedContinuation { continuation in
            let arrived: Bool = lock.withLock {
                if heldAttachArrived { return true }
                heldArrivalWaiters.append(continuation)
                return false
            }
            if arrived { continuation.resume() }
        }
    }

    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        let (snapshot, hold): (DaemonSnapshot?, Bool) = lock.withLock {
            attachedIds.append(activeSessionId)
            return (snapshots[activeSessionId], holdsNextAttach)
        }
        // The handle is registered before an optional hold, and the held
        // attach is observable before its result exists.
        let handle = FakeHandle(onEvent: onEvent)
        lock.withLock { handles[activeSessionId] = handle }
        if hold {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.withLock {
                    holdsNextAttach = false
                    heldAttachArrived = true
                    heldArrivalWaiters.forEach { $0.resume() }
                    heldArrivalWaiters = []
                    heldReleases.append(continuation)
                }
            }
        }
        guard let snapshot else {
            throw DaemonClient.ClientError.daemonRefusal("attach", "no such session")
        }
        return AttachResult(snapshot: snapshot, handle: handle)
    }
}

private final class FakeSender: SessionSender, @unchecked Sendable {
    struct SendCall: Equatable, Sendable {
        let activeSessionId: String
        let message: String
        let mode: SendMode
    }

    private let lock = NSLock()
    private var sendCalls: [SendCall] = []
    private var openCalls: [String] = []
    private var sendError: Error?
    private var openError: Error?
    private var wokenIdToReturn: String = "woken-session-1"
    private var openDelayNanos: UInt64 = 0
    private var onOpen: (@Sendable () -> Void)?
    private var holdsNextOpen = false
    private var openHeldArrived = false
    private var openArrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var openReleases: [CheckedContinuation<Void, Never>] = []

    func setSendError(_ error: Error?) {
        lock.withLock { sendError = error }
    }

    func setOpenError(_ error: Error?) {
        lock.withLock { openError = error }
    }

    func setWokenId(_ id: String) {
        lock.withLock { wokenIdToReturn = id }
    }

    func setOpenDelay(nanoseconds: UInt64, onOpen: (@Sendable () -> Void)? = nil) {
        lock.withLock {
            openDelayNanos = nanoseconds
            self.onOpen = onOpen
        }
    }

    func recordedSends() -> [SendCall] {
        lock.withLock { sendCalls }
    }

    func recordedOpens() -> [String] {
        lock.withLock { openCalls }
    }

    /// Hold the next open until `releaseHeldOpen()` (#331 wake-race tests:
    /// the wake's open is still in flight while the roster attach runs).
    func holdNextOpen() {
        lock.withLock { holdsNextOpen = true }
    }

    func releaseHeldOpen() {
        let held: [CheckedContinuation<Void, Never>] = lock.withLock {
            holdsNextOpen = false
            let continuations = openReleases
            openReleases = []
            return continuations
        }
        held.forEach { $0.resume() }
    }

    func waitOpenArrived() async {
        await withCheckedContinuation { continuation in
            let arrived: Bool = lock.withLock {
                if openHeldArrived { return true }
                openArrivalWaiters.append(continuation)
                return false
            }
            if arrived { continuation.resume() }
        }
    }

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        let error: Error? = lock.withLock {
            sendCalls.append(SendCall(activeSessionId: activeSessionId, message: message, mode: mode))
            return sendError
        }
        if let error { throw error }
    }

    func openSavedSession(sessionPath: String) async throws -> String {
        let (delay, callback, error, wokenId): (UInt64, (@Sendable () -> Void)?, Error?, String) = lock.withLock {
            openCalls.append(sessionPath)
            return (openDelayNanos, onOpen, openError, wokenIdToReturn)
        }
        callback?()
        if delay > 0 {
            try? await Task.sleep(nanoseconds: delay)
        }
        let hold: Bool = lock.withLock { holdsNextOpen }
        if hold {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.withLock {
                    holdsNextOpen = false
                    openHeldArrived = true
                    openArrivalWaiters.forEach { $0.resume() }
                    openArrivalWaiters = []
                    openReleases.append(continuation)
                }
            }
        }
        if let error { throw error }
        return wokenId
    }
}

private func fakeSnapshot(
    sessionId: String,
    messages: [JSONValue] = [],
    working: Bool = false,
    sequence: UInt64 = 1
) -> DaemonSnapshot {
    DaemonSnapshot(
        activeSessionId: sessionId,
        sessionFile: "/tmp/\(sessionId).jsonl",
        snapshot: .object([
            "state": .object([
                "status": .string(working ? "working" : "idle"),
                "isStreaming": .bool(working),
            ]),
        ]),
        messages: messages,
        lastEventSequence: sequence,
        lastEventGeneration: "g1",
        chunkCount: 1
    )
}

private func userMessageEventFrame(
    activeSessionId: String,
    text: String,
    sequence: UInt64
) -> DaemonEventFrame {
    DaemonEventFrame(
        type: "session_event",
        value: .object([
            "type": .string("session_event"),
            "activeSessionId": .string(activeSessionId),
            "event": .object([
                "type": .string("message_start"),
                "message": .object([
                    "role": .string("user"),
                    "content": .string(text),
                ]),
            ]),
            "meta": .object([
                "sequence": .int(Int64(sequence)),
                "cursor": .object([
                    "generation": .string("g1"),
                    "sequence": .int(Int64(sequence)),
                ]),
            ]),
        ])
    )
}

// MARK: - Turn latency integration

private func traceFrame(_ type: String, liveId: String, sequence: Int64,
                        fields: [String: JSONValue] = [:]) -> DaemonEventFrame {
    var event = fields
    event["type"] = .string(type)
    return DaemonEventFrame(type: "session_event", value: .object([
        "activeSessionId": .string(liveId), "event": .object(event),
        "meta": .object(["sequence": .int(sequence)]),
    ]))
}

@Test(arguments: [false, true])
@MainActor func turnLatencyRecordsOnlineAndOfflineProjection(offline: Bool) async throws {
    let dir = makeTempDir("pf-turn-latency")
    defer { try? FileManager.default.removeItem(at: dir) }
    let log = dir.appendingPathComponent("logs/turn-latency.jsonl")
    let tracer = TurnLatencyTracer(logURL: log)
    let liveId = "live-fake-trace"
    let sessionId = "fake-session-trace"
    let name = "bot-fake-trace"
    let prompt = "Fake private prompt"
    let reply = "Fake private answer"
    let reasoning = "Fake private reasoning"
    let toolInput = "Fake private arguments"
    let toolResult = "Fake private tool output"
    let fleetFile = writeFleetJSON(dir, botsJSON: """
        {"name": "\(name)", "sessionId": "\(sessionId)", "status": "active"}
        """)
    let lister = FakeLister(sessions: offline ? [] : [
        DaemonSessionInfo(activeSessionId: liveId, sessionId: sessionId, activity: "working", hasLiveWorker: true),
    ])
    let attacher = FakeAttacher(snapshots: [liveId: fakeSnapshot(sessionId: liveId, working: !offline)])
    let sender = FakeSender()
    sender.setWokenId(liveId)
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher, sender: sender, turnLatencyTracer: tracer
    )
    await vm.refreshNow()
    if !offline {
        let attached = await waitUntil { vm.connectionState == .attached }
        try #require(attached)
    }
    let mode: SendMode = offline ? .steer : .followUp
    await vm.sendQuickReply(prompt, for: name, mode: mode)
    let wireText = try #require(sender.recordedSends().first?.message)
    #expect(wireText == prompt)
    let handle = try #require(attacher.latestHandle(for: liveId))
    let pending = try #require(vm.currentPendingMessages.first)
    var sequence: Int64 = 1
    func push(_ type: String, _ fields: [String: JSONValue] = [:]) {
        sequence += 1
        handle.push(traceFrame(type, liveId: liveId, sequence: sequence, fields: fields))
    }
    func update(_ blocks: [JSONValue]) {
        push("message_update", ["message": .object(["role": .string("assistant"), "content": .array(blocks)])])
    }
    let thinkingBlock: JSONValue = .object(["type": .string("thinking"), "thinking": .string(reasoning)])
    let textBlock: JSONValue = .object(["type": .string("text"), "text": .string(reply)])

    if !offline {
        // Earlier work on a busy session must not leak into this turn's spans.
        update([.object(["type": .string("thinking"), "thinking": .string("Older fake thinking")])])
        push("tool_execution_start", ["toolCallId": .string("older-fake-tool")])
        push("agent_end")
        let idle = await waitUntil { !vm.isSelectedEntryWorking }
        try #require(idle)
        #expect(!FileManager.default.fileExists(atPath: log.path))
    } else {
        push("agent_start")
        push("turn_start")
    }
    push("message_start", ["message": .object(["role": .string("user"), "content": .string(wireText)])])
    update([.object(["type": .string("text"), "text": .string("  ")])])
    update([offline ? thinkingBlock : textBlock])
    let initialProjection = await waitUntil {
        vm.conversation.items.contains { item in
            switch item {
            case let .assistant(answer): !offline && answer.text == reply
            case let .activityGroup(group): offline && group.entries.contains { $0.kind == .thinking }
            default: false
            }
        }
    }
    try #require(initialProjection)
    update(offline ? [thinkingBlock, textBlock] : [textBlock, thinkingBlock])
    // Wait for the scheduled render if the next update was throttled.
    let bothProjected = await waitUntil {
        vm.conversation.items.contains { item in
            if offline, case let .assistant(answer) = item { return answer.text == reply }
            if !offline, case let .activityGroup(group) = item {
                return group.entries.contains { $0.kind == .thinking && $0.detail.contains(reasoning) }
            }
            return false
        }
    }
    try #require(bothProjected)
    push("tool_execution_start", ["toolCallId": .string("fake-tool"), "args": .string(toolInput)])
    push("turn_end", ["message": .object(["stopReason": .string("toolUse")])])
    push("tool_execution_end", ["toolCallId": .string("fake-tool"), "result": .string(toolResult)])
    push("agent_end", offline ? [:] : ["message": .object(["stopReason": .string("aborted")])])
    let finished = await waitUntil { !vm.isSelectedEntryWorking }
    try #require(finished)
    await tracer.drain()

    let line = try String(contentsOf: log, encoding: .utf8)
    #expect(line.hasSuffix("\n"))
    #expect(line.split(separator: "\n").count == 1)
    // The durable session id is now a traced scalar (issue #227); the bot
    // name, the live session id and every payload stay out of the trace.
    for secret in [liveId, name, prompt, reply, reasoning, toolInput, toolResult, "/tmp/"] {
        #expect(!line.contains(secret))
    }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let row = try decoder.decode(TurnLatencyTracer.Record.self, from: Data(line.utf8))
    #expect(row.turnTraceId == pending.id)
    #expect(row.sessionId == sessionId)
    #expect(row.model == nil && row.thinkingLevel == nil)
    #expect(row.wasOffline == offline)
    #expect(row.wasBusy == !offline)
    #expect(row.sendMode == mode)
    #expect(row.eventKind == (offline ? .agentStart : .messageStart))
    #expect(row.toolCount == 1)
    #expect(row.coalescerDropCount == 1)
    #expect(row.outcome == (offline ? .completed : .aborted))
    #expect(row.abortClicked == nil && row.abortVisualStoppedMs == nil)
    let pendingMs = try #require(row.sendToPendingMs)
    let acceptedMs = try #require(row.sendToAcceptedMs)
    let firstEventMs = try #require(row.sendToFirstEventMs)
    let thinkingMs = try #require(row.sendToFirstReasoningMs)
    let textMs = try #require(row.sendToFirstTextMs)
    let doneMs = try #require(row.sendToDoneMs)
    #expect(pendingMs >= 0 && acceptedMs >= pendingMs)
    if offline {
        let wakeMs = try #require(row.sendToWakeMs)
        #expect(pendingMs <= wakeMs && wakeMs <= acceptedMs)
    } else {
        #expect(row.sendToWakeMs == nil)
    }
    #expect(firstEventMs >= acceptedMs)
    #expect(firstEventMs <= min(thinkingMs, textMs))
    #expect(offline ? thinkingMs < textMs : textMs < thinkingMs)
    #expect(doneMs >= max(thinkingMs, textMs))
    let json = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    #expect(json["send_to_first_text_ms"] is Double && json["send_clicked"] is String)
    #expect(pending.text == prompt && vm.currentPendingMessages.isEmpty)
    #expect(!json.keys.contains("abort_clicked") && !json.keys.contains("abort_visual_stopped_ms"))
}

@MainActor private func makeAttachedTracedViewModel(dir: URL, busy: Bool, sender: any SessionSender = FakeSender()) async throws
    -> (FleetViewModel, FakeHandle, TurnLatencyTracer, URL) {
    let log = dir.appendingPathComponent("turn-latency.jsonl")
    let tracer = TurnLatencyTracer(logURL: log)
    let fleetFile = writeFleetJSON(dir, botsJSON: #"{"name":"bot-alpha","sessionId":"fake-session-alpha","status":"active"}"#)
    let lister = FakeLister(sessions: [DaemonSessionInfo(
        activeSessionId: "live-alpha", sessionId: "fake-session-alpha", activity: busy ? "working" : "idle", hasLiveWorker: true
    )])
    let attacher = FakeAttacher(snapshots: ["live-alpha": fakeSnapshot(sessionId: "live-alpha", working: busy)])
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister), attacher: attacher,
        sender: sender, turnLatencyTracer: tracer
    )
    await vm.refreshNow()
    let attached = await waitUntil { vm.connectionState == .attached }
    try #require(attached)
    return (vm, try #require(attacher.latestHandle(for: "live-alpha")), tracer, log)
}

@Test @MainActor func turnLatencyPrefersSteerOverQueuedIdenticalFollowUp() async throws {
    let dir = makeTempDir("pf-trace-queue")
    defer { try? FileManager.default.removeItem(at: dir) }
    let (vm, handle, tracer, log) = try await makeAttachedTracedViewModel(dir: dir, busy: true)
    let prompt = "Identical fake prompt"
    await vm.sendQuickReply(prompt, mode: .followUp)
    await vm.sendQuickReply(prompt, mode: .steer)
    try #require(vm.currentPendingMessages.count == 2)
    let followUpID = vm.currentPendingMessages[0].id
    let steerID = vm.currentPendingMessages[1].id
    let fields: [String: JSONValue] = ["message": .object(["role": .string("user"), "content": .string("\(prompt)")])]
    handle.push(traceFrame("message_start", liveId: "live-alpha", sequence: 2, fields: fields))
    handle.push(traceFrame("message_end", liveId: "live-alpha", sequence: 3, fields: fields))
    handle.push(traceFrame("agent_end", liveId: "live-alpha", sequence: 4))
    let idle = await waitUntil { !vm.isSelectedEntryWorking }
    try #require(idle)
    await tracer.drain()
    let first = try readTraceRecords(log)
    #expect(first.map(\.turnTraceId) == [steerID])
    #expect(first.map(\.sendMode) == [.steer])

    handle.push(traceFrame("turn_start", liveId: "live-alpha", sequence: 5))
    handle.push(traceFrame("message_start", liveId: "live-alpha", sequence: 6, fields: fields))
    handle.push(traceFrame("message_end", liveId: "live-alpha", sequence: 7, fields: fields))
    handle.push(traceFrame("agent_end", liveId: "live-alpha", sequence: 8))
    let applied = await waitUntil { vm.conversation.resumeCursor?.sequence == 8 }
    try #require(applied)
    await tracer.drain()
    let records = try readTraceRecords(log)
    #expect(records.map(\.turnTraceId) == [steerID, followUpID])
    #expect(records.map(\.sendMode) == [.steer, .followUp])
    #expect(records.map(\.eventKind) == [.messageStart, .turnStart])
    #expect(records.map(\.outcome) == [.completed, .completed])
    #expect(records.allSatisfy { $0.wasBusy && $0.sendToFirstEventMs != nil })
}

@Test(arguments: [true, false])
@MainActor func turnLatencyClosesTaggedOrMissingEchoAtAgentEnd(includeEcho: Bool) async throws {
    let dir = makeTempDir("pf-trace-echo")
    defer { try? FileManager.default.removeItem(at: dir) }
    let (vm, handle, tracer, log) = try await makeAttachedTracedViewModel(dir: dir, busy: false)
    let prompt = "[fleet] from: bot-fake Only a test"
    await vm.sendQuickReply(prompt)
    let id = try #require(vm.currentPendingMessages.first?.id)
    handle.push(traceFrame("agent_start", liveId: "live-alpha", sequence: 2))
    if includeEcho {
        let fields: [String: JSONValue] = ["message": .object(["role": .string("user"), "content": .string("\(prompt)")])]
        handle.push(traceFrame("message_start", liveId: "live-alpha", sequence: 3, fields: fields))
        handle.push(traceFrame("message_end", liveId: "live-alpha", sequence: 4, fields: fields))
    }
    handle.push(traceFrame("agent_end", liveId: "live-alpha", sequence: 5))
    let applied = await waitUntil { vm.conversation.resumeCursor?.sequence == 5 }
    try #require(applied)
    await tracer.drain()
    let records = try readTraceRecords(log)
    #expect(vm.connectionState == .attached)
    #expect(records.map(\.turnTraceId) == [id])
    #expect(records.map(\.outcome) == [includeEcho ? .completed : .unobserved])
    #expect(records.first?.sendToAcceptedMs != nil)
    #expect(records.first?.eventKind == (includeEcho ? .agentStart : nil))
    #expect(!(try String(contentsOf: log, encoding: .utf8)).contains(prompt))
}

@Test(arguments: [false, true])
@MainActor func turnLatencyHandlesFollowUpAfterBufferedAgentEnd(includeEcho: Bool) async throws {
    let dir = makeTempDir("pf-trace-buffered")
    defer { try? FileManager.default.removeItem(at: dir) }
    let (vm, handle, tracer, log) = try await makeAttachedTracedViewModel(dir: dir, busy: true)
    let prompt = "Fake queued prompt"
    let earlierEnd = traceFrame("agent_end", liveId: "live-alpha", sequence: 2)
    await vm.sendQuickReply(prompt, mode: .followUp)
    let pendingID = try #require(vm.currentPendingMessages.first?.id)
    // Socket timestamp precedes dispatch; projection of the buffered frame follows it.
    handle.push(earlierEnd)
    let oldEndApplied = await waitUntil { vm.conversation.resumeCursor?.sequence == 2 }
    try #require(oldEndApplied)
    await tracer.drain()
    #expect(!FileManager.default.fileExists(atPath: log.path))
    handle.push(traceFrame("turn_start", liveId: "live-alpha", sequence: 3))
    if includeEcho {
        let fields: [String: JSONValue] = ["message": .object(["role": .string("user"), "content": .string("\(prompt)")])]
        handle.push(traceFrame("message_start", liveId: "live-alpha", sequence: 4, fields: fields))
        handle.push(traceFrame("message_end", liveId: "live-alpha", sequence: 5, fields: fields))
    }
    handle.push(traceFrame("agent_end", liveId: "live-alpha", sequence: 6))
    let applied = await waitUntil { vm.conversation.resumeCursor?.sequence == 6 }
    try #require(applied)
    await tracer.drain()
    let rows = try readTraceRecords(log)
    #expect(rows.map(\.turnTraceId) == [pendingID])
    #expect(rows.map(\.outcome) == [includeEcho ? .completed : .unobserved])
    #expect(rows.first?.eventKind == (includeEcho ? .turnStart : nil))
    #expect(rows.first?.wasBusy == true)
}

@Test @MainActor func turnLatencyClosesUnmatchedSteerAfterCompletedTurnInSameRun() async throws {
    let dir = makeTempDir("pf-trace-steer-without-echo")
    defer { try? FileManager.default.removeItem(at: dir) }
    let (vm, handle, tracer, log) = try await makeAttachedTracedViewModel(dir: dir, busy: false)
    let prompt = "Fake first prompt"
    await vm.sendQuickReply(prompt)
    let firstID = try #require(vm.currentPendingMessages.first?.id)
    let echo: [String: JSONValue] = ["message": .object(["role": .string("user"), "content": .string("\(prompt)")])]
    handle.push(traceFrame("agent_start", liveId: "live-alpha", sequence: 2))
    handle.push(traceFrame("message_start", liveId: "live-alpha", sequence: 3, fields: echo))
    let started = await waitUntil { vm.conversation.resumeCursor?.sequence == 3 }
    try #require(started && vm.isSelectedEntryWorking)

    await vm.sendQuickReply("Fake steer prompt", mode: .steer)
    await vm.sendQuickReply("Fake queued prompt", mode: .followUp)
    let steerID = try #require(vm.currentPendingMessages.first { $0.mode == .steer }?.id)
    let followUpID = try #require(vm.currentPendingMessages.first { $0.mode == .followUp }?.id)
    let stop: [String: JSONValue] = ["message": .object(["stopReason": .string("stop")])]
    handle.push(traceFrame("turn_end", liveId: "live-alpha", sequence: 4, fields: stop))
    handle.push(traceFrame("turn_start", liveId: "live-alpha", sequence: 5))
    let assistant: [String: JSONValue] = ["message": .object(["role": .string("assistant"), "content": .string("Fake output")])]
    handle.push(traceFrame("message_start", liveId: "live-alpha", sequence: 6, fields: assistant))
    handle.push(traceFrame("turn_end", liveId: "live-alpha", sequence: 7, fields: stop))
    let secondEnded = await waitUntil { vm.conversation.resumeCursor?.sequence == 7 }
    try #require(secondEnded)
    await tracer.drain()
    #expect(try readTraceRecords(log).map(\.turnTraceId) == [firstID])

    handle.push(traceFrame("agent_end", liveId: "live-alpha", sequence: 8))
    let applied = await waitUntil { vm.conversation.resumeCursor?.sequence == 8 }
    try #require(applied)
    await tracer.drain()
    let rows = try readTraceRecords(log)
    #expect(rows.map(\.turnTraceId) == [firstID, steerID])
    #expect(rows.map(\.outcome) == [.completed, .unobserved])
    #expect(!rows.contains { $0.turnTraceId == followUpID })
}

private enum SteerInterveningEvent: CaseIterable, Sendable {
    case none, assistant, toolUpdate, toolEnd, toolResult
}

@Test(arguments: SteerInterveningEvent.allCases)
@MainActor private func turnLatencyKeepsSteerOpeningOnlyUntilOtherOutput(intervening: SteerInterveningEvent) async throws {
    let dir = makeTempDir("pf-trace-steer-tool-chain")
    defer { try? FileManager.default.removeItem(at: dir) }
    let (vm, handle, tracer, log) = try await makeAttachedTracedViewModel(dir: dir, busy: false)
    let original = "Fake first prompt"
    let steer = "Fake steer prompt"
    func user(_ text: String) -> [String: JSONValue] {
        ["message": .object(["role": .string("user"), "content": .string("\(text)")])]
    }
    await vm.sendQuickReply(original)
    let firstID = try #require(vm.currentPendingMessages.first?.id)
    handle.push(traceFrame("agent_start", liveId: "live-alpha", sequence: 2))
    handle.push(traceFrame("message_start", liveId: "live-alpha", sequence: 3, fields: user(original)))
    handle.push(traceFrame("message_end", liveId: "live-alpha", sequence: 4, fields: user(original)))
    let started = await waitUntil { vm.conversation.resumeCursor?.sequence == 4 }
    try #require(started && vm.isSelectedEntryWorking)
    handle.push(traceFrame("tool_execution_start", liveId: "live-alpha", sequence: 5, fields: ["toolCallId": .string("fake-tool")]))
    let toolUse: [String: JSONValue] = ["message": .object(["stopReason": .string("toolUse")])]
    handle.push(traceFrame("turn_end", liveId: "live-alpha", sequence: 6, fields: toolUse))
    let toolStepEnded = await waitUntil { vm.conversation.resumeCursor?.sequence == 6 }
    try #require(toolStepEnded)
    await vm.sendQuickReply(steer, mode: .steer)
    let steerID = try #require(vm.currentPendingMessages.first?.id)
    handle.push(traceFrame("tool_execution_end", liveId: "live-alpha", sequence: 7, fields: ["toolCallId": .string("fake-tool")]))
    handle.push(traceFrame("turn_start", liveId: "live-alpha", sequence: 8))
    let tool: [String: JSONValue] = ["toolCallId": .string("fake-tool")]
    let event: (String, [String: JSONValue])?
    switch intervening {
    case .none: event = nil
    case .assistant:
        event = ("message_start", ["message": .object(["role": .string("assistant"), "content": .string("Fake continuation")])])
    case .toolUpdate: event = ("tool_execution_update", tool)
    case .toolEnd: event = ("tool_execution_end", tool)
    case .toolResult:
        event = ("message_start", ["message": .object(["role": .string("toolResult"), "toolCallId": .string("fake-tool")])])
    }
    if let (type, fields) = event {
        handle.push(traceFrame(type, liveId: "live-alpha", sequence: 9, fields: fields))
    }
    handle.push(traceFrame("message_start", liveId: "live-alpha", sequence: 10, fields: user(steer)))
    handle.push(traceFrame("message_end", liveId: "live-alpha", sequence: 11, fields: user(steer)))
    handle.push(traceFrame("agent_end", liveId: "live-alpha", sequence: 12))
    let applied = await waitUntil { vm.conversation.resumeCursor?.sequence == 12 }
    try #require(applied)
    await tracer.drain()
    let rows = try readTraceRecords(log)
    #expect(rows.map(\.turnTraceId) == [firstID, steerID])
    #expect(rows.map(\.outcome) == [.completed, .completed])
    #expect(rows.last?.wasBusy == true)
    #expect(rows.last?.eventKind == (intervening == .none ? .turnStart : .messageStart))
}

@Test @MainActor func turnLatencyRejectsUnrelatedOpeningWhenAttachedMidRun() async throws {
    let dir = makeTempDir("pf-trace-attach-mid-run")
    defer { try? FileManager.default.removeItem(at: dir) }
    let (vm, handle, tracer, log) = try await makeAttachedTracedViewModel(dir: dir, busy: true)
    let prompt = "Fake first local steer"
    await vm.sendQuickReply(prompt, mode: .steer)
    let id = try #require(vm.currentPendingMessages.first?.id)
    let assistant: [String: JSONValue] = ["message": .object(["role": .string("assistant"), "content": .string("Fake older continuation")])]
    let echo: [String: JSONValue] = ["message": .object(["role": .string("user"), "content": .string("\(prompt)")])]
    handle.push(traceFrame("turn_start", liveId: "live-alpha", sequence: 2))
    handle.push(traceFrame("message_start", liveId: "live-alpha", sequence: 3, fields: assistant))
    handle.push(traceFrame("message_start", liveId: "live-alpha", sequence: 4, fields: echo))
    handle.push(traceFrame("message_end", liveId: "live-alpha", sequence: 5, fields: echo))
    handle.push(traceFrame("agent_end", liveId: "live-alpha", sequence: 6))
    let applied = await waitUntil { vm.conversation.resumeCursor?.sequence == 6 }
    try #require(applied)
    await tracer.drain()
    let rows = try readTraceRecords(log)
    #expect(rows.map(\.turnTraceId) == [id])
    #expect(rows.first?.wasBusy == true)
    #expect(rows.first?.eventKind == .messageStart)
}

@Test(arguments: [false, true])
@MainActor func turnLatencyRejectsUnrelatedOpeningAfterTracedTurnCompletes(oldRunEnds: Bool) async throws {
    let dir = makeTempDir("pf-trace-after-completion")
    defer { try? FileManager.default.removeItem(at: dir) }
    let (vm, handle, tracer, log) = try await makeAttachedTracedViewModel(dir: dir, busy: false)
    func push(_ type: String, _ sequence: Int64, _ fields: [String: JSONValue] = [:]) {
        handle.push(traceFrame(type, liveId: "live-alpha", sequence: sequence, fields: fields))
    }
    func user(_ text: String) -> [String: JSONValue] {
        ["message": .object(["role": .string("user"), "content": .string("\(text)")])]
    }
    let first = "Fake first prompt"
    let steer = "Fake steer prompt"
    await vm.sendQuickReply(first)
    let firstID = try #require(vm.currentPendingMessages.first?.id)
    push("agent_start", 2)
    push("message_start", 3, user(first))
    push("message_end", 4, user(first))
    push("turn_end", 5, ["message": .object(["stopReason": .string("stop")])])
    let firstEnded = await waitUntil { vm.conversation.resumeCursor?.sequence == 5 }
    try #require(firstEnded && vm.isSelectedEntryWorking)

    await vm.sendQuickReply(steer, mode: .steer)
    let steerID = try #require(vm.currentPendingMessages.first?.id)
    push("turn_start", 6)
    if oldRunEnds {
        push("agent_end", 7)
        let oldEndApplied = await waitUntil { vm.conversation.resumeCursor?.sequence == 7 }
        try #require(oldEndApplied)
        await tracer.drain()
        #expect(try readTraceRecords(log).map(\.turnTraceId) == [firstID])
        push("agent_start", 8)
    } else {
        push("message_start", 7, ["message": .object([
            "role": .string("assistant"), "content": .string("Fake unrelated continuation"),
        ])])
    }
    push("message_start", 9, user(steer))
    push("message_end", 10, user(steer))
    push("message_start", 11, ["message": .object([
        "role": .string("assistant"), "content": .string("Fake reply"),
    ])])
    push("agent_end", 12)
    let applied = await waitUntil { vm.conversation.resumeCursor?.sequence == 12 }
    try #require(applied)
    await tracer.drain()
    let rows = try readTraceRecords(log)
    #expect(rows.map(\.turnTraceId) == [firstID, steerID])
    #expect(rows.last?.wasBusy == true)
    #expect(rows.map(\.outcome) == [.completed, .completed])
    #expect(rows.last?.eventKind == (oldRunEnds ? .agentStart : .messageStart))
    #expect(rows.last?.sendToFirstTextMs != nil)
}

private actor TraceSuspendedSender: SessionSender {
    private var sendContinuation: CheckedContinuation<Void, Never>?
    private var waitForDispatch: CheckedContinuation<Void, Never>?

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        await withCheckedContinuation { continuation in
            sendContinuation = continuation
            waitForDispatch?.resume()
            waitForDispatch = nil
        }
    }

    func openSavedSession(sessionPath: String) async throws -> String { "live-alpha" }

    func waitUntilDispatched() async {
        if sendContinuation != nil { return }
        await withCheckedContinuation { waitForDispatch = $0 }
    }

    func resumeSend() {
        sendContinuation?.resume()
        sendContinuation = nil
    }
}

@Test(arguments: [SendMode.steer, .followUp], [false, true])
@MainActor func turnLatencyDoesNotFinishBusySendAtOldRunEnd(mode: SendMode, oldRunContinues: Bool) async throws {
    let dir = makeTempDir("pf-trace-old-run")
    defer { try? FileManager.default.removeItem(at: dir) }
    let sender = TraceSuspendedSender()
    let (vm, handle, tracer, log) = try await makeAttachedTracedViewModel(dir: dir, busy: true, sender: sender)
    let prompt = "Fake prompt after the previous run"
    let send = Task { await vm.sendQuickReply(prompt, mode: mode) }
    await sender.waitUntilDispatched()
    let pendingID = vm.currentPendingMessages.first?.id
    if oldRunContinues {
        handle.push(traceFrame("turn_start", liveId: "live-alpha", sequence: 2))
    }
    handle.push(traceFrame("agent_end", liveId: "live-alpha", sequence: 3))
    let oldEndApplied = await waitUntil { vm.conversation.resumeCursor?.sequence == 3 }
    await sender.resumeSend()
    await send.value
    try #require(oldEndApplied)
    await tracer.drain()
    #expect(!FileManager.default.fileExists(atPath: log.path))

    let user: [String: JSONValue] = ["message": .object(["role": .string("user"), "content": .string("\(prompt)")])]
    let assistant: [String: JSONValue] = ["message": .object(["role": .string("assistant"), "content": .string("Fake reply")])]
    handle.push(traceFrame("agent_start", liveId: "live-alpha", sequence: 4))
    handle.push(traceFrame("turn_start", liveId: "live-alpha", sequence: 5))
    handle.push(traceFrame("message_start", liveId: "live-alpha", sequence: 6, fields: user))
    handle.push(traceFrame("message_end", liveId: "live-alpha", sequence: 7, fields: user))
    handle.push(traceFrame("message_start", liveId: "live-alpha", sequence: 8, fields: assistant))
    handle.push(traceFrame("agent_end", liveId: "live-alpha", sequence: 9))
    let newEndApplied = await waitUntil { vm.conversation.resumeCursor?.sequence == 9 }
    try #require(newEndApplied)
    await tracer.drain()
    let rows = try readTraceRecords(log)
    try #require(rows.count == 1)
    #expect(rows[0].turnTraceId == pendingID)
    #expect(rows[0].wasBusy)
    #expect(rows[0].sendMode == mode)
    #expect(rows[0].outcome == .completed)
    #expect(rows[0].eventKind == .agentStart)
    #expect(rows[0].sendToFirstTextMs != nil)
}

private func readTraceRecords(_ log: URL) throws -> [TurnLatencyTracer.Record] {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try Data(contentsOf: log).split(separator: 0x0A).map {
        try decoder.decode(TurnLatencyTracer.Record.self, from: Data($0))
    }
}

// MARK: - Composer IME / Return key logic

/// `ComposerKeyLogic.actionForReturnSelector` maps the real `doCommandBy:`
/// selector names (macOS StandardKeyBinding.dict) plus the modifier state
/// captured at `keyDown` to the composer action (#43).
@Test func composerReturnSelectorsMapKeysToSteerNewlinesAndIMESafety() {
    // Return ("\r" → insertNewline:) sends as steer.
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "insertNewline:",
            hasMarkedText: false,
            hadMarkedTextOnKeyDown: false,
            shiftPressed: false,
            optionPressed: false
        ) == .send(.steer)
    )

    // Shift+Return still resolves to insertNewline: and inserts a newline.
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "insertNewline:",
            hasMarkedText: false,
            hadMarkedTextOnKeyDown: false,
            shiftPressed: true,
            optionPressed: false
        ) == .insertNewline
    )

    // Option+Return ("~\r") resolves to insertNewlineIgnoringFieldEditor:
    // and also sends as steer.
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "insertNewlineIgnoringFieldEditor:",
            hasMarkedText: false,
            hadMarkedTextOnKeyDown: false,
            shiftPressed: false,
            optionPressed: true
        ) == .send(.steer)
    )

    // Shift+Option+Return also resolves to insertNewlineIgnoringFieldEditor:
    // and inserts a newline.
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "insertNewlineIgnoringFieldEditor:",
            hasMarkedText: false,
            hadMarkedTextOnKeyDown: false,
            shiftPressed: true,
            optionPressed: true
        ) == .insertNewline
    )

    // insertNewlineIgnoringFieldEditor: without Option is not a Return key
    // (Control+O, "^o"): AppKit's own open-line meaning is kept, no send.
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "insertNewlineIgnoringFieldEditor:",
            hasMarkedText: false,
            hadMarkedTextOnKeyDown: false,
            shiftPressed: false,
            optionPressed: false,
            controlOrCommandPressed: true
        ) == .insertNewline
    )

    // A custom binding that maps Option+Return to insertNewline: also sends as steer.
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "insertNewline:",
            hasMarkedText: false,
            hadMarkedTextOnKeyDown: false,
            shiftPressed: false,
            optionPressed: true
        ) == .send(.steer)
    )

    // Control+Return ("^\r") resolves to insertLineBreak:: AppKit inserts a
    // line break itself; no send.
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "insertLineBreak:",
            hasMarkedText: false,
            hadMarkedTextOnKeyDown: false,
            shiftPressed: false,
            optionPressed: false
        ) == .insertNewline
    )

    // Command+Return is unbound and arrives as noop:: it does nothing.
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "noop:",
            hasMarkedText: false,
            hadMarkedTextOnKeyDown: false,
            shiftPressed: false,
            optionPressed: false
        ) == .appkitDefault
    )

    // Selectors that are not Return commands are not our business.
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "moveDown:",
            hasMarkedText: false,
            hadMarkedTextOnKeyDown: false,
            shiftPressed: false,
            optionPressed: false
        ) == nil
    )

    // Live marked text: every Return command is swallowed — no send, and no
    // newline landing in (or discarding) the composition.
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "insertNewline:",
            hasMarkedText: true,
            hadMarkedTextOnKeyDown: true,
            shiftPressed: false,
            optionPressed: false
        ) == .ignoreForIME
    )
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "insertNewlineIgnoringFieldEditor:",
            hasMarkedText: true,
            hadMarkedTextOnKeyDown: true,
            shiftPressed: false,
            optionPressed: true
        ) == .ignoreForIME
    )
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "insertLineBreak:",
            hasMarkedText: true,
            hadMarkedTextOnKeyDown: true,
            shiftPressed: false,
            optionPressed: false
        ) == .ignoreForIME
    )

    // Marked text at keyDown that the IME committed before doCommandBy: the
    // leftover Return sends nothing and inserts no newline.
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "insertNewline:",
            hasMarkedText: false,
            hadMarkedTextOnKeyDown: true,
            shiftPressed: false,
            optionPressed: false
        ) == .ignoreForIME
    )
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "insertNewlineIgnoringFieldEditor:",
            hasMarkedText: false,
            hadMarkedTextOnKeyDown: true,
            shiftPressed: false,
            optionPressed: true
        ) == .ignoreForIME
    )
}

@Test func sendModeLabelsAreTheShortTagWords() {
    #expect(SendMode.steer.label == "steer")
    #expect(SendMode.followUp.label == "follow-up")
}

// MARK: - Per-bot drafts

@Test @MainActor func draftsStayPerBotAcrossSelections() async throws {
    let dir = makeTempDir("pf-mode-drafts")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "fake-session-beta", "status": "active"}
    """#)
    let storeURL = dir.appendingPathComponent("state.json")
    let lister = FakeLister(sessions: [
        DaemonSessionInfo(activeSessionId: "live-alpha", sessionId: "fake-session-alpha", activity: "idle", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "live-beta", sessionId: "fake-session-beta", activity: "idle", hasLiveWorker: true),
    ])
    let attacher = FakeAttacher(snapshots: [
        "live-alpha": fakeSnapshot(sessionId: "live-alpha"),
        "live-beta": fakeSnapshot(sessionId: "live-beta"),
    ])

    let vm1 = FleetViewModel(
        store: StateStore(url: storeURL),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        sender: FakeSender()
    )
    await vm1.refreshNow()

    // Per-bot drafts are kept when switching bots.
    vm1.select("bot-alpha")
    vm1.currentDraft = "Draft for alpha"
    vm1.select("bot-beta")
    #expect(vm1.currentDraft == "")
    vm1.currentDraft = "Draft for beta"
    vm1.select("bot-alpha")
    #expect(vm1.currentDraft == "Draft for alpha")
    vm1.select("bot-beta")
    #expect(vm1.currentDraft == "Draft for beta")

    // Sending the same draft under each mode sends exactly what was asked
    // (#43); there is no persisted mode left to leak from one send to the next.
    let sender = FakeSender()
    let vm2 = FleetViewModel(
        store: StateStore(url: storeURL),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        sender: sender
    )
    await vm2.refreshNow()
    vm2.select("bot-alpha")
    vm2.currentDraft = "Steady as she goes"
    await vm2.sendMessage(mode: .steer)
    vm2.currentDraft = "Whenever you are done"
    await vm2.sendMessage(mode: .followUp)
    #expect(sender.recordedSends() == [
        FakeSender.SendCall(activeSessionId: "live-alpha", message: "Steady as she goes", mode: .steer),
        FakeSender.SendCall(activeSessionId: "live-alpha", message: "Whenever you are done", mode: .followUp),
    ])
}

@Test @MainActor func sentPromptsCarryNoPrefixInjection() async throws {
    // Issue #399 removed the Agent Effort prefix: the wire text is exactly the
    // drafted message under every mode, with no prefixed metadata line.
    let dir = makeTempDir("pf-no-prefix")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"}
        """#)
    let lister = FakeLister(sessions: [
        DaemonSessionInfo(activeSessionId: "live-alpha", sessionId: "fake-session-alpha", activity: "idle", hasLiveWorker: true),
    ])
    let sender = FakeSender()
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: FakeAttacher(snapshots: ["live-alpha": fakeSnapshot(sessionId: "live-alpha")]),
        sender: sender
    )
    await vm.refreshNow()
    vm.select("bot-alpha")
    for (draft, mode) in [("Plain typed prompt", SendMode.steer), ("Second prompt", SendMode.followUp)] {
        vm.currentDraft = draft
        await vm.sendMessage(mode: mode)
    }
    let messages = sender.recordedSends().map(\.message)
    #expect(messages == ["Plain typed prompt", "Second prompt"])
}

// MARK: - Online send, pending bubble reconciliation, failure rollback

@Test @MainActor func onlineSendReconcilesPendingBubbleKeepsRecentOrderAndHandlesFailure() async throws {
    let dir = makeTempDir("pf-online-send")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "fake-session-beta", "status": "active"}
    """#)
    let storeURL = dir.appendingPathComponent("state.json")
    let lister = FakeLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha",
            sessionId: "fake-session-alpha",
            activity: "idle",
                hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-02T00:00:00Z")
        ),
        DaemonSessionInfo(
            activeSessionId: "live-beta",
            sessionId: "fake-session-beta",
            activity: "working",
                hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-01T00:00:00Z")
        ),
    ])
    let attacher = FakeAttacher(snapshots: [
        "live-alpha": fakeSnapshot(sessionId: "live-alpha"),
        "live-beta": fakeSnapshot(
            sessionId: "live-beta",
            messages: [
                .object(["role": .string("user"), "content": .string("Initial prompt")]),
                .object(["role": .string("user"), "content": .string("Ping")]),
            ],
            working: true,
            sequence: 2
        ),
    ])
    let sender = FakeSender()
    let sendTime = isoDate("2026-01-05T12:00:00Z")

    let vm = FleetViewModel(
        store: StateStore(url: storeURL),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        sender: sender,
        now: { sendTime }
    )
    await vm.refreshNow()

    // Initially bot-alpha is above bot-beta by lastActivityAt.
    #expect(vm.recentEntries.map(\.key) == ["bot-alpha", "bot-beta"])

    // Select busy bot-beta, wait for attach.
    vm.select("bot-beta")
    let attached = await waitUntil { vm.connectionState == .attached }
    #expect(attached)

    // Whitespace-only draft is ignored.
    vm.currentDraft = "   \n  "
    await vm.sendMessage()
    #expect(sender.recordedSends().isEmpty)

    // Send "Ping" (same text as an older message!) as a follow-up.
    vm.currentDraft = "Ping"
    await vm.sendMessage(mode: .followUp)

    #expect(sender.recordedSends() == [
        FakeSender.SendCall(activeSessionId: "live-beta", message: "Ping", mode: .followUp),
    ])
    #expect(vm.currentDraft == "")
    #expect(vm.currentSendError == nil)
    // The persisted send time does not override the activity timestamps.
    #expect(vm.recentEntries.map(\.key) == ["bot-alpha", "bot-beta"])
    #expect(vm.state.lastSentAt["bot-beta"] == sendTime)
    #expect(StateStore(url: storeURL).load().lastSentAt["bot-beta"] == sendTime)

    // Pending bubble MUST still be present because the existing "Ping" was counted in baseline!
    // Its mode tag names the mode this message was sent with (#43).
    #expect(vm.currentPendingMessages.count == 1)
    #expect(vm.currentPendingMessages.first?.text == "Ping")
    #expect(vm.currentPendingMessages.first?.mode == .followUp)
    #expect(vm.currentPendingMessages.first?.mode.label == "follow-up")

    // Send a steer while still busy.
    vm.currentDraft = "Stop and answer"
    await vm.sendMessage(mode: .steer)
    #expect(sender.recordedSends().last == FakeSender.SendCall(
        activeSessionId: "live-beta",
        message: "Stop and answer",
        mode: .steer
    ))
    #expect(vm.currentPendingMessages.count == 2)
    #expect(vm.currentPendingMessages.last?.mode == .steer)
    #expect(vm.currentPendingMessages.last?.mode.label == "steer")

    // Once the daemon emits the live user message events, each pending bubble clears cleanly.
    let handle = try #require(attacher.latestHandle(for: "live-beta"))
    handle.push(userMessageEventFrame(activeSessionId: "live-beta", text: "Stop and answer", sequence: 3))
    let steerCleared = await waitUntil { vm.currentPendingMessages.count == 1 }
    #expect(steerCleared)
    #expect(vm.currentPendingMessages.first?.text == "Ping")

    handle.push(userMessageEventFrame(activeSessionId: "live-beta", text: "Ping", sequence: 4))
    let allCleared = await waitUntil { vm.currentPendingMessages.isEmpty }
    #expect(allCleared)

    // On failure: draft stays in input, error line is shown, pending bubble removed, lastSentAt unchanged.
    sender.setSendError(DaemonClient.ClientError.daemonRefusal("prompt", "quota exceeded"))
    vm.select("bot-alpha")
    let alphaAttached = await waitUntil { vm.connectionState == .attached }
    #expect(alphaAttached)
    vm.currentDraft = "Will fail"
    await vm.sendMessage()

    #expect(vm.currentDraft == "Will fail")
    #expect(vm.currentSendError?.contains("quota exceeded") == true)
    #expect(vm.currentPendingMessages.isEmpty)
    #expect(vm.state.lastSentAt["bot-alpha"] == nil)
    #expect(vm.recentEntries.map(\.key) == ["bot-alpha", "bot-beta"])
}

@Test @MainActor func pendingBubbleOfARowYouSwitchedAwayFromClearsOnRosterFinish() async throws {
    // #62: without a live attachment there are no transcript events to
    // reconcile against, so the roster's row state stands in: once the row
    // finished its turn (no longer working, activity past the send), the
    // pending bubble clears without reselecting the row.
    let dir = makeTempDir("pf-detached-pending")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "fake-session-beta", "status": "active"}
        """#)
    let sendTime = isoDate("2026-01-05T12:00:00Z")
    let lister = FakeLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-02T00:00:00Z")
        ),
        DaemonSessionInfo(
            activeSessionId: "live-beta",
            sessionId: "fake-session-beta",
            activity: "idle",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-01T00:00:00Z")
        ),
    ])
    let attacher = FakeAttacher(snapshots: [
        "live-alpha": fakeSnapshot(sessionId: "live-alpha"),
        "live-beta": fakeSnapshot(sessionId: "live-beta"),
    ])
    let sender = FakeSender()

    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        sender: sender,
        now: { sendTime }
    )
    await vm.refreshNow()

    vm.select("bot-beta")
    let attached = await waitUntil { vm.connectionState == .attached }
    #expect(attached)

    vm.currentDraft = "Work on this"
    await vm.sendMessage()
    #expect(vm.pendingMessages(for: "bot-beta").count == 1)

    // Switch away: no transcript events for bot-beta arrive anymore.
    vm.select("bot-alpha")
    #expect(vm.pendingMessages(for: "bot-beta").count == 1)

    // The row is working: the turn is not finished, the bubble stays.
    lister.setSessions([
        DaemonSessionInfo(
            activeSessionId: "live-alpha",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-02T00:00:00Z")
        ),
        DaemonSessionInfo(
            activeSessionId: "live-beta",
            sessionId: "fake-session-beta",
            activity: "working",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-05T12:00:05Z")
        ),
    ])
    await vm.refreshNow()
    #expect(vm.pendingMessages(for: "bot-beta").count == 1)

    // The turn finished (idle, activity past the send): the bubble clears
    // without reselecting bot-beta.
    lister.setSessions([
        DaemonSessionInfo(
            activeSessionId: "live-alpha",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-02T00:00:00Z")
        ),
        DaemonSessionInfo(
            activeSessionId: "live-beta",
            sessionId: "fake-session-beta",
            activity: "idle",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-05T12:01:00Z")
        ),
    ])
    await vm.refreshNow()
    #expect(vm.pendingMessages(for: "bot-beta").isEmpty)
    #expect(vm.selectedKey == "bot-alpha")
}

// MARK: - Offline wake flow and failure

@Test @MainActor func offlineWakeOpensSavedSessionAttachesSendsAndMovesToTopOfRecent() async throws {
    let dir = makeTempDir("pf-wake")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"}
    """#)
    let lister = FakeLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha",
            sessionId: "fake-session-alpha",
            activity: "idle",
                hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-02T00:00:00Z")
        ),
    ])
    let attacher = FakeAttacher(snapshots: [
        "live-alpha": fakeSnapshot(sessionId: "live-alpha"),
        "woken-gamma-9": fakeSnapshot(
            sessionId: "woken-gamma-9",
            messages: [
                .object(["role": .string("user"), "content": .string("Old prompt")]),
                .object([
                    "role": .string("assistant"),
                    "content": .array([.object(["type": .string("text"), "text": .string("Old reply")])]),
                ]),
            ],
            sequence: 2
        ),
    ])
    let sender = FakeSender()
    sender.setWokenId("woken-gamma-9")
    let wakeTime = isoDate("2026-01-05T15:00:00Z")

    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        sender: sender,
        sessionPath: { AgentPaths.transcriptURL(sessionId: $0, agentDirectory: dir).path },
        now: { wakeTime }
    )
    await vm.refreshNow()

    #expect(vm.recentEntries.map(\.key) == ["bot-alpha", "bot-gamma"])
    vm.select("bot-gamma")
    #expect(vm.connectionState == .offline)

    // Simulate a brief wake delay so we can observe isWaking == true.
    sender.setOpenDelay(nanoseconds: 120_000_000)
    vm.currentDraft = "Wake up!"
    let sendTask = Task { await vm.sendMessage(mode: .followUp) }

    let sawWaking = await waitUntil(timeout: 2) { vm.isWaking("bot-gamma") }
    #expect(sawWaking)

    // The post-wake refresh sees bot-gamma online with the newer activity time.
    lister.setSessions([
        DaemonSessionInfo(activeSessionId: "live-alpha", sessionId: "fake-session-alpha", activity: "idle", hasLiveWorker: true, lastActivityAt: isoDate("2026-01-02T00:00:00Z")),
        DaemonSessionInfo(activeSessionId: "woken-gamma-9", sessionId: "fake-session-gamma", activity: "working", hasLiveWorker: true, lastActivityAt: wakeTime),
    ])

    await sendTask.value

    let expectedPath = AgentPaths.transcriptURL(sessionId: "fake-session-gamma", agentDirectory: dir).path
    #expect(sender.recordedOpens() == [expectedPath])
    #expect(sender.recordedSends() == [
        FakeSender.SendCall(activeSessionId: "woken-gamma-9", message: "Wake up!", mode: .followUp),
    ])
    #expect(!vm.isWaking("bot-gamma"))
    #expect(vm.connectionState == .attached)
    // Saved history loaded on wake.
    #expect(vm.conversation.items.count == 2)
    // The new activity timestamp puts the woken row first in Recent.
    #expect(vm.recentEntries.map(\.key) == ["bot-gamma", "bot-alpha"])
    #expect(vm.state.lastSentAt["bot-gamma"] == wakeTime)
    #expect(vm.currentDraft == "")
}

@Test @MainActor func aSendWakeReusingARunningAttachBaselinesOnLoadedHistory() async throws {
    // #331 review: the roster attach races the wake's open. The wake reuses
    // the running attach, but only after it settles, so the pending
    // baseline is computed on the loaded history: the snapshot's old copy
    // of the sent text is counted into the baseline instead of eating the
    // bubble before its own echo.
    let dir = makeTempDir("pf-wake-race-baseline")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"{"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"}, {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"}"#)
    let lister = FakeLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-02T00:00:00Z")
        ),
    ])
    // The saved history already contains an earlier copy of the text the
    // user is about to send.
    let attacher = FakeAttacher(snapshots: [
        "live-alpha": fakeSnapshot(sessionId: "live-alpha"),
        "woken-gamma-9": fakeSnapshot(
            sessionId: "woken-gamma-9",
            messages: [
                .object(["role": .string("user"), "content": .string("Old prompt")]),
                .object(["role": .string("user"), "content": .string("Hello there")]),
            ],
            sequence: 2
        ),
    ])
    let sender = FakeSender()
    sender.setWokenId("woken-gamma-9")

    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        sender: sender,
        sessionPath: { AgentPaths.transcriptURL(sessionId: $0, agentDirectory: dir).path }
    )
    await vm.refreshNow()
    try #require(await waitUntil { vm.connectionState == .attached }) // bot-alpha

    vm.select("bot-gamma")
    #expect(vm.connectionState == .offline)

    // The wake's open is held in flight; a roster refresh attaches the
    // woken live id and that attach is held running.
    sender.holdNextOpen()
    attacher.holdNextAttach()
    vm.currentDraft = "Hello there"
    let sendTask = Task { await vm.sendMessage() }
    await sender.waitOpenArrived()

    lister.setSessions([
        DaemonSessionInfo(
            activeSessionId: "live-alpha",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-02T00:00:00Z")
        ),
        DaemonSessionInfo(
            activeSessionId: "woken-gamma-9",
            sessionId: "fake-session-gamma",
            activity: "working",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-03T00:00:00Z")
        ),
    ])
    await vm.refreshNow()
    await attacher.waitHeldAttachArrived()

    // The open returns the same live id: the wake reuses the running attach
    // and waits for it. The wake's main-actor turn from the open's return
    // into the reuse await has no suspension in between, so yielding the
    // test's turn (plus a short settle) puts the wake at the await before
    // the attach may commit — the .attached branch must not be taken here.
    sender.releaseHeldOpen()
    await Task.yield()
    try? await Task.sleep(nanoseconds: 50_000_000)
    attacher.releaseHeldAttach()
    await sendTask.value

    // One attach for the live id (the wake reused it), the send went out,
    // and the pending bubble survived the snapshot commit: the old copy was
    // counted into the baseline, so only the bubble's own echo clears it.
    #expect(attacher.recordedAttachedIds().filter { $0 == "woken-gamma-9" } == ["woken-gamma-9"])
    #expect(sender.recordedSends() == [
        FakeSender.SendCall(activeSessionId: "woken-gamma-9", message: "Hello there", mode: .steer),
    ])
    #expect(vm.connectionState == .attached)
    #expect(vm.currentPendingMessages.count == 1)
    #expect(vm.currentPendingMessages.first?.text == "Hello there")
    #expect(vm.currentPendingMessages.first?.baselineMatchingCount == 1)

    // The bubble's own echo clears it.
    let handle = try #require(attacher.latestHandle(for: "woken-gamma-9"))
    handle.push(userMessageEventFrame(
        activeSessionId: "woken-gamma-9",
        text: "Hello there",
        sequence: 3
    ))
    let cleared = await waitUntil { vm.currentPendingMessages.isEmpty }
    #expect(cleared)
}

@Test @MainActor func aWakeSuspendedOnAReusedAttachDoesNotTakeOverAnotherSelection() async throws {
    // #331 review: while the wake waits for the row's running attach, the
    // user selects another row — the settled attach must not install the
    // wake's row over the new selection.
    let dir = makeTempDir("pf-wake-reselect")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"{"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"}, {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"}"#)
    let lister = FakeLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-02T00:00:00Z")
        ),
    ])
    let attacher = FakeAttacher(snapshots: [
        "live-alpha": fakeSnapshot(
            sessionId: "live-alpha",
            messages: [.object(["role": .string("user"), "content": .string("Alpha history")])]
        ),
        "woken-gamma-9": fakeSnapshot(
            sessionId: "woken-gamma-9",
            messages: [.object(["role": .string("user"), "content": .string("Gamma history")])]
        ),
    ])
    let sender = FakeSender()
    sender.setWokenId("woken-gamma-9")

    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        sender: sender,
        sessionPath: { AgentPaths.transcriptURL(sessionId: $0, agentDirectory: dir).path }
    )
    await vm.refreshNow()
    try #require(await waitUntil { vm.connectionState == .attached }) // bot-alpha

    vm.select("bot-gamma")
    #expect(vm.connectionState == .offline)

    // The wake's open is held; the roster attach for the woken live id is
    // held running; the wake waits on it.
    sender.holdNextOpen()
    attacher.holdNextAttach()
    vm.currentDraft = "Hello there"
    let sendTask = Task { await vm.sendMessage() }
    await sender.waitOpenArrived()

    lister.setSessions([
        DaemonSessionInfo(
            activeSessionId: "live-alpha",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-02T00:00:00Z")
        ),
        DaemonSessionInfo(
            activeSessionId: "woken-gamma-9",
            sessionId: "fake-session-gamma",
            activity: "working",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-03T00:00:00Z")
        ),
    ])
    await vm.refreshNow()
    await attacher.waitHeldAttachArrived()

    // The open returns while bot-gamma is still selected: the wake enters
    // the reuse await. Yield so that turn completes before the reselection.
    sender.releaseHeldOpen()
    await Task.yield()
    try? await Task.sleep(nanoseconds: 50_000_000)

    // The user switches to bot-alpha, which attaches on its own.
    vm.select("bot-alpha")
    let alphaAttached = await waitUntil {
        vm.connectionState == .attached && vm.conversation.items.count == 1
    }
    #expect(alphaAttached)

    // The woken row's attach settles: its result is stale (the selection
    // moved on), and the suspended wake must return without taking over
    // the view or attaching the woken row a second time.
    attacher.releaseHeldAttach()
    await sendTask.value
    try? await Task.sleep(nanoseconds: 50_000_000)

    #expect(vm.selectedKey == "bot-alpha")
    #expect(vm.connectionState == .attached)
    switch vm.conversation.items.first {
    case let .startPrompt(item), let .user(item):
        #expect(item.text == "Alpha history")
    default:
        Issue.record("expected bot-alpha's transcript to stay installed")
    }
    #expect(attacher.recordedAttachedIds().filter { $0 == "woken-gamma-9" } == ["woken-gamma-9"])
    // The queued prompt still went to the woken session it was sent to.
    #expect(sender.recordedSends() == [
        FakeSender.SendCall(activeSessionId: "woken-gamma-9", message: "Hello there", mode: .steer),
    ])
}

@Test @MainActor func offlineWakeFailureRestoresDraftAndShowsError() async throws {
    let dir = makeTempDir("pf-wake-fail")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"}
    """#)
    let sender = FakeSender()
    sender.setOpenError(DaemonClient.ClientError.daemonRefusal("create", "session file missing"))

    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: FakeLister()),
        attacher: FakeAttacher(),
        sender: sender
    )
    await vm.refreshNow()

    vm.currentDraft = "Try waking"
    await vm.sendMessage()

    #expect(!vm.isWaking("bot-gamma"))
    #expect(vm.currentDraft == "Try waking")
    #expect(vm.currentSendError?.contains("session file missing") == true)
    #expect(vm.currentPendingMessages.isEmpty)
    #expect(vm.state.lastSentAt["bot-gamma"] == nil)
    #expect(vm.connectionState == .offline)
}

// MARK: - End-to-end integration over fake Unix socket (DemoDaemonServer)

@Test @MainActor func endToEndSendFollowUpSteerAndOfflineWakeOverFakeSocket() async throws {
    let dir = makeTempDir("pf-e2e-send")
    let env = try DemoEnvironment(
        agentDirectory: dir,
        resetFleetFile: true,
        enablePeriodicDemoEvents: false
    )
    defer { env.stop() }

    let vm = env.makeViewModel(foregroundInterval: 60, backgroundInterval: 60)
    await vm.refreshNow()

    // 1. Online idle send to bot-alpha (follow-up).
    vm.select("bot-alpha")
    let alphaAttached = await waitUntil { vm.connectionState == .attached }
    #expect(alphaAttached)

    vm.currentDraft = "Hello idle alpha"
    await vm.sendMessage(mode: .followUp)

    let alphaArrived = await waitUntil {
        vm.conversation.items.contains { item in
            if case let .user(u) = item { return u.text == "Hello idle alpha" }
            return false
        } && vm.pendingMessages(for: "bot-alpha").isEmpty
    }
    #expect(alphaArrived)
    #expect(env.server.recordedSends().last == DemoDaemonServer.RecordedSend(
        command: "prompt",
        activeSessionId: "fake-session-alpha",
        message: "Hello idle alpha",
        streamingBehavior: "followUp",
        queueIfBusy: true
    ))

    // 2. Online busy bot-beta: follow-up and steer.
    vm.select("bot-beta")
    let betaAttached = await waitUntil { vm.connectionState == .attached }
    #expect(betaAttached)

    vm.currentDraft = "Queue after turn"
    await vm.sendMessage(mode: .followUp)

    vm.currentDraft = "Steer now"
    await vm.sendMessage(mode: .steer)

    let betaArrived = await waitUntil {
        let userTexts = vm.conversation.items.compactMap { item -> String? in
            if case let .user(u) = item { return u.text }
            return nil
        }
        return userTexts.contains("Queue after turn")
            && userTexts.contains("Steer now")
            && vm.pendingMessages(for: "bot-beta").isEmpty
    }
    #expect(betaArrived)
    let sends = env.server.recordedSends()
    #expect(sends.contains(DemoDaemonServer.RecordedSend(
        command: "prompt",
        activeSessionId: "fake-session-beta",
        message: "Queue after turn",
        streamingBehavior: "followUp",
        queueIfBusy: true
    )))
    #expect(sends.contains(DemoDaemonServer.RecordedSend(
        command: "prompt",
        activeSessionId: "fake-session-beta",
        message: "Steer now",
        streamingBehavior: "steer",
        queueIfBusy: true
    )))

    // 3. Offline bot-gamma wakes via create(sessionPath:), attaches, and receives the message.
    vm.select("bot-gamma")
    #expect(vm.connectionState == .offline)

    vm.currentDraft = "Wake gamma over socket"
    await vm.sendMessage(mode: .followUp)

    let gammaArrived = await waitUntil {
        vm.connectionState == .attached
            && vm.conversation.items.contains { item in
                if case let .user(u) = item { return u.text == "Wake gamma over socket" }
                return false
            }
            && vm.pendingMessages(for: "bot-gamma").isEmpty
    }
    #expect(gammaArrived)
    #expect(env.server.recordedCreates().count == 1)
    #expect(env.server.recordedCreates().first?.hasSuffix("fake-session-gamma.jsonl") == true)

    // 4. Daemon refusal keeps draft in input and surfaces error line.
    env.server.setSendFailure("simulated refusal")
    vm.currentDraft = "Should stay in input"
    await vm.sendMessage()
    #expect(vm.currentDraft == "Should stay in input")
    #expect(vm.currentSendError?.contains("simulated refusal") == true)
    #expect(vm.pendingMessages(for: "bot-gamma").isEmpty)

    vm.stop()
}

@Test func demoEnvironmentThrowsWhenRootCannotBeCreated() {
    let impossibleRoot = URL(fileURLWithPath: "/dev/null/prime-fleet-demo-impossible", isDirectory: true)
    #expect(throws: (any Error).self) {
        _ = try DemoEnvironment(agentDirectory: impossibleRoot, enablePeriodicDemoEvents: false)
    }
}
