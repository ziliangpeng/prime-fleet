import Foundation
import Testing
@testable import FleetCore

@Suite struct BotLabelTests {
    private static let fixture = #"""
    {
      "version": 1,
      "labels": {
        "sample-blue": {"displayName": "Sample Blue", "color": " BLUE ", "description": "Blue test label"},
        "sample-other": {"displayName": "Sample Other", "color": "not-a-color", "futureField": true},
        "sample-default": {}
      },
      "bots": [
        {"name": "bot-alpha", "sessionId": "fake-alpha", "status": "active",
         "labels": ["sample-other", "unknown-label", "", null, 1, "sample-blue", "sample-other", "sample-default"]},
        {"name": "bot-beta", "sessionId": "fake-beta", "status": "active", "labels": ["sample-blue"]},
        {"name": "bot-gamma", "sessionId": "fake-gamma", "status": "active"}
      ]
    }
    """#

    private func withFleetFile(_ fixture: String = Self.fixture, _ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("fleet.json")
        try Data(fixture.utf8).write(to: url)
        try body(url)
    }

    @Test func resolvesLabelsInBotOrderAndSkipsDuplicatesAndInvalidIDs() throws {
        try withFleetFile { url in
            let bots = try FleetFile(url: url).load()
            #expect(bots[0].labels == [
                BotLabel(id: "sample-other", displayName: "Sample Other", color: .gray),
                BotLabel(id: "unknown-label", displayName: "unknown-label", color: .gray),
                BotLabel(id: "sample-blue", displayName: "Sample Blue", color: .blue, description: "Blue test label"),
                BotLabel(id: "sample-default", displayName: "sample-default", color: .gray)
            ])
            #expect(bots[1].labels.map(\.id) == ["sample-blue"])
            #expect(bots[2].labels.isEmpty)
        }
    }

    @Test func missingRegistryStillShowsAssignedIDs() throws {
        try withFleetFile(#"{"bots":[{"name":"bot-alpha","sessionId":"fake-alpha","labels":["unregistered"]}]}"#) { url in
            let bot = try #require(FleetFile(url: url).load().first)
            #expect(bot.labels == [BotLabel(id: "unregistered", displayName: "unregistered", color: .gray)])
        }
    }

    @Test func olderFleetWithNoLabelFieldsLoadsWithoutLabels() throws {
        try withFleetFile(#"{"version":1,"bots":[{"name":"bot-alpha","sessionId":"fake-alpha","status":"active"}]}"#) { url in
            let bot = try #require(FleetFile(url: url).load().first)
            #expect(bot.isActive)
            #expect(bot.labels.isEmpty)
        }
    }

    @Test func retirementAndReinstatementPreserveRawLabels() throws {
        try withFleetFile { url in
            let store = FleetStore(url: url)
            func read() throws -> JSONValue {
                try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
            }
            let original = try read()
            let originalLabels = original["bots"]?.arrayValue?.map { $0["labels"] }

            try store.retireBot(named: "bot-alpha", sessionId: "fake-alpha")
            let retired = try read()
            #expect(retired["labels"] == original["labels"])
            #expect(retired["bots"]?.arrayValue?.map { $0["labels"] } == originalLabels)

            try store.reinstateBot(named: "bot-alpha", sessionId: "fake-alpha")
            #expect(try read() == original)
        }
    }

    @Test func mergeAndLiveStateCarryLabelsWithoutAddingThemToSessions() throws {
        try withFleetFile { url in
            let entries = try FleetFile(url: url).load()
            let sessions = [
                DaemonSessionInfo(activeSessionId: "fake-alpha", hasLiveWorker: true),
                DaemonSessionInfo(activeSessionId: "fake-session")
            ]
            let rows = mergeRoster(entries: entries, sessions: sessions).bots
            #expect(rows.map(\.labels) == entries.map(\.labels))
            #expect(rows[0].isOnline)
            #expect(!rows[1].isOnline)
            #expect(rows[1].withLiveState(
                activeSessionId: "fake-beta", isOnline: true, isWorking: false, lastActivityAt: nil
            ).labels == entries[1].labels)
            let sessionRows = mergeSessions(sessions: sessions, excludingBotSessionIds: Set(entries.map(\.sessionId)))
            #expect(sessionRows.count == 1)
            #expect(sessionRows[0].labels.isEmpty)
        }
    }
}
