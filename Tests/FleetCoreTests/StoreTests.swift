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
    state.wakePrompt = "Wake up."
    state.sessionsList = SidebarListState(
        pinned: ["fake-session-notes"],
        lastSentAt: ["fake-session-notes": date("2026-02-03T00:00:00Z")],
        lastSeenAt: ["fake-session-notes": date("2026-02-04T00:00:00Z")],
        selected: "fake-session-notes"
    )
    state.sidebarList = .sessions
    return state
}

@Test func saveAndLoadRoundTripsEveryField() throws {
    let store = StateStore(url: temporaryStateURL())
    let original = fullState()
    try store.save(original)
    let loaded = store.load()
    #expect(loaded == original)
}

@Test func missingFileLoadsAsEmptyState() {
    let store = StateStore(url: temporaryStateURL())
    #expect(store.load() == AppState())
}

@Test func corruptFileLoadsAsEmptyState() throws {
    let store = StateStore(url: temporaryStateURL())
    try FileManager.default.createDirectory(at: store.url.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    for bad in ["{ not json", "[]", "{\"version\": \"one\"}"] {
        try bad.data(using: .utf8)!.write(to: store.url)
        #expect(store.load() == AppState(), "expected empty state for: \(bad)")
    }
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

    // Saving rewrites the file in the unified form: a `bots` object, no
    // top-level flat Bots fields, and the current state version.
    try store.save(loaded)
    let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: store.url)) as? [String: Any]
    #expect(saved?["version"] as? Int == AppState.currentVersion)
    #expect(saved?["bots"] is [String: Any])
    #expect(saved?["pinned"] == nil)
    #expect(saved?["lastSentAt"] == nil)
    let bots = saved?["bots"] as? [String: Any]
    #expect(bots?["pinned"] as? [String] == ["bot-beta", "bot-alpha"])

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
