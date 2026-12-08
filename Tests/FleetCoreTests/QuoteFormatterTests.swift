import Foundation
import Testing
@testable import FleetCore

struct QuoteFormatterTests {
    @Test(arguments: [
        ("  Fake line  ", "> Fake line"),
        ("one\ntwo", "> one\n> two"),
        ("\n one\n\n   indented\n \t\ntwo \n", "> one\n>\n>    indented\n>\n> two"),
        ("\r\none\r\ntwo\r\rthree\r", "> one\n> two\n>\n> three"),
    ])
    func formatsBlockquotes(selection: String, expected: String) {
        #expect(QuoteFormatter.formatBlockquote(selection) == expected)
    }

    @Test(arguments: ["", " \t\n\r\n"])
    func whitespaceSelectionIsANoOp(selection: String) {
        #expect(QuoteFormatter.formatBlockquote(selection) == nil)
        #expect(QuoteFormatter.appendingQuote(selection, to: "Existing draft") == nil)
    }

    @Test func appendsToEmptyDraftOrAfterReply() throws {
        #expect(QuoteFormatter.appendingQuote("one", to: "") == "> one\n\n")
        #expect(QuoteFormatter.appendingQuote("one", to: "  \n\t") == "> one\n\n")
        let first = try #require(QuoteFormatter.appendingQuote("one", to: "  Intro  \r\n\n"))
        #expect(first == "  Intro  \n\n> one\n\n")
        let second = try #require(QuoteFormatter.appendingQuote("two", to: first + "Reply A\n"))
        let third = QuoteFormatter.appendingQuote("three", to: second + "Reply B")
        #expect(third == "  Intro  \n\n> one\n\nReply A\n\n> two\n\nReply B\n\n> three\n\n")
    }

    @Test @MainActor func viewModelQuotesIntoDraftAndRequestsFocus() async throws {
        let directory = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = try await makeQuoteViewModel(in: directory, hasBots: true)
        defer { model.stop() }
        let firstFocus = model.inputFocusRequestID
        #expect(model.selectedKey == "bot-alpha")
        #expect(model.quoteSelection("one"))
        #expect(model.inputFocusRequestID == firstFocus + 1)
        model.currentDraft += "Reply A"
        #expect(model.quoteSelection("two"))
        #expect(model.currentDraft == "> one\n\nReply A\n\n> two\n\n")
        #expect(model.inputFocusRequestID == firstFocus + 2)

        #expect(!model.quoteSelection(" \t\n"))
        #expect(model.currentDraft == "> one\n\nReply A\n\n> two\n\n")
        #expect(model.inputFocusRequestID == firstFocus + 2)

        #expect(model.quoteSelection("Other row", for: "bot-beta"))
        #expect(model.selectedKey == "bot-alpha")
        #expect(model.draft(for: "bot-beta") == "> Other row\n\n")
        #expect(model.currentDraft == "> one\n\nReply A\n\n> two\n\n")
        #expect(model.inputFocusRequestID == firstFocus + 3)
    }

    @Test @MainActor func viewModelWithoutSelectionDoesNotQuote() async throws {
        let directory = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = try await makeQuoteViewModel(in: directory, hasBots: false)
        defer { model.stop() }
        let focus = model.inputFocusRequestID
        #expect(model.selectedKey == nil)
        #expect(!model.quoteSelection("Fake quote"))
        #expect(model.draftsByEntry.isEmpty)
        #expect(model.inputFocusRequestID == focus)
    }

    private func makeFixtureDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @MainActor private func makeQuoteViewModel(in directory: URL, hasBots: Bool) async throws -> FleetViewModel {
        let fleetFile = FleetFile(url: directory.appendingPathComponent("fleet.json"))
        let bots = hasBots ? #"""
            {"name":"bot-alpha","sessionId":"fake-session-alpha","status":"active"},
            {"name":"bot-beta","sessionId":"fake-session-beta","status":"active"}
            """# : ""
        try Data("{\"version\":1,\"bots\":[\(bots)]}".utf8).write(to: fleetFile.url)
        let model = FleetViewModel(
            store: StateStore(url: directory.appendingPathComponent("state.json")),
            rosterService: RosterService(fleetFile: fleetFile, lister: NoLiveSessions()),
            attacher: NoLiveSessions(),
            sleep: { _ in throw CancellationError() }
        )
        await model.refreshNow()
        return model
    }
}

private struct NoLiveSessions: SessionLister, SessionAttacher {
    func listSessions() async throws -> [DaemonSessionInfo] { [] }

    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        throw CancellationError()
    }
}
