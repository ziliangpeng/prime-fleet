import Foundation
import Testing
@testable import FleetCore

// state.json persistence rules from requirements/architecture.md A6.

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
    state.sendMode = .steer
    state.terminalCommand = "open -a Terminal {name}"
    state.wakePrompt = "Wake up."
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

@Test func futureVersionLoadsAsEmptyState() throws {
    let store = StateStore(url: temporaryStateURL())
    try FileManager.default.createDirectory(at: store.url.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try "{\"version\": 99, \"pinned\": [\"bot-alpha\"]}".data(using: .utf8)!.write(to: store.url)
    #expect(store.load() == AppState())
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
