import Foundation
import Testing
@testable import FleetCore

// Unit tests for issue #157: switching to another chat must not flash bare
// voice-clip bubbles while the selected conversation's initial transcript is
// still loading. Voice clips load synchronously from disk on selection, so
// without the load gate `conversationItems` briefly contains only the clips
// until the attach snapshot replaces the empty transcript. These tests drive
// the attach lifecycle with a gated fake attacher so the in-flight window is
// observed deterministically, and verify the settled states (attached with a
// transcript, attached but genuinely empty, failed attach, offline row) where
// clips must merge chronologically as before (issue #127). No real daemon,
// microphone or network is ever touched.

private func makeTempDir(_ prefix: String = "pf-clipgate") -> URL {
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

// MARK: - Fakes

private final class GateSessionLister: SessionLister, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [DaemonSessionInfo]

    init(sessions: [DaemonSessionInfo] = []) {
        self.sessions = sessions
    }

    func listSessions() async throws -> [DaemonSessionInfo] {
        lock.withLock { sessions }
    }
}

private struct NoopAttachedHandle: AttachedSessionHandle {
    func startDeliveringEvents() {}
    func detach() async {}
}

/// Attacher that parks every attach until the test resolves it, so the view
/// model observably sits in the `.attaching` window of issue #157 instead of
/// racing to a settled state.
private final class GatedAttacher: SessionAttacher, @unchecked Sendable {
    private struct Pending {
        let continuation: CheckedContinuation<AttachResult, Error>
    }

    private let lock = NSLock()
    private var pending: [Pending] = []

    var pendingCount: Int {
        lock.withLock { pending.count }
    }

    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock { pending.append(Pending(continuation: continuation)) }
        }
    }

    /// Completes the oldest parked attach with a snapshot.
    func resolve(with snapshot: DaemonSnapshot) {
        let waiter = lock.withLock { pending.isEmpty ? nil : pending.removeFirst() }
        waiter?.continuation.resume(
            returning: AttachResult(snapshot: snapshot, handle: NoopAttachedHandle())
        )
    }

    /// Fails the oldest parked attach.
    func fail(_ error: Error) {
        let waiter = lock.withLock { pending.isEmpty ? nil : pending.removeFirst() }
        waiter?.continuation.resume(throwing: error)
    }
}

private func gatedSnapshot(sessionId: String, messages: [JSONValue]) -> DaemonSnapshot {
    DaemonSnapshot(
        activeSessionId: sessionId,
        sessionFile: "/tmp/\(sessionId).jsonl",
        snapshot: .object([
            "state": .object(["status": .string("idle")]),
        ]),
        messages: messages,
        lastEventSequence: 3,
        lastEventGeneration: "g1",
        chunkCount: 1
    )
}

/// A transcript whose user message precedes and whose assistant message
/// follows the clip timestamps used below, so a correctly merged projection
/// interleaves the clip between them.
private func transcriptMessages() -> [JSONValue] {
    [
        .object([
            "role": .string("user"),
            "content": .string("Morning question"),
            "timestamp": .string("2026-03-01T10:00:00Z"),
        ]),
        .object([
            "role": .string("assistant"),
            "content": .string("Evening answer"),
            "timestamp": .string("2026-03-01T10:06:00Z"),
        ]),
    ]
}

/// Builds a view model over two online bots (`bot-alpha` on `live-alpha`,
/// `bot-beta` on `live-beta`) and a clip store that already holds one saved
/// clip for `bot-alpha`, recorded between the two transcript messages.
@MainActor
private func makeClipGateViewModel(
    dir: URL,
    lister: GateSessionLister,
    attacher: GatedAttacher
) throws -> (vm: FleetViewModel, clip: VoiceClipItem) {
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "fake-session-beta", "status": "active"}
    """#)
    let clipStore = VoiceClipStore(baseDirectory: dir)
    let clip = try clipStore.save(
        wavData: makeWavData(samples: Array(repeating: Int16(12_000), count: 8_000)),
        targetKey: "bot-alpha",
        timestamp: isoDate("2026-03-01T10:03:00Z")
    )
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        voiceClipStore: clipStore
    )
    return (vm, clip)
}

private func onlineSessions() -> [DaemonSessionInfo] {
    [
        DaemonSessionInfo(
            activeSessionId: "live-alpha",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-03-01T09:00:00Z")
        ),
        DaemonSessionInfo(
            activeSessionId: "live-beta",
            sessionId: "fake-session-beta",
            activity: "idle",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-03-01T08:00:00Z")
        ),
    ]
}

/// Tags each item with a short kind name, so order assertions read as a
/// sequence instead of generated ids.
private func kindTags(_ items: [ConversationItem]) -> [String] {
    items.map { item in
        switch item {
        case .startPrompt: return "start"
        case .user: return "user"
        case .assistant: return "assistant"
        case .voiceClip: return "clip"
        default: return "other"
        }
    }
}

// MARK: - Load gate while the initial transcript is in flight

@Test @MainActor func switchingHoldsDiskClipsBackUntilTheTranscriptArrives() async throws {
    let dir = makeTempDir()
    let lister = GateSessionLister(sessions: onlineSessions())
    let attacher = GatedAttacher()
    let (vm, clip) = try makeClipGateViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()

    // bot-alpha is auto-selected and its attach parks in flight: the disk
    // clip is loaded for the row, but the projection stays empty — no bare
    // clip bubbles flash while the transcript is still loading (issue #157).
    #expect(vm.selectedKey == "bot-alpha")
    #expect(vm.connectionState == .attaching)
    let parked = await waitUntil { attacher.pendingCount == 1 }
    #expect(parked)
    #expect(vm.voiceClipsByKey["bot-alpha"]?.map(\.id) == [clip.id])
    #expect(vm.conversationItems.isEmpty)

    // The snapshot arrives: the transcript and the clip appear together,
    // interleaved chronologically between the two messages (issue #127).
    attacher.resolve(with: gatedSnapshot(sessionId: "live-alpha", messages: transcriptMessages()))
    let attached = await waitUntil { vm.connectionState == .attached }
    #expect(attached)
    #expect(kindTags(vm.conversationItems) == ["start", "clip", "assistant"])
}

@Test @MainActor func clipsAppearOnTheirOwnOnceAnEmptyTranscriptLoads() async throws {
    let dir = makeTempDir("pf-clipgate-empty")
    let lister = GateSessionLister(sessions: onlineSessions())
    let attacher = GatedAttacher()
    let (vm, clip) = try makeClipGateViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    #expect(vm.connectionState == .attaching)
    let parked = await waitUntil { attacher.pendingCount == 1 }
    #expect(parked)
    #expect(vm.conversationItems.isEmpty)

    // A genuinely empty brand-new session: the load resolves with no
    // messages, and the recorded clip is the transcript's only content.
    attacher.resolve(with: gatedSnapshot(sessionId: "live-alpha", messages: []))
    let attached = await waitUntil { vm.connectionState == .attached }
    #expect(attached)
    #expect(vm.conversation.items.isEmpty)
    #expect(vm.conversationItems.map(\.id) == [clip.id])
}

@Test @MainActor func aFailedAttachStillShowsTheSavedClips() async throws {
    let dir = makeTempDir("pf-clipgate-error")
    let lister = GateSessionLister(sessions: onlineSessions())
    let attacher = GatedAttacher()
    let (vm, clip) = try makeClipGateViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    #expect(vm.connectionState == .attaching)
    let parked = await waitUntil { attacher.pendingCount == 1 }
    #expect(parked)
    #expect(vm.conversationItems.isEmpty)

    // The attach fails: the load has settled (it will not bring a
    // transcript), so the clips stay reachable instead of being hidden
    // behind the failure forever.
    attacher.fail(DaemonClient.ClientError.daemonRefusal("attach", "daemon said no"))
    let failed = await waitUntil {
        if case .error = vm.connectionState { return true }
        return false
    }
    #expect(failed)
    #expect(vm.conversationItems.map(\.id) == [clip.id])
}

@Test @MainActor func offlineRowsShowTheirClipsWithoutAnAttach() async throws {
    let dir = makeTempDir("pf-clipgate-offline")
    // No live daemon sessions: both rows are offline, so selection never
    // starts an attach and the clips merge at once.
    let lister = GateSessionLister(sessions: [])
    let attacher = GatedAttacher()
    let (vm, clip) = try makeClipGateViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()

    #expect(vm.selectedKey == "bot-alpha")
    #expect(vm.connectionState == .offline)
    #expect(attacher.pendingCount == 0)
    #expect(vm.conversationItems.map(\.id) == [clip.id])
}

@Test @MainActor func switchingBackAndForthKeepsTheGatePerRowLoad() async throws {
    let dir = makeTempDir("pf-clipgate-switch")
    let lister = GateSessionLister(sessions: onlineSessions())
    let attacher = GatedAttacher()
    let (vm, clip) = try makeClipGateViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()

    // Let alpha's first load settle, then switch away and back: the gate
    // applies to every fresh row load, not just the first one.
    let firstParked = await waitUntil { attacher.pendingCount == 1 }
    #expect(firstParked)
    attacher.resolve(with: gatedSnapshot(sessionId: "live-alpha", messages: transcriptMessages()))
    let attachedFirst = await waitUntil { vm.connectionState == .attached }
    #expect(attachedFirst)
    #expect(kindTags(vm.conversationItems) == ["start", "clip", "assistant"])

    // beta (no saved clips): its own load parks and shows an empty pane.
    vm.select("bot-beta")
    #expect(vm.selectedKey == "bot-beta")
    #expect(vm.connectionState == .attaching)
    #expect(vm.conversationItems.isEmpty)
    let betaParked = await waitUntil { attacher.pendingCount == 1 }
    #expect(betaParked)
    attacher.resolve(with: gatedSnapshot(sessionId: "live-beta", messages: []))
    let betaAttached = await waitUntil { vm.connectionState == .attached }
    #expect(betaAttached)
    #expect(vm.conversationItems.isEmpty)

    // Back to alpha: the saved clip reloads from the store but is held back
    // while the re-selected row's transcript reloads…
    vm.select("bot-alpha")
    #expect(vm.connectionState == .attaching)
    #expect(vm.voiceClipsByKey["bot-alpha"]?.isEmpty == false)
    #expect(vm.conversationItems.isEmpty)
    let alphaParked = await waitUntil { attacher.pendingCount == 1 }
    #expect(alphaParked)
    attacher.resolve(with: gatedSnapshot(sessionId: "live-alpha", messages: transcriptMessages()))
    let attachedAgain = await waitUntil { vm.connectionState == .attached }
    #expect(attachedAgain)
    // …then interleaved again once it arrives.
    #expect(kindTags(vm.conversationItems) == ["start", "clip", "assistant"])
    #expect(vm.conversationItems.contains { $0.id == clip.id })
}
