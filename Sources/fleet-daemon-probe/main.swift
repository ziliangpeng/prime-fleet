import Foundation
import FleetCore

#if canImport(Darwin)
import Darwin
#endif

/// `fleet-daemon-probe`: a minimal client of the Prime Agent daemon's public
/// socket, used to spike and verify the protocol Prime Fleet speaks (issue #1).
/// It only ever talks to the daemon; it never reads or writes session files.

let arguments = Array(CommandLine.arguments.dropFirst())

struct ProbeError: Error, CustomStringConvertible {
    let description: String
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("error: \(message)\n").utf8))
    exit(2)
}

func usage() -> Never {
    print("""
    Usage: fleet-daemon-probe <command> [options]

    Commands:
      hello                          connect, print the daemon hello frame
      list [--all]                   list sessions the daemon knows
      create [--model p/id] [--cwd DIR]
                                     create a throw-away session (NOT for bots)
      attach <activeSessionId> [--seconds N]
                                     attach, print the snapshot, stream events
      prompt <activeSessionId> <message...> [--wait N]
      follow-up <activeSessionId> <message...> [--wait N]
      steer <activeSessionId> <message...> [--wait N]
      resume <sessionPath>           open a saved (offline) session via the daemon
      kill <activeSessionId>         stop a session
      delete-saved <sessionPath>     delete a saved session file
      scenario [--session ID] [--model p/id] [--cwd DIR] [--keep]
                                     run the A5 acceptance checks against a
                                     throw-away non-bot session
    """)
    exit(0)
}

// MARK: - Event helpers

final class EventWatcher: @unchecked Sendable {
    private let lock = NSLock()
    private var agentStarts: [String: Int] = [:]
    private var agentEnds: [String: Int] = [:]
    private var turnEnds: [String: Int] = [:]
    private var liveEventTypes: [String: [String]] = [:]

    func handle(_ frame: DaemonEventFrame) {
        guard frame.type == "session_event",
            let eventType = frame.sessionEventType,
            let sessionId = frame.activeSessionId
        else { return }
        lock.withLock {
            liveEventTypes[sessionId, default: []].append(eventType)
            if eventType == "agent_start" {
                agentStarts[sessionId, default: 0] += 1
            } else if eventType == "agent_end" {
                agentEnds[sessionId, default: 0] += 1
            } else if eventType == "turn_end" {
                turnEnds[sessionId, default: 0] += 1
            }
        }
    }

    func agentStartCount(for sessionId: String) -> Int {
        lock.withLock { agentStarts[sessionId] ?? 0 }
    }

    func agentEndCount(for sessionId: String) -> Int {
        lock.withLock { agentEnds[sessionId] ?? 0 }
    }

    func waitForAgentStarts(
        sessionId: String,
        targetCount: Int,
        timeout: TimeInterval
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if agentStartCount(for: sessionId) >= targetCount { return true }
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    func turnEndCount(for sessionId: String) -> Int {
        lock.withLock { turnEnds[sessionId] ?? 0 }
    }

    func eventTypes(for sessionId: String) -> [String] {
        lock.withLock { liveEventTypes[sessionId] ?? [] }
    }

    func waitForAgentEnds(
        sessionId: String,
        targetCount: Int,
        timeout: TimeInterval
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if agentEndCount(for: sessionId) >= targetCount { return true }
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}

struct SessionRow {
    let activeSessionId: String
    let name: String?
    let cwd: String?
    let activity: String?
    let lifecycle: String?
    let attachedClients: Int
    let sessionFile: String?
}

func fetchSessions(_ client: DaemonClient, all: Bool = false) async throws -> [SessionRow] {
    let sessions = try await client.listSessions(all: all)
    return sessions.map { entry in
        SessionRow(
            activeSessionId: entry["activeSessionId"]?.stringValue ?? "",
            name: entry["sessionName"]?.stringValue,
            cwd: entry["cwd"]?.stringValue,
            activity: entry["activity"]?.stringValue,
            lifecycle: entry["lifecycle"]?.stringValue,
            attachedClients: entry["attachedClients"]?.intValue.map(Int.init) ?? 0,
            sessionFile: entry["sessionFile"]?.stringValue
        )
    }
}

func messageText(_ message: JSONValue) -> String {
    if let text = message["content"]?.stringValue { return text }
    guard let blocks = message["content"]?.arrayValue else { return "" }
    return blocks.compactMap { block in
        guard block["type"]?.stringValue == "text" else { return nil }
        return block["text"]?.stringValue
    }.joined(separator: "\n")
}

func printEvent(_ frame: DaemonEventFrame) {
    switch frame.type {
    case "session_snapshot_begin":
        print(
            "  event session_snapshot_begin id=\(frame.snapshotId ?? "?") messages=\(frame.value["messageCount"]?.intValue ?? 0)"
        )
    case "session_snapshot_chunk":
        let roles = (frame.value["messages"]?.arrayValue ?? []).compactMap { message in
            message["role"]?.stringValue
        }.joined(separator: ",")
        print("  event session_snapshot_chunk index=\(frame.value["index"]?.intValue ?? 0) roles=[\(roles)]")
    case "session_snapshot_end":
        print(
            "  event session_snapshot_end chunks=\(frame.value["chunkCount"]?.intValue ?? 0) lastEventSequence=\(frame.value["lastEventSequence"]?.intValue ?? 0)"
        )
    case "session_event":
        let type = frame.sessionEventType ?? "?"
        var detail = ""
        if type == "message_update" || type == "message_start" || type == "message_end" {
            if let message = frame.value["event"]?["message"],
                let role = message["role"]?.stringValue
            {
                let text = messageText(message)
                let prefix = String(text.prefix(60)).replacingOccurrences(of: "\n", with: "\\n")
                detail = " role=\(role) text=\"\(prefix)\""
            }
        }
        print("  event session_event seq=\(frame.eventSequence ?? 0) type=\(type)\(detail)")
    case "session_closed":
        print("  event session_closed reason=\(frame.value["reason"]?.stringValue ?? "?")")
    default:
        print("  event \(frame.type)")
    }
}

func makeClient(onEvent: ((DaemonEventFrame) -> Void)? = nil) throws -> DaemonClient {
    let socketPath = try DaemonDiscovery.socketPath()
    let client = DaemonClient(socketPath: socketPath, clientId: "fleet-daemon-probe")
    try client.connect(onEvent: onEvent)
    return client
}

func createConfig(model: String?, cwd: String) throws -> JSONValue {
    var fields: [String: JSONValue] = [
        "cwd": .string(cwd),
        "executionMode": .string("interactive"),
    ]
    if let model, !model.isEmpty {
        let parts = model.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2 else {
            throw ProbeError(description: "model must look like provider/id")
        }
        fields["provider"] = .string(parts[0])
        fields["model"] = .string(parts[1])
    }
    return .object(fields)
}

func freshSnapshotMessages(activeSessionId: String) async throws -> [JSONValue] {
    let client = try makeClient()
    defer { client.disconnect() }
    let snapshot = try await client.attach(activeSessionId: activeSessionId)
    try? await client.detach(activeSessionId: activeSessionId)
    return snapshot.messages
}

// MARK: - Subcommands

func runHello() async throws {
    let client = try makeClient()
    defer { client.disconnect() }
    guard let hello = client.hello else { throw ProbeError(description: "no hello") }
    let data = try JSONEncoder().encode(hello)
    print(String(decoding: data, as: UTF8.self))
}

func runList(all: Bool) async throws {
    let client = try makeClient()
    defer { client.disconnect() }
    let rows = try await fetchSessions(client, all: all)
    for row in rows {
        print(
            "\(row.activeSessionId)  name=\(row.name ?? "-")  lifecycle=\(row.lifecycle ?? "-")  activity=\(row.activity ?? "-")  clients=\(row.attachedClients)"
        )
    }
    print("\(rows.count) session(s)")
}

func runCreate(model: String?, cwd: String) async throws {
    let config = try createConfig(model: model, cwd: cwd)
    let client = try makeClient()
    defer { client.disconnect() }
    let data = try await client.request(.create(sessionPath: nil, config: config))
    guard let activeId = (data["activeSessionId"] ?? data["id"])?.stringValue else {
        throw ProbeError(description: "create did not return a session id")
    }
    print("created \(activeId)")
}

func runAttach(activeSessionId: String, seconds: Double) async throws {
    let client = try makeClient(onEvent: printEvent)
    defer { client.disconnect() }
    let snapshot = try await client.attach(activeSessionId: activeSessionId)
    let roles = snapshot.messages.compactMap { $0["role"]?.stringValue }
    print(
        "attached \(snapshot.activeSessionId) messages=\(snapshot.messages.count) chunks=\(snapshot.chunkCount) roles=[\(roles.joined(separator: ","))] lastEventSequence=\(snapshot.lastEventSequence ?? 0)"
    )
    if let file = snapshot.sessionFile {
        print("sessionFile=\(file)")
    }
    if seconds > 0 {
        print("streaming events for \(seconds)s ...")
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
    print("detaching")
    try? await client.detach(activeSessionId: activeSessionId)
}

func runSend(kind: String, activeSessionId: String, message: String, wait: Double) async throws {
    let watcher = EventWatcher()
    let client = try makeClient { frame in
        watcher.handle(frame)
        printEvent(frame)
    }
    defer { client.disconnect() }
    let snapshot = try await client.attach(activeSessionId: activeSessionId)
    print("attached \(snapshot.activeSessionId) messages=\(snapshot.messages.count)")

    let baseline = watcher.agentEndCount(for: activeSessionId)
    switch kind {
    case "prompt":
        _ = try await client.prompt(activeSessionId: activeSessionId, message: message)
    case "follow-up":
        _ = try await client.followUp(activeSessionId: activeSessionId, message: message)
    case "steer":
        _ = try await client.steer(activeSessionId: activeSessionId, message: message)
    default:
        throw ProbeError(description: "unknown send kind \(kind)")
    }
    print("send \(kind) accepted")

    if wait > 0 {
        print("waiting up to \(wait)s for agent_end ...")
        if await watcher.waitForAgentEnds(
            sessionId: activeSessionId,
            targetCount: baseline + 1,
            timeout: wait
        ) {
            print("turn ended")
        } else {
            print("no agent_end seen within \(wait)s")
        }
    }
    try? await client.detach(activeSessionId: activeSessionId)
}

func runResume(sessionPath: String) async throws {
    let client = try makeClient()
    defer { client.disconnect() }
    let activeId = try await client.openSavedSession(sessionPath: sessionPath)
    print("resumed \(sessionPath) as \(activeId)")
}

func runKill(activeSessionId: String) async throws {
    let client = try makeClient()
    defer { client.disconnect() }
    try await client.kill(activeSessionId: activeSessionId)
    print("killed \(activeSessionId)")
}

func runDeleteSaved(sessionPath: String) async throws {
    let client = try makeClient()
    defer { client.disconnect() }
    try await client.deleteSavedSession(sessionPath: sessionPath)
    print("deleted \(sessionPath)")
}

// MARK: - Terminal client (PTY)

/// Runs `prime-agent attach <agent>` in a pseudo-terminal so the acceptance
/// scenario can verify coexistence with a live terminal UI.
enum TerminalClient {
    final class Session {
        let pid: pid_t
        private let masterFD: Int32
        private let drainThread: Thread
        private var terminated = false

        init(pid: pid_t, masterFD: Int32) {
            self.pid = pid
            self.masterFD = masterFD
            drainThread = Thread { [masterFD] in
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = read(masterFD, &buffer, buffer.count)
                    guard count > 0 else { break }
                }
            }
            drainThread.name = "fleet-pty-drain"
            drainThread.start()
        }

        // Idempotent: the scenario may call terminate() directly and again
        // via a defer; without the guard the second call would close the PTY
        // master fd twice (the same double-close class as #37).
        func terminate() {
            guard !terminated else { return }
            terminated = true
            kill(pid, SIGTERM)
            var status: Int32 = 0
            for _ in 0..<20 {
                if waitpid(pid, &status, WNOHANG) != 0 {
                    close(masterFD)
                    return
                }
                usleep(100_000)
            }
            kill(pid, SIGKILL)
            _ = waitpid(pid, &status, 0)
            close(masterFD)
        }
    }

    static func attachCLI(agent: String) throws -> Session {
        var masterFD: Int32 = 0
        let pid = forkpty(&masterFD, nil, nil, nil)
        guard pid >= 0 else {
            throw ProbeError(description: "forkpty failed")
        }
        if pid == 0 {
            let cli = DaemonDiscovery.cliPath
            let words: [String] =
                cli == "prime-agent" ? ["/usr/bin/env", "prime-agent"] : [cli]
            var argv: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) }
            argv.append(strdup("attach"))
            argv.append(strdup(agent))
            argv.append(nil)
            let program = strdup(cli == "prime-agent" ? "/usr/bin/env" : cli)
            _ = argv.withUnsafeMutableBufferPointer { buffer in
                execv(program, buffer.baseAddress)
            }
            _exit(127)
        }
        return Session(pid: pid, masterFD: masterFD)
    }
}

// MARK: - Acceptance scenario (requirements/system/daemon-client.md)

func runScenario(existingSessionId: String?, model: String?, cwd: String, keep: Bool) async throws {
    final class Checks {
        var passed = 0
        var failed = 0
        func check(_ name: String, _ result: Bool, _ evidence: String) {
            if result {
                passed += 1
                print("PASS \(name) — \(evidence)")
            } else {
                failed += 1
                print("FAIL \(name) — \(evidence)")
            }
        }
    }
    let checks = Checks()

    let watcher = EventWatcher()
    let client = try makeClient { watcher.handle($0) }

    let activeId: String
    if let existingSessionId {
        let rows = try await fetchSessions(client)
        guard let row = rows.first(where: { $0.activeSessionId == existingSessionId }) else {
            throw ProbeError(description: "session \(existingSessionId) not found")
        }
        guard row.cwd == cwd else {
            throw ProbeError(
                description: "refusing to touch session whose cwd (\(row.cwd ?? "nil")) != \(cwd)"
            )
        }
        activeId = existingSessionId
        checks.check("target throw-away session", true, "cwd verified")
    } else {
        let config = try createConfig(model: model, cwd: cwd)
        let createData = try await client.request(.create(sessionPath: nil, config: config))
        guard let createdId = (createData["activeSessionId"] ?? createData["id"])?.stringValue else {
            throw ProbeError(description: "create did not return a session id")
        }
        activeId = createdId
        checks.check("create throw-away session", true, "created in temp cwd")
    }

    // 1. Handshake + attach + chunked snapshot
    checks.check(
        "handshake",
        client.hello?["protocol"]?["name"]?.stringValue == daemonProtocolName,
        "protocol=\(daemonProtocolName) v\(client.negotiatedProtocolVersion)"
    )
    let first = try await client.attach(activeSessionId: activeId)
    checks.check(
        "attach + chunked snapshot",
        first.sessionFile != nil && first.lastEventSequence != nil,
        "messages=\(first.messages.count) chunks=\(first.chunkCount) lastEventSequence=\(first.lastEventSequence ?? 0)"
    )
    guard let sessionFile = first.sessionFile else {
        throw ProbeError(description: "attach did not report sessionFile")
    }

    // 2. Prompt on an online idle session lands as a plain user message
    let idleMarker = "SPIKE-IDLE-OK"
    let idlePrompt = "reply with exactly: \(idleMarker)"
    let idleBaseline = watcher.agentEndCount(for: activeId)
    _ = try await client.prompt(activeSessionId: activeId, message: idlePrompt)
    let idleDone = await watcher.waitForAgentEnds(
        sessionId: activeId,
        targetCount: idleBaseline + 1,
        timeout: 90
    )
    checks.check(
        "idle prompt turn completed via live events",
        idleDone,
        "seen events include \(Set(watcher.eventTypes(for: activeId)).sorted().joined(separator: ","))"
    )
    var messages = try await freshSnapshotMessages(activeSessionId: activeId)
    let userTexts = messages.filter { $0["role"]?.stringValue == "user" }.map(messageText)
    let lastUser = userTexts.last ?? ""
    checks.check(
        "prompt lands as role:user without agent header",
        lastUser.contains(idlePrompt) && !lastUser.contains("[agent-message"),
        "role=user, no agent header"
    )
    checks.check(
        "assistant replied",
        messages.last?["role"]?.stringValue == "assistant",
        "last role=\(messages.last?["role"]?.stringValue ?? "none")"
    )

    // 3. Busy session: follow-up queues, steer inserts
    let busyPrompt = "count from 1 to 120, one number per line, nothing else"
    let busyStartBaseline = watcher.agentStartCount(for: activeId)
    let busyBaseline = watcher.agentEndCount(for: activeId)
    _ = try await client.prompt(activeSessionId: activeId, message: busyPrompt)
    let becameBusy = await watcher.waitForAgentStarts(
        sessionId: activeId,
        targetCount: busyStartBaseline + 1,
        timeout: 15
    )
    // Confirm the session is actively running before queueing follow-up and steer.
    let busyRows = try await fetchSessions(client)
    let busyActivity = busyRows.first(where: { $0.activeSessionId == activeId })?.activity ?? "unknown"
    checks.check(
        "session became busy",
        becameBusy && busyActivity != "idle",
        "agent_start seen, activity=\(busyActivity)"
    )

    let followUpText = "SPIKE-FOLLOWUP reply with exactly: OK-FOLLOWUP"
    let steerText = "SPIKE-STEER stop counting and reply with exactly: OK-STEER"
    _ = try await client.followUp(activeSessionId: activeId, message: followUpText)
    _ = try await client.steer(activeSessionId: activeId, message: steerText)

    // Wait for the busy turn + follow-up to settle back to idle.
    _ = await watcher.waitForAgentEnds(
        sessionId: activeId,
        targetCount: busyBaseline + 1,
        timeout: 120
    )
    // Wait until daemon reports idle so any queued follow-up turn also finishes.
    for _ in 0..<60 {
        let rows = try await fetchSessions(client)
        if let row = rows.first(where: { $0.activeSessionId == activeId }),
            row.activity == "idle"
        {
            break
        }
        try await Task.sleep(nanoseconds: 500_000_000)
    }

    messages = try await freshSnapshotMessages(activeSessionId: activeId)
    let allUser = messages.filter { $0["role"]?.stringValue == "user" }.map(messageText)
    let hasFollowUp = allUser.contains { $0.contains("SPIKE-FOLLOWUP") && !$0.contains("[agent-message") }
    let hasSteer = allUser.contains { $0.contains("SPIKE-STEER") && !$0.contains("[agent-message") }
    let followUpIdx = messages.firstIndex {
        $0["role"]?.stringValue == "user" && messageText($0).contains("SPIKE-FOLLOWUP")
    }
    let steerIdx = messages.firstIndex {
        $0["role"]?.stringValue == "user" && messageText($0).contains("SPIKE-STEER")
    }
    let orderEvidence = "steerIdx=\(steerIdx.map(String.init) ?? "nil"), followUpIdx=\(followUpIdx.map(String.init) ?? "nil")"
    checks.check(
        "steer delivered as role:user without agent header",
        hasSteer,
        orderEvidence
    )
    checks.check(
        "follow-up queued as role:user without agent header",
        hasFollowUp,
        orderEvidence
    )

    // 4. Coexists with a terminal client attached to the same session
    let pty = try TerminalClient.attachCLI(agent: activeId)
    defer { pty.terminate() }
    var attachedCount = 0
    for _ in 0..<30 {
        let rows = try await fetchSessions(client)
        attachedCount = rows.first(where: { $0.activeSessionId == activeId })?.attachedClients ?? 0
        if attachedCount >= 2 { break }
        try await Task.sleep(nanoseconds: 250_000_000)
    }
    checks.check(
        "terminal client attached concurrently",
        attachedCount >= 2,
        "attachedClients=\(attachedCount)"
    )
    let coexistBaseline = watcher.agentEndCount(for: activeId)
    _ = try await client.prompt(
        activeSessionId: activeId,
        message: "reply with exactly: OK-COEXIST"
    )
    let coexistDone = await watcher.waitForAgentEnds(
        sessionId: activeId,
        targetCount: coexistBaseline + 1,
        timeout: 90
    )
    pty.terminate()
    checks.check(
        "send works while terminal client is attached",
        coexistDone,
        "turn completed with attachedClients=\(attachedCount)"
    )

    // 5. Disconnecting leaves the session running
    client.disconnect()
    try await Task.sleep(nanoseconds: 1_500_000_000)
    let checkerWatcher = EventWatcher()
    let checker = try makeClient { checkerWatcher.handle($0) }
    defer { checker.disconnect() }
    var rows = try await fetchSessions(checker)
    var row = rows.first(where: { $0.activeSessionId == activeId })
    checks.check(
        "session keeps running after client disconnects",
        row != nil && row?.lifecycle == "live",
        "lifecycle=\(row?.lifecycle ?? "absent")"
    )

    // 6. Offline session: stop it, open saved session via daemon, verify history + send
    try await checker.kill(activeSessionId: activeId)
    var stopped = false
    for _ in 0..<20 {
        rows = try await fetchSessions(checker)
        row = rows.first(where: { $0.activeSessionId == activeId })
        if row == nil || row?.lifecycle != "live" {
            stopped = true
            break
        }
        try await Task.sleep(nanoseconds: 250_000_000)
    }
    checks.check("session stopped for offline test", stopped, "no longer live")

    let resumedId = try await checker.openSavedSession(sessionPath: sessionFile)
    let resumed = try await checker.attach(activeSessionId: resumedId)
    let resumedUsers = resumed.messages.filter { $0["role"]?.stringValue == "user" }.map(messageText)
    let historyPresent = resumed.messages.count > 0
        && resumedUsers.contains { $0.contains(idleMarker) }
    checks.check(
        "offline session opens through daemon with history",
        historyPresent,
        "messages=\(resumed.messages.count) chunks=\(resumed.chunkCount)"
    )

    let offlineBaseline = checkerWatcher.agentEndCount(for: resumedId)
    _ = try await checker.prompt(
        activeSessionId: resumedId,
        message: "reply with exactly: OK-OFFLINE"
    )
    let offlineDone = await checkerWatcher.waitForAgentEnds(
        sessionId: resumedId,
        targetCount: offlineBaseline + 1,
        timeout: 90
    )
    checks.check(
        "send to woken offline session",
        offlineDone,
        "turn completed after openSavedSession"
    )

    // 7. Cleanup
    if !keep {
        try await checker.kill(activeSessionId: resumedId)
        try await checker.deleteSavedSession(sessionPath: sessionFile)
        let gone = !FileManager.default.fileExists(atPath: sessionFile)
        checks.check("throw-away session cleaned up", gone, gone ? "stopped and deleted" : "file still present")
    }

    print("== scenario result: \(checks.passed) passed, \(checks.failed) failed ==")
    if checks.failed > 0 {
        exit(1)
    }
}

// MARK: - Argument parsing

func optionValue(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else {
        return nil
    }
    return arguments[index + 1]
}

func optionFlag(_ name: String) -> Bool {
    arguments.contains(name)
}

func positionals(after index: Int) -> [String] {
    var rest = Array(arguments.dropFirst(index + 1))
    if let first = rest.firstIndex(where: { $0.hasPrefix("--") }) {
        rest = Array(rest[..<first])
    }
    return rest
}

let command = arguments.first ?? ""

do {
    switch command {
    case "hello":
        try await runHello()
    case "list":
        try await runList(all: optionFlag("--all"))
    case "create":
        try await runCreate(
            model: optionValue("--model"),
            cwd: optionValue("--cwd") ?? FileManager.default.temporaryDirectory.path
        )
    case "attach":
        guard arguments.count > 1 else { fail("attach needs an id") }
        try await runAttach(
            activeSessionId: arguments[1],
            seconds: Double(optionValue("--seconds") ?? "5") ?? 5
        )
    case "prompt", "follow-up", "steer":
        guard arguments.count > 2 else { fail("\(command) needs an id and a message") }
        let message = positionals(after: 1).joined(separator: " ")
        try await runSend(
            kind: command,
            activeSessionId: arguments[1],
            message: message,
            wait: Double(optionValue("--wait") ?? "60") ?? 60
        )
    case "resume":
        guard arguments.count > 1 else { fail("resume needs a session path") }
        try await runResume(sessionPath: arguments[1])
    case "kill":
        guard arguments.count > 1 else { fail("kill needs an id") }
        try await runKill(activeSessionId: arguments[1])
    case "delete-saved":
        guard arguments.count > 1 else { fail("delete-saved needs a session path") }
        try await runDeleteSaved(sessionPath: arguments[1])
    case "scenario":
        try await runScenario(
            existingSessionId: optionValue("--session"),
            model: optionValue("--model"),
            cwd: optionValue("--cwd") ?? FileManager.default.temporaryDirectory.path,
            keep: optionFlag("--keep")
        )
    default:
        usage()
    }
} catch {
    fail(String(describing: error))
}
