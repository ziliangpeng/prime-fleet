import CryptoKit
import Darwin
import Foundation
import os
import Testing
@testable import FleetCore

// state.json persistence rules from requirements/system/persistence.md.

private func temporaryStateURL() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("prime-fleet-tests-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent("state.json")
}

private func date(_ s: String) -> Date {
    ISO8601DateFormatter().date(from: s)!
}

private func fullState() -> AppState {
    var state = AppState()
    state.pinned = ["bot-beta", "bot-alpha"]
    state.lastSentAt = ["bot-alpha": date("2026-02-01T00:00:00Z")]
    state.lastSeenAt = ["bot-beta": date("2026-02-02T00:00:00Z")]
    state.selected = "bot-alpha"
    state.pinnedOrderLocked = false
    state.wakePrompt = "Wake up."
    state.sessionsList = SidebarListState(
        pinned: ["fake-session-notes"],
        lastSentAt: ["fake-session-notes": date("2026-02-03T00:00:00Z")],
        lastSeenAt: ["fake-session-notes": date("2026-02-04T00:00:00Z")],
        selected: "fake-session-notes"
    )
    state.longRunningList = SidebarListState(
        pinned: ["bot-long-alpha"],
        lastSentAt: ["bot-long-alpha": date("2026-02-05T00:00:00Z")],
        lastSeenAt: ["bot-long-alpha": date("2026-02-06T00:00:00Z")],
        selected: "bot-long-alpha"
    )
    state.cronList = SidebarListState(
        pinned: ["bot-cron-alpha"],
        lastSentAt: ["bot-cron-alpha": date("2026-02-07T00:00:00Z")],
        lastSeenAt: ["bot-cron-alpha": date("2026-02-08T00:00:00Z")],
        selected: "bot-cron-alpha",
        pinnedOrderLocked: false
    )
    state.sidebarList = .sessions
    return state
}

@Test func saveAndLoadRoundTripsEveryField() throws {
    let store = StateStore(url: temporaryStateURL())
    let original = fullState()
    try store.save(original)
    #expect(store.load() == original)

    let saved = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: store.url))
    #expect(saved["version"] == .int(2))
    #expect(saved["pinnedOrderLocked"] == nil)
    #expect(saved.at("bots", "pinnedOrderLocked") == .bool(false))
    #expect(saved.at("sessions", "pinnedOrderLocked") == nil)
    #expect(saved.at("longRunning", "pinnedOrderLocked") == nil)
    #expect(saved.at("cron", "pinnedOrderLocked") == .bool(false))
}

@Test(arguments: [SidebarListKind.longRunning, .cron])
func unlockedEmptyTabIsNotOmitted(kind: SidebarListKind) throws {
    let store = StateStore(url: temporaryStateURL())
    var state = AppState()
    state.updateList(kind, with: SidebarListState(pinnedOrderLocked: false))
    try store.save(state)

    let saved = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: store.url))
    #expect(saved[kind.rawValue] == .object([
        "pinned": .array([]), "lastSentAt": .object([:]), "lastSeenAt": .object([:]),
        "pinnedOrderLocked": .bool(false),
    ]))
    let other = kind == .cron ? SidebarListKind.longRunning : .cron
    #expect(saved[other.rawValue] == nil)
    #expect(store.load() == state)
}

@Test func legacyTierStateKeysAreIgnoredOnLoadAndDroppedOnSave() throws {
    // Issue #399 removed the per-session tier feature; state files written
    // while it existed still carry its keys. They must decode cleanly
    // (silently ignored, like any other removed key) and disappear on the
    // next save. The key names are assembled from parts so this file carries
    // no literal trace of them.
    let tierKeys = (bySession: ["agent", "Effort", "BySession"].joined(),
                    origins: ["agent", "Effort", "Origins"].joined(),
                    pending: ["pending", "Balanced", "Session", "IDs"].joined())
    let store = StateStore(url: temporaryStateURL())
    let original = fullState()
    try store.save(original)

    var root = try JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: store.url))
    root[tierKeys.bySession] = .object(["fake-session-notes": .string("deep")])
    root[tierKeys.origins] = .object(["fake-session-notes": .string("interactiveDefault")])
    root[tierKeys.pending] = .array([.string("fake-session-notes")])
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(root).write(to: store.url, options: .atomic)

    let loaded = store.load()
    #expect(loaded == original)

    try store.save(loaded)
    let resaved = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: store.url))
    #expect(resaved[tierKeys.bySession] == nil)
    #expect(resaved[tierKeys.origins] == nil)
    #expect(resaved[tierKeys.pending] == nil)
}

@Test func missingFileLoadsAsEmptyState() {
    let store = StateStore(url: temporaryStateURL())
    #expect(store.load() == AppState())
}

@Test func corruptFileLoadsAsEmptyState() throws {
    let store = StateStore(url: temporaryStateURL())
    try FileManager.default.createDirectory(at: store.url.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    for bad in [
        "{ not json", "[]", #"{"version":"one"}"#,
        #"{"version":2,"bots":{"pinned":"bot-alpha","pinnedOrderLocked":false}}"#,
    ] {
        try bad.data(using: .utf8)!.write(to: store.url)
        #expect(store.load() == AppState(), "expected empty state for: \(bad)")
    }
}

private final class CorruptStateReports: Sendable {
    private let lock = NSLock()
    nonisolated(unsafe) private var events: [StateStore.CorruptStateRecovery] = []

    func record(_ event: StateStore.CorruptStateRecovery) {
        lock.withLock { events.append(event) }
    }

    var values: [StateStore.CorruptStateRecovery] {
        lock.withLock { events }
    }
}

private enum OriginalReadFault: Sendable {
    case open, read
}

private func stateStoreWithOriginalFaults(
    at url: URL, faults: [OriginalReadFault?], reports: CorruptStateReports
) -> StateStore {
    let remaining = OSAllocatedUnfairLock(initialState: faults)
    return StateStore(url: url, openOriginal: { url in
        let fault = remaining.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        switch fault {
        case .open:
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        case .read:
            return try FileHandle(forWritingTo: url)
        case nil:
            return try FileHandle(forReadingFrom: url)
        }
    }, onCorruptState: reports.record)
}

@Test(arguments: [OriginalReadFault.open, .read])
private func transientLoadFailureKeepsSavedState(fault: OriginalReadFault) throws {
    let url = temporaryStateURL()
    let dir = url.deletingLastPathComponent()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: dir) }
    let original = fullState()
    try StateStore(url: url).save(original)
    let reports = CorruptStateReports()
    let store = stateStoreWithOriginalFaults(at: url, faults: [fault], reports: reports)

    var loaded = store.load()
    #expect(loaded == original)
    loaded.wakePrompt = "New wake prompt."
    try store.save(loaded)

    var expected = original
    expected.wakePrompt = "New wake prompt."
    #expect(StateStore(url: url).load() == expected)
    #expect(reports.values.isEmpty)
    #expect(try fm.contentsOfDirectory(atPath: dir.path) == [url.lastPathComponent])
}

@Test func transientSaveFailureKeepsSavedState() throws {
    let url = temporaryStateURL()
    let dir = url.deletingLastPathComponent()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: dir) }
    try StateStore(url: url).save(fullState())
    let reports = CorruptStateReports()
    let store = stateStoreWithOriginalFaults(at: url, faults: [nil, .read], reports: reports)

    var loaded = store.load()
    #expect(loaded == fullState())
    loaded.wakePrompt = "New wake prompt."
    try store.save(loaded)

    #expect(StateStore(url: url).load() == loaded)
    #expect(reports.values.isEmpty)
    #expect(try fm.contentsOfDirectory(atPath: dir.path) == [url.lastPathComponent])
}

@Test func healedSaveRetryStillBacksUpAfterBothLoadReadsFail() throws {
    let url = temporaryStateURL()
    let dir = url.deletingLastPathComponent()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: dir) }
    try StateStore(url: url).save(fullState())
    let original = try Data(contentsOf: url)
    let reports = CorruptStateReports()
    let store = stateStoreWithOriginalFaults(at: url, faults: [.open, .read, .open], reports: reports)

    let loaded = store.load()
    #expect(loaded == AppState())
    #expect(reports.values == [.backupFailed(url)])
    #expect(try Data(contentsOf: url) == original)

    try store.save(loaded)

    let backup = corruptBackupURL(for: url, data: original)
    #expect(reports.values == [.backupFailed(url), .backedUp(backup)])
    #expect(try Data(contentsOf: backup) == original)
    #expect(StateStore(url: url).load() == loaded)
}

@Test func transientFutureStateLoadFailureUsesOrdinaryVersionBackup() throws {
    let url = temporaryStateURL()
    let dir = url.deletingLastPathComponent()
    let fm = FileManager.default
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let original = Data(#"{"version":99,"bots":{"pinned":"fake future representation"}}"#.utf8)
    try original.write(to: url)
    let reports = CorruptStateReports()
    let store = stateStoreWithOriginalFaults(at: url, faults: [.read], reports: reports)

    let loaded = store.load()
    #expect(loaded == AppState())
    try store.save(loaded)

    let backup = url.appendingPathExtension("v99")
    #expect(try Data(contentsOf: backup) == original)
    #expect(StateStore(url: url).load() == loaded)
    #expect(reports.values.isEmpty)
    #expect(Set(try fm.contentsOfDirectory(atPath: dir.path)) == [url.lastPathComponent, backup.lastPathComponent])
}

@Test(arguments: ["{ not json }", #"{"version":2,"bots":{"pinned":["bot-alpha"]"#, ""])
func corruptStateIsBackedUpBeforeTheNextSave(contents: String) throws {
    let url = temporaryStateURL()
    let dir = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let original = Data(contents.utf8)
    try original.write(to: url)
    let reports = CorruptStateReports()
    let store = StateStore(url: url, onCorruptState: reports.record)

    #expect(store.load() == AppState())
    guard case .backedUp(let backup)? = reports.values.first else {
        Issue.record("Expected a copy of the corrupt state file")
        return
    }
    let neighbors = try FileManager.default.contentsOfDirectory(atPath: dir.path)
    #expect(Set(neighbors) == [url.lastPathComponent, backup.lastPathComponent])
    #expect(try Data(contentsOf: backup) == original)
    #expect(try Data(contentsOf: url) == original)

    try store.save(fullState())
    #expect(store.load() == fullState())
    #expect(try Data(contentsOf: backup) == original)
    #expect(Set(try FileManager.default.contentsOfDirectory(atPath: dir.path)) == Set(neighbors))
}

@Test(arguments: [0, -1], [false, true])
func unsupportedOldVersionIsBackedUpBeforeReplacement(version: Int, loadFirst: Bool) throws {
    let url = temporaryStateURL()
    let dir = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let original = Data(#"{"version":\#(version),"pinned":["bot-alpha"]}"#.utf8)
    try original.write(to: url)
    // It really decodes as AppState; checking decoder failure alone would miss it.
    #expect(try JSONDecoder().decode(AppState.self, from: original).version == version)
    let reports = CorruptStateReports()
    let store = StateStore(url: url) { recovery in
        reports.record(recovery)
        if case .backedUp(let copy) = recovery {
            #expect((try? Data(contentsOf: url)) == original)
            #expect((try? Data(contentsOf: copy)) == original)
        }
    }
    let backup = corruptBackupURL(for: url, data: original)
    if loadFirst {
        #expect(store.load() == AppState())
        #expect(reports.values == [.backedUp(backup)])
        #expect(try Data(contentsOf: url) == original)
        #expect(try Data(contentsOf: backup) == original)
    }

    try store.save(fullState())
    #expect(reports.values == Array(repeating: .backedUp(backup), count: loadFirst ? 2 : 1))
    #expect(try Data(contentsOf: backup) == original)
    #expect(store.load() == fullState())
    #expect(Set(try FileManager.default.contentsOfDirectory(atPath: dir.path)) == [url.lastPathComponent, backup.lastPathComponent])
}

@Test(.enabled(if: geteuid() != 0), arguments: [false, true])
func unreadableStateCannotBeReplaced(unsearchableParent: Bool) throws {
    let url = temporaryStateURL()
    let dir = url.deletingLastPathComponent()
    let fm = FileManager.default
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let original = Data("{ unreadable fake state".utf8)
    try original.write(to: url)
    let restricted = unsearchableParent ? dir : url
    let restoredMode = unsearchableParent ? 0o700 : 0o600
    try fm.setAttributes([.posixPermissions: unsearchableParent ? 0o600 : 0o000], ofItemAtPath: restricted.path)
    defer { try? fm.setAttributes([.posixPermissions: restoredMode], ofItemAtPath: restricted.path) }
    let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
    let openError = errno
    if fd >= 0 { _ = Darwin.close(fd) }
    try #require(fd == -1 && openError == EACCES)

    let reports = CorruptStateReports()
    let store = StateStore(url: url, onCorruptState: reports.record)
    #expect(store.load() == AppState())
    #expect(reports.values == [.backupFailed(url)])
    #expect(throws: Error.self) { try store.save(fullState()) }
    #expect(reports.values == [.backupFailed(url), .backupFailed(url)])

    try fm.setAttributes([.posixPermissions: restoredMode], ofItemAtPath: restricted.path)
    #expect(try fm.contentsOfDirectory(atPath: dir.path) == [url.lastPathComponent])
    #expect(try Data(contentsOf: url) == original)
    try store.save(fullState())
    let backup = corruptBackupURL(for: url, data: original)
    #expect(reports.values.last == .backedUp(backup))
    #expect(try Data(contentsOf: backup) == original)
    #expect(store.load() == fullState())
}

@Test(.enabled(if: geteuid() != 0))
func readableStateIsBackedUpAfterAnEarlierReadFailure() throws {
    let url = temporaryStateURL()
    let dir = url.deletingLastPathComponent()
    let fm = FileManager.default
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let original = Data(#"{"version":2,"bots":{"pinned":["bot-alpha"]}}"#.utf8)
    try original.write(to: url)
    try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
    let reports = CorruptStateReports()
    let store = StateStore(url: url, onCorruptState: reports.record)
    let writer = store
    #expect(store.load() == AppState())
    #expect(reports.values == [.backupFailed(url)])
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)

    // A successful reread does not make defaults already loaded by another copy safe to save.
    #expect(store.load().pinned == ["bot-alpha"])
    #expect(try fm.contentsOfDirectory(atPath: dir.path) == [url.lastPathComponent])
    try writer.save(AppState())
    let backup = corruptBackupURL(for: url, data: original)
    #expect(reports.values == [.backupFailed(url), .backedUp(backup)])
    #expect(try Data(contentsOf: backup) == original)
    #expect(store.load() == AppState())

    // Successful recovery clears the pending flag: ordinary supported saves create no further copy.
    try writer.save(fullState())
    #expect(reports.values == [.backupFailed(url), .backedUp(backup)])
    #expect(Set(try fm.contentsOfDirectory(atPath: dir.path)) == [url.lastPathComponent, backup.lastPathComponent])
}

@Test(.enabled(if: geteuid() != 0))
func unreadableFutureStateReplacesAStaleVersionBackup() throws {
    let url = temporaryStateURL()
    let dir = url.deletingLastPathComponent()
    let fm = FileManager.default
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let backup = url.appendingPathExtension("v99")
    let original = Data(#"{"version":99,"bots":{"pinned":"fake future representation"}}"#.utf8)
    let earlier = Data(#"{"version":99,"bots":{"pinned":"earlier fake representation"}}"#.utf8)
    try original.write(to: url)
    try earlier.write(to: backup)
    try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
    let reports = CorruptStateReports()
    let store = StateStore(url: url, onCorruptState: reports.record)
    #expect(store.load() == AppState())
    #expect(reports.values == [.backupFailed(url)])
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)

    // The live file is the newest data of that future version — the same tradeoff
    // preserveFutureVersionFile makes — so the stale v99 backup is replaced by it
    // instead of blocking the save.
    try store.save(fullState())
    #expect(reports.values == [.backupFailed(url), .backedUp(backup)])
    #expect(try Data(contentsOf: backup) == original)
    #expect(try fm.attributesOfItem(atPath: backup.path)[.posixPermissions] as? Int == 0o600)
    #expect(store.load() == fullState())
    #expect(Set(try fm.contentsOfDirectory(atPath: dir.path)) == [url.lastPathComponent, backup.lastPathComponent])
}

@Test(.enabled(if: geteuid() != 0))
func staleVersionBackupDoesNotBrickSavesAfterAReadFailure() throws {
    // Issue #422 regression: a stale same-version backup (normal version ping-pong
    // output) plus a failed read used to make every save throw EEXIST until the
    // backup was removed by hand, bricking all state persistence.
    let url = temporaryStateURL()
    let dir = url.deletingLastPathComponent()
    let fm = FileManager.default
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let backup = url.appendingPathExtension("v99")
    let future = Data(#"{"version":99,"bots":{"pinned":"fake future representation"}}"#.utf8)
    try future.write(to: url)
    try Data(#"{"version":99,"bots":{"pinned":"stale fake representation"}}"#.utf8).write(to: backup)
    try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
    let reports = CorruptStateReports()
    let store = StateStore(url: url, onCorruptState: reports.record)
    #expect(store.load() == AppState())
    #expect(reports.values == [.backupFailed(url)])
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)

    try store.save(fullState())
    #expect(reports.values == [.backupFailed(url), .backedUp(backup)])
    #expect(try Data(contentsOf: backup) == future)
    #expect(store.load() == fullState())

    // Not a one-shot reprieve: ordinary saves keep working with no further backup.
    try store.save(fullState())
    #expect(reports.values == [.backupFailed(url), .backedUp(backup)])
    #expect(store.load() == fullState())
}

@Test(.enabled(if: geteuid() != 0))
func undeletableVersionBackupBlocksTheRecoverySaveUntilItIsClearable() throws {
    // The recovery arm's failure path: a squatter the store cannot remove
    // (here a 0500 directory with a file inside) still fails the save, leaves
    // the original bytes untouched, and reports one backup failure per save —
    // recovery resumes the moment the path can be cleared.
    let url = temporaryStateURL()
    let dir = url.deletingLastPathComponent()
    let fm = FileManager.default
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let backup = url.appendingPathExtension("v99")
    let future = Data(#"{"version":99,"bots":{"pinned":"fake future representation"}}"#.utf8)
    try future.write(to: url)
    try fm.createDirectory(at: backup, withIntermediateDirectories: true)
    try Data("fake stuck entry".utf8).write(to: backup.appendingPathComponent("entry.json"))
    try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: backup.path)
    try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
    let reports = CorruptStateReports()
    let store = StateStore(url: url, onCorruptState: reports.record)
    #expect(store.load() == AppState())
    #expect(reports.values == [.backupFailed(url)])
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)

    try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: backup.path)
    #expect(throws: Error.self) { try store.save(fullState()) }
    #expect(reports.values == [.backupFailed(url), .backupFailed(url)])
    #expect(try Data(contentsOf: url) == future)
    #expect(try fm.contentsOfDirectory(atPath: backup.path) == ["entry.json"])

    // Still blocked on a second save, one report per attempt, nothing deleted.
    #expect(throws: Error.self) { try store.save(fullState()) }
    #expect(reports.values == [.backupFailed(url), .backupFailed(url), .backupFailed(url)])
    #expect(try Data(contentsOf: url) == future)

    // The moment the squatter can be removed, the recovery save succeeds.
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: backup.path)
    try store.save(fullState())
    #expect(reports.values.last == .backedUp(backup))
    #expect(try Data(contentsOf: backup) == future)
    #expect(store.load() == fullState())
}

@Test(.enabled(if: geteuid() != 0))
func foreignObjectAtTheVersionBackupPathIsReplacedAfterAReadFailure() throws {
    // A directory squatting on the vN path (or any non-regular file) is not a
    // usable verified copy: it is replaced by the live future-version file.
    let url = temporaryStateURL()
    let dir = url.deletingLastPathComponent()
    let fm = FileManager.default
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let backup = url.appendingPathExtension("v99")
    let future = Data(#"{"version":99,"bots":{"pinned":"fake future representation"}}"#.utf8)
    try future.write(to: url)
    try fm.createDirectory(at: backup, withIntermediateDirectories: true)
    try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
    let reports = CorruptStateReports()
    let store = StateStore(url: url, onCorruptState: reports.record)
    #expect(store.load() == AppState())
    #expect(reports.values == [.backupFailed(url)])
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)

    try store.save(fullState())
    #expect(reports.values == [.backupFailed(url), .backedUp(backup)])
    #expect(try Data(contentsOf: backup) == future)
    #expect(store.load() == fullState())
}

@Test(.enabled(if: geteuid() != 0))
func equalVersionBackupIsReusedInsteadOfReplacedAfterAReadFailure() throws {
    let url = temporaryStateURL()
    let dir = url.deletingLastPathComponent()
    let fm = FileManager.default
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let backup = url.appendingPathExtension("v99")
    let future = Data(#"{"version":99,"bots":{"pinned":"fake future representation"}}"#.utf8)
    try future.write(to: url)
    try future.write(to: backup)
    // The reuse check compares access settings too, so the backup starts with the
    // same mode the live file is restored to below.
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
    let backupInode = try fm.attributesOfItem(atPath: backup.path)[.systemFileNumber] as? Int
    try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
    let reports = CorruptStateReports()
    let store = StateStore(url: url, onCorruptState: reports.record)
    #expect(store.load() == AppState())
    #expect(reports.values == [.backupFailed(url)])
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)

    // The existing backup already holds the verified bytes: it is reused as the
    // verified copy, not replaced (no rename, no file churn).
    try store.save(fullState())
    #expect(reports.values == [.backupFailed(url), .backedUp(backup)])
    #expect(try Data(contentsOf: backup) == future)
    #expect(try fm.attributesOfItem(atPath: backup.path)[.systemFileNumber] as? Int == backupInode)
    #expect(store.load() == fullState())
    #expect(Set(try fm.contentsOfDirectory(atPath: dir.path)) == [url.lastPathComponent, backup.lastPathComponent])
}

@Test(.enabled(if: geteuid() != 0))
func deleteDenyACLDoesNotLeaveFailedRecoveryStagingBehind() throws {
    let url = temporaryStateURL()
    let dir = url.deletingLastPathComponent()
    let fm = FileManager.default
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let original = Data("{ fake state that cannot be renamed".utf8)
    try original.write(to: url)
    try addStateACL("everyone deny delete", at: url)
    defer {
        // Remove the fixture's deny rule so the test can clean up its own files.
        let chmod = Process()
        chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
        chmod.arguments = ["-N", url.path]
        try? chmod.run()
        chmod.waitUntilExit()
    }
    let sourceACL = try #require(try stateACL(at: url))
    let reports = CorruptStateReports()
    let store = StateStore(url: url, onCorruptState: reports.record)
    #expect(throws: Error.self) { try store.save(fullState()) }
    #expect(reports.values == [.backupFailed(url)])
    #expect(try fm.contentsOfDirectory(atPath: dir.path) == [url.lastPathComponent])
    #expect(try Data(contentsOf: url) == original)
    #expect(try stateACL(at: url) == sourceACL)
}

@Test(arguments: [false, true])
func finalStateSymlinkIsNotReadOrReplaced(dangling: Bool) throws {
    let url = temporaryStateURL()
    let dir = url.deletingLastPathComponent()
    let fm = FileManager.default
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let target = dir.appendingPathComponent("fake-target.json")
    let original = Data("{ fake state behind a link".utf8)
    if !dangling { try original.write(to: target) }
    try fm.createSymbolicLink(atPath: url.path, withDestinationPath: target.lastPathComponent)
    let reports = CorruptStateReports()
    let store = StateStore(url: url, onCorruptState: reports.record)

    #expect(store.load() == AppState())
    #expect(throws: Error.self) { try store.save(fullState()) }
    #expect(reports.values == [.backupFailed(url), .backupFailed(url)])
    #expect(try fm.destinationOfSymbolicLink(atPath: url.path) == target.lastPathComponent)
    if dangling {
        #expect(try fm.contentsOfDirectory(atPath: dir.path) == [url.lastPathComponent])
    } else {
        #expect(try Data(contentsOf: target) == original)
        #expect(Set(try fm.contentsOfDirectory(atPath: dir.path)) == [url.lastPathComponent, target.lastPathComponent])
    }
}

@Test(arguments: [false, true])
func corruptBackupKeepsSourceAccessWithoutInheritingParentGrants(sourceHasACL: Bool) throws {
    let url = temporaryStateURL()
    let dir = url.deletingLastPathComponent()
    let fm = FileManager.default
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let original = Data("{ private fake state".utf8)
    try original.write(to: url)
    let mode = sourceHasACL ? 0o640 : 0o600
    try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    let groupCount = getgroups(0, nil)
    if groupCount > 0 {
        var groups = [gid_t](repeating: 0, count: Int(groupCount))
        try #require(getgroups(groupCount, &groups) == groupCount)
        if let group = groups.first(where: { $0 != getegid() }) {
            try fm.setAttributes([.groupOwnerAccountID: Int(group)], ofItemAtPath: url.path)
        }
    }
    if sourceHasACL { try addStateACL("nobody deny read", at: url) }
    let sourceACL = try stateACL(at: url)
    try #require((sourceACL != nil) == sourceHasACL)
    let source = try fm.attributesOfItem(atPath: url.path)
    try addStateACL("everyone allow read,search,file_inherit,directory_inherit", at: dir)
    let controlDir = dir.appendingPathComponent("ordinary-private-dir", isDirectory: true)
    try fm.createDirectory(at: controlDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let control = controlDir.appendingPathComponent("ordinary-created-file")
    try Data().write(to: control)
    // A regular POSIX-mode-only staging directory and child would inherit broader access.
    try #require(try stateACL(at: controlDir) != nil)
    try #require(try stateACL(at: control) != nil)
    try fm.removeItem(at: controlDir)

    let reports = CorruptStateReports()
    let store = StateStore(url: url, onCorruptState: reports.record)
    let backup = corruptBackupURL(for: url, data: original)
    #expect(store.load() == AppState())
    #expect(reports.values == [.backedUp(backup)])
    let copy = try fm.attributesOfItem(atPath: backup.path)
    #expect(copy[.posixPermissions] as? Int == mode)
    #expect(copy[.ownerAccountID] as? Int == source[.ownerAccountID] as? Int)
    #expect(copy[.groupOwnerAccountID] as? Int == source[.groupOwnerAccountID] as? Int)
    #expect(try stateACL(at: backup) == sourceACL)
    #expect(try Data(contentsOf: backup) == original)
    let inode = try #require(copy[.systemFileNumber] as? UInt64)

    try store.save(fullState())
    #expect(reports.values == [.backedUp(backup), .backedUp(backup)])
    let reused = try fm.attributesOfItem(atPath: backup.path)
    #expect(reused[.systemFileNumber] as? UInt64 == inode)
    #expect(Set(try fm.contentsOfDirectory(atPath: dir.path)) == [url.lastPathComponent, backup.lastPathComponent])
}

@Test func broaderLegacyBackupBlocksReplacementUntilItIsMovedAside() throws {
    let url = temporaryStateURL()
    let dir = url.deletingLastPathComponent()
    let fm = FileManager.default
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let original = Data("{ fake state with an older insecure copy".utf8)
    try original.write(to: url)
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    let backup = corruptBackupURL(for: url, data: original)
    try original.write(to: backup)
    try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: backup.path)
    let reports = CorruptStateReports()
    let store = StateStore(url: url, onCorruptState: reports.record)

    #expect(store.load() == AppState())
    #expect(throws: CocoaError.self) { try store.save(fullState()) }
    #expect(reports.values == [.backupFailed(url), .backupFailed(url)])
    #expect(try Data(contentsOf: url) == original)
    #expect(try Data(contentsOf: backup) == original)
    #expect(try fm.attributesOfItem(atPath: backup.path)[.posixPermissions] as? Int == 0o644)

    let moved = dir.appendingPathComponent("older-copy.json")
    try fm.moveItem(at: backup, to: moved)
    try store.save(fullState())
    #expect(reports.values.last == .backedUp(backup))
    #expect(try Data(contentsOf: backup) == original)
    #expect(try Data(contentsOf: moved) == original)
    #expect(try fm.attributesOfItem(atPath: backup.path)[.posixPermissions] as? Int == 0o600)
    #expect(store.load() == fullState())
}

@Test func matchingBytesBehindBackupSymlinkDoNotAllowReplacement() throws {
    let url = temporaryStateURL()
    let dir = url.deletingLastPathComponent()
    let fm = FileManager.default
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let original = Data("{ fake state and fake symlink destination".utf8)
    try original.write(to: url)
    let backup = corruptBackupURL(for: url, data: original)
    let target = dir.appendingPathComponent("fake-target.json")
    try original.write(to: target)
    try fm.createSymbolicLink(atPath: backup.path, withDestinationPath: target.lastPathComponent)
    let reports = CorruptStateReports()
    let store = StateStore(url: url, onCorruptState: reports.record)

    #expect(store.load() == AppState())
    #expect(throws: Error.self) { try store.save(fullState()) }
    #expect(reports.values == [.backupFailed(url), .backupFailed(url)])
    #expect(try Data(contentsOf: url) == original)
    #expect(try Data(contentsOf: target) == original)
    #expect(try fm.destinationOfSymbolicLink(atPath: backup.path) == target.lastPathComponent)
}

private func corruptBackupURL(for url: URL, data: Data) -> URL {
    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    return url.appendingPathExtension("corrupt-\(digest)")
}

private func addStateACL(_ entry: String, at url: URL) throws {
    let chmod = Process()
    chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
    chmod.arguments = ["+a", entry, url.path]
    try chmod.run()
    chmod.waitUntilExit()
    try #require(chmod.terminationStatus == 0)
}

private func stateACL(at url: URL) throws -> String? {
    guard let acl = acl_get_file(url.path, ACL_TYPE_EXTENDED) else {
        if errno == ENOENT { return nil }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    defer { acl_free(UnsafeMutableRawPointer(acl)) }
    let text = try #require(acl_to_text(acl, nil))
    defer { acl_free(text) }
    return String(cString: text)
}

@Test func distinctCorruptFilesKeepTheirOwnCopiesEvenOnSaveWithoutLoad() throws {
    let url = temporaryStateURL()
    let dir = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let reports = CorruptStateReports()
    let store = StateStore(url: url, onCorruptState: reports.record)
    let first = Data("{ first corrupt fake state".utf8)
    let second = Data("{ second corrupt fake state".utf8)
    try first.write(to: url)
    _ = store.load()
    try second.write(to: url)
    try store.save(fullState())

    let backups = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent != url.lastPathComponent }
    #expect(backups.count == 2)
    #expect(Set(try backups.map { try Data(contentsOf: $0) }) == [first, second])
    #expect(store.load() == fullState())
}

@Test func blockedCorruptBackupCannotReplaceTheOriginal() throws {
    let url = temporaryStateURL()
    let dir = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let original = Data("{ corrupt fake state".utf8)
    try original.write(to: url)
    let reports = CorruptStateReports()
    let store = StateStore(url: url, onCorruptState: reports.record)
    _ = store.load()
    guard case .backedUp(let backup)? = reports.values.first else {
        Issue.record("Expected a copy of the corrupt state file")
        return
    }
    try FileManager.default.removeItem(at: backup)
    try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)

    #expect(store.load() == AppState())
    #expect(reports.values.last == .backupFailed(url))
    #expect(throws: CocoaError.self) { try store.save(fullState()) }
    #expect(try Data(contentsOf: url) == original)
}

@Test func missingValidAndFutureFilesDoNotReportCorruption() throws {
    let url = temporaryStateURL()
    let dir = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: dir) }
    let reports = CorruptStateReports()
    let store = StateStore(url: url, onCorruptState: reports.record)
    #expect(store.load() == AppState())
    try store.save(fullState())
    #expect(store.load() == fullState())
    try store.save(fullState())
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == [url.lastPathComponent])

    // This field type cannot be decoded as current AppState. The version probe
    // must still recognize the file as future state, not as corruption.
    let future = Data(#"{"version":99,"bots":{"pinned":"a fake future representation"}}"#.utf8)
    try future.write(to: url)
    #expect(store.load() == AppState())
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == [url.lastPathComponent])
    try store.save(fullState())
    let backup = url.appendingPathExtension("v99")
    #expect(try Data(contentsOf: backup) == future)
    #expect(Set(try FileManager.default.contentsOfDirectory(atPath: dir.path)) == [url.lastPathComponent, backup.lastPathComponent])
    #expect(reports.values.isEmpty)
}

@Test func futureVersionLoadsAsEmptyStateAndIsNotOverwritten() throws {
    let store = StateStore(url: temporaryStateURL())
    try FileManager.default.createDirectory(at: store.url.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try "{\"version\": 99, \"pinned\": [\"bot-alpha\"]}".data(using: .utf8)!.write(to: store.url)
    #expect(store.load() == AppState())

    // Saving the (empty) migrated state must not destroy the newer file:
    // it is moved aside so the newer app still finds its data.
    try store.save(fullState())
    let backup = store.url.appendingPathExtension("v99")
    #expect(FileManager.default.fileExists(atPath: backup.path))
    #expect(try String(contentsOf: backup, encoding: .utf8).contains("\"version\": 99"))
    #expect(store.load() == fullState())
}

@Test func repeatedFutureVersionSavesReplaceTheStaleBackup() throws {
    // Version ping-pong (#60): a future-version app runs again and rewrites
    // state.json with the same future version. Its newest data must replace
    // the stale v<N> backup instead of staying in state.json, where this
    // version's next save would silently overwrite it.
    let store = StateStore(url: temporaryStateURL())
    try FileManager.default.createDirectory(at: store.url.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try "{\"version\": 99, \"pinned\": [\"bot-alpha\"]}".data(using: .utf8)!.write(to: store.url)
    try store.save(fullState())
    let backup = store.url.appendingPathExtension("v99")
    let firstBackup = try String(contentsOf: backup, encoding: .utf8)
    #expect(firstBackup.contains("bot-alpha"))
    #expect(!firstBackup.contains("bot-future"))

    // The future-version app runs again and writes newer data.
    try "{\"version\": 99, \"pinned\": [\"bot-alpha\", \"bot-future\"]}".data(using: .utf8)!.write(to: store.url)
    try store.save(fullState())
    #expect(try String(contentsOf: backup, encoding: .utf8).contains("bot-future"))
    #expect(store.load() == fullState())

    // Exactly one backup per version sits next to the state file.
    let dir = try FileManager.default.contentsOfDirectory(atPath: store.url.deletingLastPathComponent().path)
    #expect(dir.filter { $0.hasPrefix("state.json.v") }.count == 1)
}

@Test(.enabled(if: geteuid() != 0))
func blockedFutureVersionBackupCannotReplaceTheOriginal() throws {
    let url = temporaryStateURL()
    let dir = url.deletingLastPathComponent()
    let fm = FileManager.default
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let future = Data(#"{"version":99,"pinned":["bot-alpha"]}"#.utf8)
    try future.write(to: url)
    let reports = CorruptStateReports()
    let store = StateStore(url: url, onCorruptState: reports.record)
    #expect(store.load() == AppState())
    #expect(reports.values.isEmpty)

    // The best-effort removeItem clears any removable stale backup, empty
    // directory included. A non-writable directory with a file inside survives
    // it, and the move onto the occupied path then fails.
    let backup = url.appendingPathExtension("v99")
    try fm.createDirectory(at: backup, withIntermediateDirectories: false)
    try Data("occupied".utf8).write(to: backup.appendingPathComponent("fake-stale-entry"))
    try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: backup.path)
    defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: backup.path) }

    #expect(throws: CocoaError.self) { try store.save(fullState()) }
    #expect(try Data(contentsOf: url) == future)
    #expect(reports.values == [.backupFailed(url)])
}

@Test(.enabled(if: geteuid() != 0))
func blockedFutureVersionBackupStaysBlockedOnRepeatSave() throws {
    let url = temporaryStateURL()
    let dir = url.deletingLastPathComponent()
    let fm = FileManager.default
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let future = Data(#"{"version":99,"pinned":["bot-alpha"]}"#.utf8)
    try future.write(to: url)
    let backup = url.appendingPathExtension("v99")
    try fm.createDirectory(at: backup, withIntermediateDirectories: false)
    try Data("occupied".utf8).write(to: backup.appendingPathComponent("fake-stale-entry"))
    try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: backup.path)
    defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: backup.path) }
    let reports = CorruptStateReports()
    let store = StateStore(url: url, onCorruptState: reports.record)
    #expect(throws: CocoaError.self) { try store.save(fullState()) }

    // The block is not a one-shot: while the backup path stays undeletable,
    // every save throws and the newer-schema file stays in place.
    #expect(throws: CocoaError.self) { try store.save(fullState()) }
    #expect(try Data(contentsOf: url) == future)
    #expect(reports.values == [.backupFailed(url), .backupFailed(url)])
}

@Test func fractionalSecondDatesLoadInsteadOfResetting() throws {
    // A hand-edited state file may carry fractional seconds; plain ISO 8601
    // decoding would reject it and silently reset all state to empty.
    let store = StateStore(url: temporaryStateURL())
    try FileManager.default.createDirectory(at: store.url.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    let edited = #"{"version": 1, "pinned": ["bot-alpha"], "lastSentAt": {"bot-alpha": "2026-02-01T00:00:00.123456Z"}}"#
    try edited.data(using: .utf8)!.write(to: store.url)

    let loaded = store.load()
    #expect(loaded.pinned == ["bot-alpha"])
    #expect(loaded.lastSentAt["bot-alpha"] == RosterDates.parse("2026-02-01T00:00:00.123456Z"))
}

@Test func saveCreatesDirectoriesWritesValidJSONAndLeavesNoTempFiles() throws {
    let store = StateStore(url: temporaryStateURL())
    try store.save(fullState())

    let text = try String(contentsOf: store.url, encoding: .utf8)
    #expect(text.contains("\"pinned\""))
    let dir = try FileManager.default.contentsOfDirectory(atPath: store.url.deletingLastPathComponent().path)
    #expect(dir == ["state.json"])

    // Overwrite in place still leaves exactly one complete, parseable file.
    try store.save(fullState())
    #expect(try String(contentsOf: store.url, encoding: .utf8).contains("\"pinned\""))
    #expect(store.load() == fullState())
}

@Test func legacyStateFileWithoutSessionsFieldsKeepsWorking() throws {
    // A state.json written before issue #24 has no "sessions" or "sidebarList"
    // keys, and one written before #43 may still carry a "sendMode" field;
    // both must load with defaults instead of failing (the stale sendMode is
    // ignored — the mode is chosen per send by the Return key, #43).
    let store = StateStore(url: temporaryStateURL())
    let legacy = #"{"version": 1, "pinned": ["bot-alpha"], "selected": "bot-alpha", "sendMode": "steer"}"#
    try FileManager.default.createDirectory(
        at: store.url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try legacy.data(using: .utf8)!.write(to: store.url)

    let loaded = store.load()
    #expect(loaded.pinned == ["bot-alpha"])
    #expect(loaded.selected == "bot-alpha")
    #expect(loaded.sessionsList == SidebarListState())
    #expect(loaded.sidebarList == .bots)
}

@Test func legacyFlatBotsFieldsMigrateIntoTheBotsObjectWithoutDataLoss() throws {
    // A version 1 file (issue #11): the Bots list in flat top-level fields,
    // the Sessions list already in its object. Everything must survive the
    // load, and the first save must rewrite it in the unified form.
    let store = StateStore(url: temporaryStateURL())
    try FileManager.default.createDirectory(
        at: store.url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let legacy = #"""
        {"version": 1,
        "pinned": ["bot-beta", "bot-alpha"],
        "lastSentAt": {"bot-alpha": "2026-02-01T00:00:00Z"},
        "lastSeenAt": {"bot-beta": "2026-02-02T00:00:00Z"},
        "selected": "bot-alpha",
        "wakePrompt": "Wake up.",
        "sessions": {"pinned": ["fake-session-notes"], "lastSentAt": {"fake-session-notes": "2026-02-03T00:00:00Z"}, "lastSeenAt": {}, "selected": "fake-session-notes"},
        "sidebarList": "sessions"}
        """#
    try legacy.data(using: .utf8)!.write(to: store.url)

    let loaded = store.load()
    #expect(loaded.pinned == ["bot-beta", "bot-alpha"])
    #expect(loaded.lastSentAt["bot-alpha"] == date("2026-02-01T00:00:00Z"))
    #expect(loaded.lastSeenAt["bot-beta"] == date("2026-02-02T00:00:00Z"))
    #expect(loaded.selected == "bot-alpha")
    #expect(loaded.wakePrompt == "Wake up.")
    #expect(loaded.sessionsList.pinned == ["fake-session-notes"])
    #expect(loaded.sidebarList == .sessions)

    #expect(loaded.sessionsList.lastSentAt["fake-session-notes"] == date("2026-02-03T00:00:00Z"))
    #expect(loaded.sessionsList.selected == "fake-session-notes")
    for kind in SidebarListKind.allCases {
        #expect(loaded.listState(kind).pinnedOrderLocked)
    }

    // The first save rewrites flat Bots fields into the unified v2 form.
    #expect(try Data(contentsOf: store.url) == Data(legacy.utf8))
    try store.save(loaded)
    let saved = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: store.url))
    #expect(saved["version"] == .int(2))
    for key in ["pinned", "lastSentAt", "lastSeenAt", "selected", "pinnedOrderLocked"] {
        #expect(saved[key] == nil)
    }
    #expect(saved.at("bots", "pinned") == .array([.string("bot-beta"), .string("bot-alpha")]))
    #expect(saved.at("bots", "pinnedOrderLocked") == nil)
    #expect(saved.at("sessions", "pinnedOrderLocked") == nil)
    #expect(saved["longRunning"] == nil)
    #expect(saved["cron"] == nil)

    // Round trip: the migrated file loads back with the same records (the
    // version alone moves from 1 to the current one).
    var migrated = loaded
    migrated.version = AppState.currentVersion
    #expect(store.load() == migrated)
}

@Test func versionOneFileWithoutFlatFieldsStillLoads() throws {
    // Version 1 without any Bots records at all (fresh install upgraded).
    let store = StateStore(url: temporaryStateURL())
    try FileManager.default.createDirectory(
        at: store.url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try #"{"version": 1, "sidebarList": "bots"}"#.data(using: .utf8)!.write(to: store.url)
    let loaded = store.load()
    #expect(loaded.pinned == [])
    #expect(loaded.sessionsList == SidebarListState())
}

@Test func recordsOfRetiredBotsAreKeptAcrossSaveAndLoad() throws {
    let store = StateStore(url: temporaryStateURL())
    var state = fullState()
    state.pinned = ["bot-retired", "bot-beta", "bot-alpha"]
    state.lastSentAt["bot-retired"] = date("2026-01-01T00:00:00Z")
    try store.save(state)
    let loaded = store.load()
    #expect(loaded.pinned.first == "bot-retired")
    #expect(loaded.lastSentAt["bot-retired"] == date("2026-01-01T00:00:00Z"))
}

@Test func defaultURLUsesTheEffectiveAccountAndHonorsExplicitStateOverride() throws {
    let account = try #require(getpwuid(geteuid()))
    let home = try #require(account.pointee.pw_dir.map { String(cString: $0) })
    let expected = URL(fileURLWithPath: home, isDirectory: true)
        .appendingPathComponent("Library/Application Support/PrimeFleet/state.json")
    let homes = ["HOME": "/tmp/other-home", "CFFIXED_USER_HOME": "/tmp/other-cf-home"]
    #expect(StateStore.defaultURL(environment: [:]) == expected)
    #expect(StateStore.defaultURL(environment: homes) == expected)
    var environment = homes
    environment["PRIME_FLEET_STATE"] = ""
    #expect(StateStore.defaultURL(environment: environment) == expected)
    let override = temporaryStateURL()
    environment["PRIME_FLEET_STATE"] = override.path
    #expect(StateStore.defaultURL(environment: environment) == override)
}

@Test func saveThrowsOnUnwritablePath() {
    // /dev/null is a character device: making a "directory" under it cannot succeed.
    let store = StateStore(url: URL(fileURLWithPath: "/dev/null/prime-fleet/state.json"))
    #expect(throws: Error.self) { try store.save(fullState()) }
}

@Test func botsSessionsIsAnOptionalVersionTwoField() throws {
    let store = StateStore(url: temporaryStateURL())
    try store.save(AppState(pinned: ["bot-alpha"], botsSessions: ["session-beta", "session-alpha"]))
    let json = try JSONSerialization.jsonObject(with: Data(contentsOf: store.url)) as? [String: Any]
    #expect(json?["version"] as? Int == 2)
    #expect(json?["botsSessions"] as? [String] == ["session-alpha", "session-beta"])
    #expect(store.load().botsSessions == ["session-alpha", "session-beta"])
    try Data(#"{"version":2,"bots":{"pinned":["bot-alpha"]}}"#.utf8).write(to: store.url)
    #expect(store.load().botsSessions.isEmpty)
    #expect(store.load().pinned == ["bot-alpha"])
    try store.save(store.load())
    let legacy = try JSONSerialization.jsonObject(with: Data(contentsOf: store.url)) as? [String: Any]
    #expect(legacy?["botsSessions"] == nil)
}

@Test func conflictedLongRunningRenameDoesNotBlockAnIndependentRebirth() {
    var state = AppState(botsLongRunning: ["bot-old": "s-old", "bot-reused": "s-absent", "bot-stable": "s-stable"])
    let verified = state.reconcileLongRunningInBots(with: [
        FleetEntry(name: "bot-reused", sessionId: "s-old", status: "active", previousNames: ["bot-old"]),
        FleetEntry(name: "bot-stable", sessionId: "s-reborn", status: "active", previousSessionIds: ["s-stable"]),
    ])
    #expect(state.botsLongRunning == ["bot-old": "s-old", "bot-reused": "s-absent", "bot-stable": "s-reborn"])
    #expect(verified["bot-old"] == nil)
    #expect(verified["bot-stable"]?.sessionId == "s-reborn")
}

@Test func botsLongRunningIsAnOptionalVersionTwoField() throws {
    let store = StateStore(url: temporaryStateURL())
    try store.save(AppState(pinned: ["bot-alpha"], botsLongRunning: ["bot-beta": "s-beta", "bot-alpha": "s-alpha"]))
    let json = try JSONSerialization.jsonObject(with: Data(contentsOf: store.url)) as? [String: Any]
    #expect(json?["version"] as? Int == 2)
    #expect(json?["botsLongRunning"] as? [String: String] == ["bot-alpha": "s-alpha", "bot-beta": "s-beta"])
    #expect(store.load().botsLongRunning == ["bot-alpha": "s-alpha", "bot-beta": "s-beta"])

    for field in ["", #", "botsLongRunning": null"#, #", "botsLongRunning": 7"#] {
        try Data(#"{"version":2,"bots":{"pinned":["bot-alpha"]},"botsSessions":["session-alpha"]\#(field)}"#.utf8)
            .write(to: store.url)
        let legacy = store.load()
        #expect(legacy.botsLongRunning.isEmpty)
        #expect(legacy.botsSessions == ["session-alpha"])
        #expect(legacy.pinned == ["bot-alpha"])
        try store.save(legacy)
        let rewritten = try JSONSerialization.jsonObject(with: Data(contentsOf: store.url)) as? [String: Any]
        #expect(rewritten?["botsLongRunning"] == nil)
    }
}

@Test(arguments: [nil, "null", #""false""#, "0", "true"] as [String?])
func legacyV2DefaultsToLockedWithoutLosingListFields(lockValue: String?) throws {
    let store = StateStore(url: temporaryStateURL())
    try FileManager.default.createDirectory(
        at: store.url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let lockField = lockValue.map { #", "pinnedOrderLocked": "# + $0 } ?? ""
    let fixture = Data(#"""
        {"version": 2,
         "bots": {"pinned": ["bot-beta", "bot-alpha"], "selected": "bot-alpha",
                  "lastSentAt": {"bot-alpha": "2026-02-01T00:00:00Z"},
                  "lastSeenAt": {"bot-beta": "2026-02-02T00:00:00Z"}\#(lockField)},
         "sessions": {"pinned": ["fake-session-notes"], "selected": "fake-session-notes",
                      "lastSentAt": {"fake-session-notes": "2026-02-03T00:00:00Z"},
                      "lastSeenAt": {"fake-session-notes": "2026-02-04T00:00:00Z"}\#(lockField)},
         "sidebarList": "sessions"}
        """#.utf8)
    try fixture.write(to: store.url)

    let expected = AppState(
        pinned: ["bot-beta", "bot-alpha"],
        lastSentAt: ["bot-alpha": date("2026-02-01T00:00:00Z")],
        lastSeenAt: ["bot-beta": date("2026-02-02T00:00:00Z")],
        selected: "bot-alpha",
        sessionsList: SidebarListState(
            pinned: ["fake-session-notes"],
            lastSentAt: ["fake-session-notes": date("2026-02-03T00:00:00Z")],
            lastSeenAt: ["fake-session-notes": date("2026-02-04T00:00:00Z")],
            selected: "fake-session-notes"
        ),
        sidebarList: .sessions
    )
    let loaded = store.load()
    #expect(loaded == expected)
    for kind in SidebarListKind.allCases {
        #expect(loaded.listState(kind).pinnedOrderLocked)
    }
    #expect(try Data(contentsOf: store.url) == fixture)

    try store.save(loaded)
    let saved = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: store.url))
    #expect(saved["version"] == .int(2))
    #expect(saved["pinnedOrderLocked"] == nil)
    #expect(saved.at("bots", "pinnedOrderLocked") == nil)
    #expect(saved.at("sessions", "pinnedOrderLocked") == nil)
    #expect(saved["longRunning"] == nil)
    #expect(saved["cron"] == nil)
    #expect(store.load() == expected)
}

// Only the sidebar portion of the immediately preceding v2 schema.
private struct PreviousFourTabSidebar: Decodable {
    enum Tab: String, Decodable, Sendable {
        case bots, sessions, longRunning, cron
    }

    struct List: Codable {
        let pinned: [String]
        let lastSentAt: [String: Date]
        let lastSeenAt: [String: Date]
        let selected: String?

        enum CodingKeys: String, CodingKey {
            case pinned, lastSentAt, lastSeenAt, selected
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            pinned = try c.decodeIfPresent([String].self, forKey: .pinned) ?? []
            lastSentAt = try c.decodeIfPresent([String: Date].self, forKey: .lastSentAt) ?? [:]
            lastSeenAt = try c.decodeIfPresent([String: Date].self, forKey: .lastSeenAt) ?? [:]
            selected = try c.decodeIfPresent(String.self, forKey: .selected)
        }
    }

    let sidebarList: Tab
    let bots: List
    let sessions: List
    let longRunning: List
    let cron: List
}

@Test(arguments: [SidebarListKind.cron, .longRunning])
func previousFourTabV2ReaderIgnoresModeAndRewriteDropsIt(activeTab: SidebarListKind) throws {
    let store = StateStore(url: temporaryStateURL())
    var original = fullState()
    original.sidebarList = activeTab
    original.botsSessions = ["fake-session-notes"]
    original.sidebarVisible = false
    try store.save(original)
    #expect(store.load() == original)
    let bytes = try Data(contentsOf: store.url)

    let oldDecoder = JSONDecoder()
    oldDecoder.dateDecodingStrategy = .custom { decoder in
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let parsed = RosterDates.parse(raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "expected an ISO 8601 date")
        }
        return parsed
    }
    let previous = try oldDecoder.decode(PreviousFourTabSidebar.self, from: bytes)
    #expect(previous.sidebarList.rawValue == activeTab.rawValue)
    let lists: [(SidebarListKind, PreviousFourTabSidebar.List)] = [
        (.bots, previous.bots), (.sessions, previous.sessions),
        (.longRunning, previous.longRunning), (.cron, previous.cron),
    ]
    for (kind, list) in lists {
        let expected = original.listState(kind)
        #expect(list.pinned == expected.pinned)
        #expect(list.lastSentAt == expected.lastSentAt)
        #expect(list.lastSeenAt == expected.lastSeenAt)
        #expect(list.selected == expected.selected)
    }
    #expect(try Data(contentsOf: store.url) == bytes)
    #expect(!store.load().listState(.bots).pinnedOrderLocked)
    #expect(!store.load().listState(.cron).pinnedOrderLocked)

    // Simulate only the old writer's tab encodings; leave the other supported v2 fields in place.
    let jsonDecoder = JSONDecoder()
    var root = try jsonDecoder.decode([String: JSONValue].self, from: bytes)
    let oldEncoder = JSONEncoder()
    oldEncoder.dateEncodingStrategy = .iso8601
    var expected = original
    for (kind, list) in lists {
        let oldObject = try jsonDecoder.decode(JSONValue.self, from: oldEncoder.encode(list))
        #expect(oldObject["pinnedOrderLocked"] == nil)
        root[kind.rawValue] = oldObject
        var tab = expected.listState(kind)
        tab.pinnedOrderLocked = true
        expected.updateList(kind, with: tab)
    }
    try JSONEncoder().encode(root).write(to: store.url, options: .atomic)
    let reupgraded = store.load()
    #expect(reupgraded == expected)
    for kind in SidebarListKind.allCases {
        #expect(reupgraded.listState(kind).pinnedOrderLocked)
    }
}
