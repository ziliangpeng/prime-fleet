import Foundation
import Testing
@testable import FleetCore

@Suite struct BotLinkFinalityTests {
    private let roster = BotLinkRoster(names: ["bot-alpha", "bot-beta", "a", "a-b"])

    private func assistant(_ text: String, stopReason: String? = nil) -> JSONValue {
        var fields: [String: JSONValue] = ["role": .string("assistant"), "content": .string(text)]
        if let stopReason {
            fields["stopReason"] = .string(stopReason)
            fields["errorMessage"] = .string("Fake provider error")
        }
        return .object(fields)
    }

    private func text(_ text: String) -> JSONValue { .object(["type": .string("text"), "text": .string(text)]) }

    private func toolUse(_ before: String, _ after: String) -> JSONValue {
        .object(["role": .string("assistant"), "content": .array([
            text(before), .object(["type": .string("toolCall"), "id": .string("fake-tool-id"), "name": .string("fake_tool")]), text(after),
        ])])
    }

    private func snapshot(_ messages: [JSONValue] = [], busy: Bool = false) -> DaemonSnapshot {
        DaemonSnapshot(activeSessionId: "fake-session", sessionFile: nil,
            snapshot: .object(["state": .object(["isStreaming": .bool(busy)])]), messages: messages,
            lastEventSequence: nil, lastEventGeneration: nil, chunkCount: 1)
    }

    private func apply(_ type: String, _ model: inout ConversationModel, message: JSONValue? = nil,
                       extra: [String: JSONValue] = [:]) {
        var event = extra
        event["type"] = .string(type)
        event["message"] = message
        model.apply(DaemonEventFrame(type: "session_event", value: .object([
            "activeSessionId": .string("fake-session"), "event": .object(event),
        ])))
        model.flushPendingStreamingUpdate()
    }

    private func replies(_ model: ConversationModel) -> [AssistantMessageItem] {
        model.items.compactMap { if case let .assistant(reply) = $0 { return reply }; return nil }
    }

    private func links(_ model: ConversationModel) -> [[String]] {
        replies(model).map {
            MarkdownMentionIndex.build(blocks: $0.blocks, roster: roster, linkable: $0.isFinal && !$0.isElided,
                                       sourceGuards: $0.botLinkGuards)
                .mentions.map(\.name)
        }
    }

    @Test(arguments: ["custom", "user", "toolResult"])
    func sideChannelCommitsAnUnlinkedPartial(_ role: String) {
        var model = ConversationModel(snapshot: snapshot())
        apply("message_update", &model, message: assistant("Ask @bot-alpha"))
        #expect(links(model) == [[]])
        apply("message_start", &model, message: .object([
            "role": .string(role), "customType": .string("fake_notice"), "content": .string("Fake side event"),
        ]))
        #expect(replies(model).map(\.isStreaming) == [false])
        #expect(replies(model).map(\.isFinal) == [false])
        #expect(links(model) == [[]])
        apply("message_update", &model, message: assistant("Next @bot-beta"))
        #expect(replies(model).map(\.isStreaming) == [false, true])
        #expect(links(model) == [[], []])
        apply("message_end", &model, message: assistant("Next @bot-beta"))
        #expect(replies(model).map(\.isFinal) == [false, true])
        #expect(links(model) == [[], ["bot-beta"]])
    }

    @Test func endAfterCustomStartAddsFinalRowWithoutReconcilingRetainedText() {
        var model = ConversationModel(snapshot: snapshot())
        let message = assistant("Ask @bot-alpha")
        apply("message_update", &model, message: message)
        apply("message_start", &model, message: .object(["role": .string("custom"), "content": .string("Fake custom event")]))
        let oldID = replies(model).first?.id
        #expect(links(model) == [[]])
        apply("message_end", &model, message: message)
        #expect(replies(model).map(\.text) == ["Ask @bot-alpha", "Ask @bot-alpha"])
        #expect(replies(model).map(\.isFinal) == [false, true])
        #expect(replies(model).first?.id == oldID)
        #expect(replies(model).last?.id != oldID)
        #expect(links(model) == [[], ["bot-alpha"]])
    }

    @Test(arguments: ["agent_end", "turn_end", "tool_execution_start", "message_end", "message_start", "session_closed"])
    func otherBoundariesCommitPartialButDoNotProveFinality(_ type: String) {
        var model = ConversationModel(snapshot: snapshot())
        apply("message_update", &model, message: assistant("Ask @bot-alpha"))
        switch type {
        case "session_closed":
            model.apply(DaemonEventFrame(type: type, value: .object(["activeSessionId": .string("fake-session")])))
        case "message_end":
            apply(type, &model, message: .object(["role": .string("custom"), "content": .string("Fake side event")]))
        case "message_start":
            apply(type, &model, message: assistant(""))
        case "turn_end":
            apply(type, &model, extra: ["error": .string("Fake error")])
            #expect(model.items.contains { if case .error = $0 { return true }; return false })
        default:
            apply(type, &model)
        }
        #expect(replies(model).map(\.isStreaming) == [false])
        #expect(replies(model).map(\.isFinal) == [false])
        #expect(links(model) == [[]])
    }

    @Test(arguments: ["success", "skipped", "aborted", "error"])
    func compactionOnlyRetainsUnlinkedText(_ outcome: String) {
        var model = ConversationModel(snapshot: snapshot())
        let partial = assistant("Ask @bot-alpha")
        apply("message_update", &model, message: partial)
        apply("compaction_start", &model)
        let extra: [String: JSONValue] = switch outcome {
        case "skipped": ["skipped": .bool(true)]
        case "aborted": ["aborted": .bool(true)]
        case "error": ["errorMessage": .string("Fake compaction error"), "errorSeverity": .string("error")]
        default: ["result": .object(["summary": .string("Fake summary")])]
        }
        apply("compaction_end", &model, extra: extra)
        #expect(replies(model).map(\.isStreaming) == [outcome != "success"])
        #expect(replies(model).map(\.isFinal) == [false])
        #expect(links(model) == [[]])
        if outcome != "success" {
            apply("message_end", &model, message: partial)
            #expect(links(model) == [["bot-alpha"]])
        }
    }

    @Test(arguments: ["aborted", "error"])
    func assistantEndWithTextLinksEvenOnFailure(_ stopReason: String) {
        var model = ConversationModel(snapshot: snapshot())
        apply("message_update", &model, message: assistant("Ask @a-b"))
        #expect(links(model) == [[]])
        apply("message_end", &model, message: assistant("Ask @a", stopReason: stopReason))
        #expect(replies(model).map(\.isFinal) == [true])
        #expect(links(model) == [["a"]])
    }

    @Test func busySnapshotStillContainsFinalHistory() {
        var model = ConversationModel(snapshot: snapshot([assistant("Old @bot-alpha"), assistant("Old @bot-beta")], busy: true))
        #expect(model.isWorking)
        #expect(replies(model).map(\.isFinal) == [true, true])
        #expect(links(model) == [["bot-alpha"], ["bot-beta"]])
        let live = assistant("Live @bot-beta")
        apply("message_update", &model, message: live)
        #expect(links(model) == [["bot-alpha"], ["bot-beta"], []])
        apply("message_end", &model, message: live)
        #expect(links(model) == [["bot-alpha"], ["bot-beta"], ["bot-beta"]])
    }

    @Test(arguments: [
        ("Ask @bot-alpha\n#", "Ask @bot-alpha\n#x"),
        ("- @bot-alpha\n  #", "- @bot-alpha\n  #x"),
        ("| A |\n| --- |\n| @bot-alpha |\nx", "| A |\n| --- |\n| @bot-alpha |\nx | y"),
        ("> @bot-alpha\u{0301}", "> @bot-alpha\u{0301}\n> Ask @bot-beta"),
    ]) func streamingReparsesWithoutCreatingLinks(_ partial: String, _ final: String) {
        var model = ConversationModel(snapshot: snapshot())
        apply("message_update", &model, message: assistant(partial))
        #expect(links(model) == [[]])
        apply("message_update", &model, message: assistant(final))
        #expect(links(model) == [[]])
        apply("message_end", &model, message: assistant(final))
        #expect(replies(model).map(\.isFinal) == [true])
        let history = ConversationModel(snapshot: snapshot([assistant(final)]))
        #expect(links(model) == links(history))
    }

    @Test(arguments: [true, false])
    func toolCallSeparatesTextSegmentsButDoesNotMakeEitherFinal(_ elideFirst: Bool) {
        let prefix = elideFirst ? "```text\n" + String(repeating: "x", count: ConversationLimits.maxStreamingTextLength) + "\n" : ""
        let before = prefix + "Ask @bot-alpha" + (elideFirst ? "\n```" : "")
        let after = "Then ask @bot-beta"
        let message = toolUse(before, after)
        var model = ConversationModel(snapshot: snapshot())
        apply("message_update", &model, message: message)
        #expect(replies(model).map(\.isElided) == [elideFirst, false])
        #expect(replies(model).map(\.isFinal) == [false, false])
        // When streaming elision cuts inside the fence, the parser can see its content as prose.
        if elideFirst {
            #expect(replies(model).first?.blocks.contains(.paragraph("… earlier streaming output elided")) == true)
        }
        #expect(links(model) == [[], []])
        apply("message_end", &model, message: message)
        #expect(replies(model).map(\.text) == [before, after])
        #expect(replies(model).map(\.isElided) == [false, false])
        #expect(replies(model).map(\.isFinal) == [true, true])
        #expect(links(model) == [elideFirst ? [] : ["bot-alpha"], ["bot-beta"]])
    }

    @Test func addingTextAfterWhitespaceDoesNotSetFinality() {
        var model = ConversationModel(snapshot: snapshot())
        let initial: JSONValue = .object(["role": .string("assistant"), "content": .array([text("Ask @bot-alpha"), text(" ")])])
        let extended: JSONValue = .object(["role": .string("assistant"), "content": .array([text("Ask @bot-alpha"), text("and @bot-beta")])])
        apply("message_update", &model, message: initial)
        #expect(links(model) == [[]])
        apply("message_update", &model, message: extended)
        #expect(replies(model).map(\.text) == ["Ask @bot-alpha\nand @bot-beta"])
        #expect(links(model) == [[]])
        apply("message_end", &model, message: extended)
        #expect(links(model) == [["bot-alpha", "bot-beta"]])
    }
}
