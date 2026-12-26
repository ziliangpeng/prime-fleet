import Foundation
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

@Test func defaultURLHonorsPrimeFleetStateOverride() {
    let override = FileManager.default.temporaryDirectory
        .appendingPathComponent("prime-fleet-tests-override-state.json").path
    setenv("PRIME_FLEET_STATE", override, 1)
    defer { unsetenv("PRIME_FLEET_STATE") }
    #expect(StateStore.defaultURL().path == override)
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
    original.agentEffortBySession = ["fake-session-notes": .deep]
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
