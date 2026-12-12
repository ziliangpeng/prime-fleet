import Foundation
import Testing
@testable import FleetCore

// Subagent panel resizing (issue #64): the panel width persists in state.json
// with tolerant decoding (default 260, missing key on older files), and raw
// values clamp into the 200-480 pt range. All view-model tests use the demo
// fake Unix-socket daemon; the real daemon is never contacted.

private func temporaryStateURL() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("prime-fleet-tests-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent("state.json")
}

private func makeTempDir(_ prefix: String) -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

// MARK: - Range rules

@Test func normalizedClampsIntoAllowedRange() {
    #expect(SubagentPanelWidth.normalized(100) == 200)
    #expect(SubagentPanelWidth.normalized(199.4) == 200)
    #expect(SubagentPanelWidth.normalized(300) == 300)
    #expect(SubagentPanelWidth.normalized(480.6) == 480)
    #expect(SubagentPanelWidth.normalized(1000) == 480)
}

@Test func effectiveUsesDefaultForMissingStoredValue() {
    #expect(SubagentPanelWidth.effective(nil) == 260)
    #expect(SubagentPanelWidth.effective(50) == 200)
    #expect(SubagentPanelWidth.effective(320) == 320)
}

// MARK: - Window-fit cap (PR #68 review fix: a panel wider than the window
// can fit next to the split view's ~587 pt minimum overflows the HStack and
// clips the sidebar and the panel).

@Test func maxWidthCapsToWhatTheWindowCanFit() {
    // A wide window: room for the absolute maximum.
    #expect(SubagentPanelWidth.maxWidth(windowWidth: 1400) == 480)
    // 1020 pt window: 1020 - 601 (split minimum + handle) = 419 pt of room.
    #expect(SubagentPanelWidth.maxWidth(windowWidth: 1020) == 419)
    // 900 pt window (the panel's minimum window): 299 pt of room.
    #expect(SubagentPanelWidth.maxWidth(windowWidth: 900) == 299)
    // A window too narrow to leave room even for the minimum panel still
    // reports the minimum (the panel is hidden below 900 pt anyway).
    #expect(SubagentPanelWidth.maxWidth(windowWidth: 700) == 200)
}

@Test func effectiveCapsAStoredWidthToWhatTheWindowFits() {
    #expect(SubagentPanelWidth.effective(480, windowWidth: 1400) == 480)
    #expect(SubagentPanelWidth.effective(480, windowWidth: 1020) == 419)
    #expect(SubagentPanelWidth.effective(480, windowWidth: 900) == 299)
    // A stored width that fits the window is rendered unchanged; the
    // default too.
    #expect(SubagentPanelWidth.effective(280, windowWidth: 900) == 280)
    #expect(SubagentPanelWidth.effective(nil, windowWidth: 900) == 260)
    // A hand-edited out-of-range value is capped by both the range and the
    // window's room.
    #expect(SubagentPanelWidth.effective(5000, windowWidth: 900) == 299)
}

// MARK: - Custom reserved leading width (issue #131): future skins with
// different leading columns pass their own; 601 (the Classic shell) stays
// the default.

@Test func maxWidthRespectsCustomReservedLeadingWidth() {
    // The default stays the Classic shell's 601 pt.
    #expect(SubagentPanelWidth.maxWidth(windowWidth: 1020) == 419)
    // A skin with a narrower leading column (400 pt) leaves more room in the
    // same window: 1020 - 400 = 620 pt, capped at the 480 pt maximum.
    #expect(SubagentPanelWidth.maxWidth(windowWidth: 1020, reservedLeadingWidth: 400) == 480)
    // A skin with a wider leading column (700 pt) leaves less room:
    // 1020 - 700 = 320 pt of space.
    #expect(SubagentPanelWidth.maxWidth(windowWidth: 1020, reservedLeadingWidth: 700) == 320)
    // The minimum still applies no matter how wide the leading column is.
    #expect(SubagentPanelWidth.maxWidth(windowWidth: 800, reservedLeadingWidth: 700) == 200)
}

@Test func effectiveRespectsCustomReservedLeadingWidth() {
    // Defaults unchanged: 480 capped to 419 in a 1020 pt window.
    #expect(SubagentPanelWidth.effective(480, windowWidth: 1020) == 419)
    // A narrower leading column lifts the cap: the full 480 fits.
    #expect(SubagentPanelWidth.effective(480, windowWidth: 1020, reservedLeadingWidth: 400) == 480)
    // A wider leading column tightens the cap, also for the default and for
    // out-of-range stored values.
    #expect(SubagentPanelWidth.effective(480, windowWidth: 1020, reservedLeadingWidth: 700) == 320)
    #expect(SubagentPanelWidth.effective(nil, windowWidth: 1020, reservedLeadingWidth: 700) == 260)
    #expect(SubagentPanelWidth.effective(5000, windowWidth: 1020, reservedLeadingWidth: 700) == 320)
    // A stored width that fits the tighter window is rendered unchanged.
    #expect(SubagentPanelWidth.effective(300, windowWidth: 1020, reservedLeadingWidth: 700) == 300)
}

// MARK: - state.json decoding

@Test func missingKeyDecodesAsNilSoOlderFilesKeepWorking() throws {
    let store = StateStore(url: temporaryStateURL())
    try FileManager.default.createDirectory(
        at: store.url.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    // A pre-#64 state file: no subagentPanelWidth key.
    try #"{"version": 1, "pinned": ["bot-alpha"]}"#.data(using: .utf8)!.write(to: store.url)
    let loaded = store.load()
    #expect(loaded.subagentPanelWidth == nil)
}

@Test func storedWidthRoundTripsThroughStateStore() throws {
    let store = StateStore(url: temporaryStateURL())
    var state = AppState()
    state.subagentPanelWidth = 340
    try store.save(state)
    #expect(store.load().subagentPanelWidth == 340)
    #expect(store.load() == state)
}

// MARK: - View model

@Test @MainActor func defaultWidthThenSetPersistsAcrossRestart() async throws {
    let dir = makeTempDir("pf-panel-width")
    let demo = try DemoEnvironment(
        agentDirectory: dir,
        stateURL: dir.appendingPathComponent("state.json"),
        resetFleetFile: true,
        enablePeriodicDemoEvents: false
    )
    defer { demo.stop() }

    // No stored width -> the default.
    let vm = demo.makeViewModel()
    defer { vm.stop() }
    await vm.refreshNow()
    #expect(vm.subagentPanelWidth == 260)

    // A drag that lands in range commits the exact whole-point value.
    vm.setSubagentPanelWidth(325.7)
    #expect(vm.subagentPanelWidth == 326)
    vm.stop()

    // A fresh view model on the same state file keeps the chosen width.
    let vm2 = demo.makeViewModel()
    defer { vm2.stop() }
    #expect(vm2.subagentPanelWidth == 326)
}

@Test @MainActor func setClampsOutOfRangeValuesAndSkipsNoOpWrites() async throws {
    let dir = makeTempDir("pf-panel-clamp")
    let demo = try DemoEnvironment(
        agentDirectory: dir,
        stateURL: dir.appendingPathComponent("state.json"),
        resetFleetFile: true,
        enablePeriodicDemoEvents: false
    )
    defer { demo.stop() }

    let vm = demo.makeViewModel()
    defer { vm.stop() }
    await vm.refreshNow()

    vm.setSubagentPanelWidth(80)
    #expect(vm.subagentPanelWidth == 200)
    vm.setSubagentPanelWidth(900)
    #expect(vm.subagentPanelWidth == 480)

    // No-op values do not mark the state dirty: the state file still holds
    // the last written value.
    vm.setSubagentPanelWidth(480)
    vm.setSubagentPanelWidth(481)
    let stored = try JSONSerialization.jsonObject(
        with: Data(contentsOf: dir.appendingPathComponent("state.json"))
    ) as? [String: Any]
    #expect((stored?["subagentPanelWidth"] as? Double) == 480)
}

@Test @MainActor func handEditedOutOfRangeStoredWidthIsClampedAtLoad() async throws {
    let dir = makeTempDir("pf-panel-hand-edit")
    let demo = try DemoEnvironment(
        agentDirectory: dir,
        stateURL: dir.appendingPathComponent("state.json"),
        resetFleetFile: true,
        enablePeriodicDemoEvents: false
    )
    defer { demo.stop() }

    // A hand-edited state file with an out-of-range width loads clamped,
    // like every other tolerant field (requirements/system/persistence.md: user-editable file, no crash).
    let stateURL = dir.appendingPathComponent("state.json")
    try FileManager.default.createDirectory(
        at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    try #"{"version": 1, "subagentPanelWidth": 5000}"#.data(using: .utf8)!.write(to: stateURL)

    let vm = demo.makeViewModel()
    defer { vm.stop() }
    await vm.refreshNow()
    #expect(vm.subagentPanelWidth == 480)
}
