import Foundation
import Testing
@testable import FleetCore

/// The issue #534 contract: the composer draft's editor identity — what the
/// IME deferral of #476 keys on — survives the row rekeys that rekey the
/// draft itself (a provisional row gaining its durable key, a verified bot
/// rename, a bot tab reclassification), and stays distinct per row so a
/// genuine draft switch is still detected. Driven through a real
/// `FleetViewModel` with fixture rosters, the same shape the #476 tests use.
@MainActor
struct DraftIdentityTests {
    @Test func provisionalRekeyKeepsTheDraftIdentity() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let lister = FakeLister()
        let fleetFile = writeFleetJSON(dir, botsJSON: "")
        let vm = FleetViewModel(
            store: StateStore(url: dir.appendingPathComponent("state.json")),
            rosterService: RosterService(fleetFile: fleetFile, lister: lister),
            attacher: NoAttach()
        )
        defer { vm.stop() }

        // A live-only row (no durable id yet) is selected and composing.
        lister.setSessions([
            DaemonSessionInfo(activeSessionId: "live-1", sessionId: nil, hasLiveWorker: true)
        ])
        await vm.refreshNow()
        vm.setVisibleList(.sessions)
        vm.select("live-1")
        vm.setDraft("Composing mid-rekey", for: "live-1")
        let identity = vm.draftIdentity(for: "live-1")
        #expect(!identity.isEmpty)

        // The roster confirms the durable key for the same live worker: the
        // row rekeys, the draft follows, and the identity follows the draft.
        lister.setSessions([
            DaemonSessionInfo(activeSessionId: "live-1", sessionId: "durable-1", hasLiveWorker: true)
        ])
        await vm.refreshNow()
        #expect(vm.selectedKey == "durable-1")
        #expect(vm.draft(for: "durable-1") == "Composing mid-rekey")
        #expect(vm.draftIdentity(for: "durable-1") == identity)
    }

    @Test func verifiedBotRenameKeepsTheDraftIdentity() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let lister = FakeLister()
        let fleetFile = writeFleetJSON(dir, botsJSON: #"""
            {"name": "bot-old", "sessionId": "fake-session-old", "status": "active"}
            """#)
        let vm = FleetViewModel(
            store: StateStore(url: dir.appendingPathComponent("state.json")),
            rosterService: RosterService(fleetFile: fleetFile, lister: lister),
            attacher: NoAttach()
        )
        defer { vm.stop() }

        await vm.refreshNow()
        vm.select("bot-old")
        vm.setDraft("Composing mid-rename", for: "bot-old")
        let identity = vm.draftIdentity(for: "bot-old")

        // fleet.json renames the bot and lists the old name as previous.
        _ = writeFleetJSON(dir, botsJSON: #"""
            {"name": "bot-new", "sessionId": "fake-session-old", "status": "active",
             "previousNames": ["bot-old"]}
            """#)
        await vm.refreshNow()
        #expect(vm.selectedKey == "bot-new")
        #expect(vm.draft(for: "bot-new") == "Composing mid-rename")
        #expect(vm.draftIdentity(for: "bot-new") == identity)
    }

    @Test func tabReclassificationKeepsTheDraftIdentity() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let lister = FakeLister()
        let fleetFile = writeFleetJSON(dir, botsJSON: #"""
            {"name": "bot-mover", "sessionId": "fake-session-mover", "status": "active"}
            """#)
        let vm = FleetViewModel(
            store: StateStore(url: dir.appendingPathComponent("state.json")),
            rosterService: RosterService(fleetFile: fleetFile, lister: lister),
            attacher: NoAttach()
        )
        defer { vm.stop() }

        await vm.refreshNow()
        vm.select("bot-mover")
        vm.setDraft("Composing mid-reclass", for: "bot-mover")
        let identity = vm.draftIdentity(for: "bot-mover")

        // The bot gains the long-running label and leaves the Bots tab; the
        // row keeps the same key but changes list, and the identity follows.
        _ = writeFleetJSON(dir, botsJSON: #"""
            {"name": "bot-mover", "sessionId": "fake-session-mover", "status": "active",
             "labels": ["long-running"]}
            """#)
        await vm.refreshNow()
        #expect(vm.selectedEntry == nil)
        vm.setVisibleList(.longRunning)
        #expect(vm.selectedEntry?.kind == .longRunning)
        #expect(vm.draft(for: "bot-mover") == "Composing mid-reclass")
        #expect(vm.draftIdentity(for: "bot-mover") == identity)
    }

    @Test func differentRowsHoldDistinctStableIdentities() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let lister = FakeLister()
        let fleetFile = writeFleetJSON(dir, botsJSON: #"""
            {"name": "bot-a", "sessionId": "fake-session-a", "status": "active"},
            {"name": "bot-b", "sessionId": "fake-session-b", "status": "active"}
            """#)
        let vm = FleetViewModel(
            store: StateStore(url: dir.appendingPathComponent("state.json")),
            rosterService: RosterService(fleetFile: fleetFile, lister: lister),
            attacher: NoAttach()
        )
        defer { vm.stop() }

        await vm.refreshNow()
        // Two empty drafts still carry different identities, so the #476
        // deferral keeps catching a switch between them; asking twice is
        // stable within the row.
        let a = vm.draftIdentity(for: "bot-a")
        let b = vm.draftIdentity(for: "bot-b")
        #expect(!a.isEmpty)
        #expect(a != b)
        #expect(vm.draftIdentity(for: "bot-a") == a)
    }
}

// MARK: - Fixtures (same shapes as the neighboring roster tests)

private func makeTempDir(_ prefix: String = "pf-draft-identity") -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func writeFleetJSON(_ dir: URL, botsJSON: String) -> FleetFile {
    let url = dir.appendingPathComponent("fleet/fleet.json")
    try! FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let payload = "{\"version\": 1, \"bots\": [\(botsJSON)]}"
    try! Data(payload.utf8).write(to: url)
    return FleetFile(url: url)
}

private final class FakeLister: SessionLister, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [DaemonSessionInfo] = []

    func setSessions(_ sessions: [DaemonSessionInfo]) {
        lock.withLock { self.sessions = sessions }
    }

    func listSessions() async throws -> [DaemonSessionInfo] {
        lock.withLock { sessions }
    }
}

private struct NoAttach: SessionAttacher {
    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        throw CancellationError()
    }
}
