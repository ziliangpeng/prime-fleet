import Foundation
import Testing
@testable import FleetCore

// The staff roster and its reporting tree (requirements/system/staff-roster.md).

private func member(_ name: String, _ reportsTo: String? = nil, title: String? = nil) -> StaffMember {
    StaffMember(name: name, title: title, reportsTo: reportsTo)
}

/// Draws the tree as `name:depth`, with a Bots row for every name in `rows`.
private func tree(_ members: [StaffMember], rows: [String]? = nil) -> [String] {
    let names = rows ?? members.map(\.name)
    let entries = names.map { SidebarEntry(kind: .bots, key: $0) }
    let byKey = Dictionary(entries.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
    return staffTreeRows(StaffRoster(members: members), entriesByKey: byKey).map { "\($0.entry.key):\($0.depth)" }
}

@Suite struct StaffTreeTests {
    @Test func reportsFollowTheirManagerInFileOrder() {
        #expect(tree([
            member("staff-delta", "staff-beta"), member("staff-alpha"), member("staff-beta"),
            member("staff-gamma", "staff-beta"), member("staff-epsilon", "staff-delta"),
        ]) == ["staff-alpha:0", "staff-beta:0", "staff-delta:1", "staff-epsilon:2", "staff-gamma:1"])
    }

    @Test func unknownOrHiddenManagersPromoteTheirDirectReports() {
        let members = [
            member("staff-alpha"), member("staff-beta", "staff-alpha"),
            member("staff-gamma", "staff-beta"), member("staff-delta", "staff-missing"),
        ]
        // staff-beta has no row: its report goes to the top level, not to staff-alpha.
        #expect(tree(members, rows: ["staff-alpha", "staff-gamma", "staff-delta"])
            == ["staff-alpha:0", "staff-gamma:0", "staff-delta:0"])
    }

    @Test func loopMembersAreTopLevelAndKeepReportsFromOutsideTheLoop() {
        #expect(tree([
            member("staff-alpha", "staff-beta"), member("staff-beta", "staff-alpha"),
            member("staff-gamma", "staff-beta"), member("staff-delta", "staff-delta"),
        ]) == ["staff-alpha:0", "staff-beta:0", "staff-gamma:1", "staff-delta:0"])
    }

    @Test func detailsDescribeTheDrawnTree() {
        let entries = ["staff-alpha", "staff-beta"].map { SidebarEntry(kind: .bots, key: $0) }
        let rows = staffTreeRows(
            StaffRoster(members: [member("staff-alpha", title: "Coordinator"), member("staff-beta", "staff-alpha")]),
            entriesByKey: Dictionary(uniqueKeysWithValues: entries.map { ($0.key, $0) })
        )
        #expect(rows.map(\.details) == [["Coordinator", "1 direct report"], ["Reports to staff-alpha"]])
    }

    // MARK: - staff.json

    @Test func fileKeepsOrderIgnoresUnknownFieldsAndSkipsUnusableEntries() throws {
        let dir = try makeFleetDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = StaffFile(url: dir.appendingPathComponent("staff.json"))
        #expect(try file.load() == nil)

        try write(#"""
        {"version": 1, "future": true, "staff": [
          {"name": "staff-beta", "title": "Radar", "reportsTo": "staff-alpha", "future": 1},
          {"name": "staff-alpha", "reportsTo": null},
          {"name": "staff-beta", "reportsTo": null},
          {"name": "", "reportsTo": null},
          {"title": "No name", "reportsTo": null}
        ]}
        """#, to: file.url)
        #expect(try file.load()?.members == [
            member("staff-beta", "staff-alpha", title: "Radar"), member("staff-alpha"),
        ])
    }

    @Test(arguments: ["not json", #"{"version": 1}"#, #"{"staff": []}"#, #"{"version": 2, "staff": []}"#])
    func malformedFileThrows(_ payload: String) throws {
        let dir = try makeFleetDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = StaffFile(url: dir.appendingPathComponent("staff.json"))
        try write(payload, to: file.url)
        #expect(throws: StaffFileError.self) { try file.load() }
    }

    // MARK: - View model

    @Test @MainActor func staffFileDrivesTheBotsTabAndSurvivesABadEdit() async throws {
        let dir = try makeFleetDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try write(#"""
        {"version": 1, "bots": [
          {"name": "staff-alpha", "sessionId": "s-alpha", "status": "active"},
          {"name": "staff-beta", "sessionId": "s-beta", "status": "active", "labels": ["long-running"]},
          {"name": "bot-gamma", "sessionId": "s-gamma", "status": "active"}
        ]}
        """#, to: dir.appendingPathComponent("fleet.json"))
        let staffURL = dir.appendingPathComponent("staff.json")
        let vm = FleetViewModel(
            store: StateStore(url: dir.appendingPathComponent("state.json")),
            rosterService: RosterService(
                fleetFile: FleetFile(url: dir.appendingPathComponent("fleet.json")), lister: EmptyLister()
            ),
            attacher: UnusedAttacher(),
            sleep: { _ in throw CancellationError() },
            fixedBotNames: ["bot-gamma"]
        )
        defer { vm.stop() }
        func outline() -> [String] { vm.staffRows.map { "\($0.entry.key):\($0.depth)" } }

        // No staff.json: the local preference, and labels decide the tab.
        await vm.refreshNow()
        #expect(outline() == ["bot-gamma:0"])
        #expect(vm.tabCounts(for: .longRunning).total == 1)

        try write(#"""
        {"version": 1, "staff": [
          {"name": "staff-alpha", "reportsTo": null}, {"name": "staff-beta", "reportsTo": "staff-alpha"}
        ]}
        """#, to: staffURL)
        await vm.refreshNow()
        #expect(outline() == ["staff-alpha:0", "staff-beta:1"])
        #expect(vm.visibleEntries.map(\.key) == ["staff-alpha", "staff-beta", "bot-gamma"])
        #expect(vm.visibleEntries.map { vm.canPin($0) } == [false, false, true])
        #expect(vm.tabCounts(for: .longRunning).total == 0)

        try write("{", to: staffURL)
        await vm.refreshNow()
        #expect(outline() == ["staff-alpha:0", "staff-beta:1"])
        #expect(vm.staffFailure != nil)
        #expect(vm.rosterFailure == nil)

        try write(#"{"version": 1, "staff": []}"#, to: staffURL)
        await vm.refreshNow()
        #expect(outline().isEmpty)
        #expect(vm.staffFailure == nil)
        #expect(vm.tabCounts(for: .longRunning).total == 1)
    }

    private func makeFleetDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pf-staff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url)
    }
}

private struct EmptyLister: SessionLister {
    func listSessions() async throws -> [DaemonSessionInfo] { [] }
}

private struct UnusedAttacher: SessionAttacher {
    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        throw CancellationError()
    }
}
