import Foundation
import Testing
@testable import FleetCore

@Suite struct RosterRowShapeTests {
    struct Shape: Sendable, CustomStringConvertible {
        let label: String
        let target: Identity
        let row: JSONValue
        var otherRows: [JSONValue] = []
        var previousSessionIDs: [String] = []
        var retireSelector: String? = nil
        let root: Bool
        let rebirth: Bool
        let retire: RetireWorkerTarget
        let canContinue: Bool

        var description: String { label }
    }

    struct Identity: Sendable {
        let tag: String
        var name: String { "fake-bot-\(tag)" }
        var durable: String { "fake-store-\(tag)" }
        var live: String { "fake-live-\(tag)" }
        var worker: String { "fake-worker-\(tag)" }
        var file: String { "/tmp/fake-roster/\(tag).jsonl" }
    }

    static let shapes: [Shape] = {
        let normal = Identity(tag: "normal")
        let offline = Identity(tag: "offline")
        let recovering = Identity(tag: "recovering")
        let created = Identity(tag: "created")
        let predecessor = Identity(tag: "predecessor")
        let successor = Identity(tag: "successor")
        let child = Identity(tag: "child")
        var childFields = liveFields(child)
        childFields["firstMessage"] = nil
        childFields["rlmDepth"] = .int(1)
        childFields["runtimeKind"] = .string("subagent")
        childFields["rlmChildId"] = .string("fake-child-selector")
        childFields["parentActiveSessionId"] = .string(normal.live)
        childFields["parentSessionId"] = .string(normal.durable)
        childFields["parentSessionPath"] = .string(normal.file)
        return [
            Shape(label: "live root", target: normal, row: .object(liveFields(normal)),
                  root: true, rebirth: true, retire: .live(normal.live), canContinue: true),
            // Observed named saved root: it has no worker fields, so it is not live action proof.
            Shape(label: "offline root", target: offline, row: .object(savedFields(offline)),
                  root: true, rebirth: false, retire: .offline, canContinue: false),
            // Observed saved lineage root: the header path survives while the worker fields do not.
            Shape(label: "offline lineage root", target: created,
                  row: .object(savedFields(created, lineage: normal.file)),
                  root: true, rebirth: false, retire: .offline, canContinue: false),
            // Daemon supervisor/sessions.rs: worker_summary -> offline_summary emits this
            // placeholder after a failed get_state, with no depth or durable worker binding.
            Shape(label: "recovering worker", target: recovering, row: .object([
                "id": .string(recovering.live), "sessionId": .string(""), "lifecycle": .string("recovering"),
                "activity": .string("idle"), "cwd": .string(""), "isSessionActive": .bool(false),
                "isStreaming": .bool(false), "isCompacting": .bool(false), "attachedClients": .int(0),
                "messageCount": .int(0), "sessionActions": actions,
            ]), retireSelector: recovering.live,
                  root: false, rebirth: false, retire: .unverified, canContinue: false),
            // Observed depth-zero root created by another session: a lineage path is not a child marker.
            Shape(label: "created root", target: created, row: .object(liveFields(created, lineage: normal.file)),
                  otherRows: [.object(liveFields(normal))],
                  root: true, rebirth: true, retire: .live(created.live), canContinue: true),
            // Observed rebirth shape: the successor is a live lineage root, and the
            // fleet entry's previousSessionIds points to the saved predecessor.
            Shape(label: "reborn successor", target: successor,
                  row: .object(liveFields(successor, lineage: predecessor.file)),
                  otherRows: [.object(savedFields(predecessor, lifecycle: "archived"))],
                  previousSessionIDs: [predecessor.durable],
                  root: true, rebirth: true, retire: .live(successor.live), canContinue: true),
            // Observed live subagent: depth and the parent/child selectors identify a child, not a root.
            Shape(label: "live subagent", target: child, row: .object(childFields),
                  otherRows: [.object(liveFields(normal))],
                  root: false, rebirth: false, retire: .unverified, canContinue: false),
        ]
    }()

    @Test(arguments: shapes) func decisionsAgreeWithWireShape(_ shape: Shape) async throws {
        let target = shape.target
        let rows = [shape.row] + shape.otherRows
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("fleet.json")
        let fleet: JSONValue = .object(["bots": .array([.object([
            "name": .string(target.name), "sessionId": .string(target.durable), "status": .string("active"),
            "previousNames": .array([]), "previousSessionIds": .array(shape.previousSessionIDs.map(JSONValue.string)),
        ])])])
        try JSONEncoder().encode(fleet).write(to: url)
        let roster = RosterService(fleetFile: FleetFile(url: url), lister: FixtureLister(raw: rows))
        let snapshot = await roster.refresh()
        let rebirth = try #require(snapshot.rebirthEvidence)

        #expect(DaemonRootShape.isRoot(shape.row) == shape.root, "\(shape): root shape")
        let eligible = rebirth.idleRoot(name: target.name, sessionId: target.durable, activeSessionId: target.live)
        #expect((eligible != nil) == shape.rebirth, "\(shape): Rebirth eligibility")
        let retire = await roster.retireWorkerTarget(sessionId: shape.retireSelector ?? target.durable)
        #expect(retire == shape.retire, "\(shape): Retire target")
        // Hold attachment proof fixed to exercise the roster gate of Continue availability,
        // even when the candidate list row itself is not valid attachment evidence.
        let attached = try #require(ContinueRoot(snapshot: attachSnapshot(target), durableID: target.durable,
                                                 liveID: target.live))
        #expect(attached.idleRow(in: rows, scope: .roster) == (shape.canContinue ? shape.row : nil),
                "\(shape): Continue availability")
        #expect(snapshot.rebornBotNames == (shape.previousSessionIDs.isEmpty ? [] : [target.name]))
    }

    private static let timestamp = "2000-01-01T00:00:00Z"
    private static let actions: JSONValue = .object(["queuedCount": .int(0), "steering": .array([]), "followUps": .array([])])

    // Observed named, passivated root fields. Worker-only fields are absent, not null.
    private static func savedFields(_ id: Identity, lifecycle: String = "live", lineage: String? = nil) -> [String: JSONValue] {
        var row: [String: JSONValue] = [
            "id": .string(id.durable), "activeSessionId": .string(id.durable), "sessionId": .string(id.durable),
            "sessionName": .string(id.name), "sessionFile": .string(id.file), "cwd": .string("/tmp/fake-roster"),
            "rlmDepth": .int(0), "lifecycle": .string(lifecycle), "activity": .string("idle"),
            "isSessionActive": .bool(false), "isStreaming": .bool(false), "isCompacting": .bool(false),
            "attachedClients": .int(0), "messageCount": .int(2), "sessionActions": actions,
            "created": .string(timestamp), "modified": .string(timestamp), "firstMessage": .string("Fixture only."),
            "thinkingLevel": .string("off"),
            "usage": .object(["inputTokens": .int(2), "outputTokens": .int(1), "cost": .double(0.01)]),
        ]
        row["parentSessionPath"] = lineage.map(JSONValue.string)
        return row
    }

    // Observed ready, named root fields (the saved fields also appear on live rows).
    private static func liveFields(_ id: Identity, lineage: String? = nil) -> [String: JSONValue] {
        savedFields(id, lineage: lineage).merging([
            "id": .string(id.live), "activeSessionId": .string(id.live), "runtimeKind": .string("top-level"),
            "workerState": .string("ready"), "workerInstanceId": .string(id.worker), "workerPid": .int(42),
            "lastActivityAt": .string(timestamp), "rosterDeltaSequence": .int(1), "unfinishedActionCount": .int(0),
            "anthropicWarningShown": .bool(false), "hasRegisteredCronJob": .bool(false),
            "isRunningTools": .bool(false), "isBashRunning": .bool(false), "isQuotaParked": .bool(false),
            "hasRunningSubagents": .bool(false), "toolUseCount": .int(1),
            "model": .object(["id": .string("fake-model-id"), "name": .string("Fake model"),
                              "api": .string("fake-api"), "provider": .string("fake-provider"), "reasoning": .bool(false)]),
        ]) { _, live in live }
    }

    private func attachSnapshot(_ id: Identity) -> DaemonSnapshot {
        let generation = "fake-cursor-generation"
        var result = DaemonSnapshot(activeSessionId: id.live, sessionFile: nil, snapshot: .object([
            "activeSessionId": .string(id.live), "summary": .object(Self.liveFields(id)),
            "state": .object(["activeSessionId": .string(id.live), "sessionId": .string(id.durable)]),
            "lastEventCursor": .object(["generation": .string(generation), "sequence": .int(1)]),
            "lastEventSequence": .int(1),
        ]), messages: [], lastEventSequence: 1, lastEventGeneration: generation, chunkCount: 0)
        result.hasVerifiedAttachIdentity = true
        return result
    }

    private struct FixtureLister: RawSessionLister {
        let raw: [JSONValue]

        func listSessions() async throws -> [DaemonSessionInfo] { raw.compactMap { DaemonSessionInfo(value: $0) } }

        func listSessionRows() async throws -> (rows: [DaemonSessionInfo], raw: [JSONValue]?) {
            (try await listSessions(), raw)
        }
    }
}
