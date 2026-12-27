import Foundation
import Testing
@testable import FleetCore

// Keyboard-focusable bot links in the active transcript (issue #302): the
// ordered enumeration mirrors the renderer's mention data, and the focus IDs
// stay stable across roster changes. Pure logic, no AppKit.

private let roster = BotLinkRoster(names: ["bot-alpha", "bot-beta"])

private func link(_ messageID: String, _ path: [Int], _ slot: InlineLocation.Slot, _ name: String, _ occurrence: Int = 0) -> BotLinkFocusID {
    BotLinkFocusID(messageID: messageID, location: InlineLocation(path, slot), name: name, occurrence: occurrence)
}

@Test func targetsFollowTranscriptOrderAcrossMessages() {
    let items: [ConversationItem] = [
        .assistant(AssistantMessageItem(id: "m1", text: "See @bot-alpha first.", isFinal: true)),
        .user(UserMessageItem(id: "u1", text: "ok")),
        .assistant(AssistantMessageItem(id: "m2", text: "Then @bot-beta, then @bot-alpha again.", isFinal: true)),
    ]
    let targets = BotLinkFocusTargets.targets(in: items, roster: roster)
    #expect(targets == [
        link("m1", [0], .text, "bot-alpha"),
        link("m2", [0], .text, "bot-beta"),
        link("m2", [0], .text, "bot-alpha"),
    ])
}

@Test func targetsFollowInlineOrderWithinOneMessage() {
    let text = """
    Lead @bot-alpha.

    - item @bot-beta
    - item @bot-alpha twice: @bot-alpha
    """
    let items: [ConversationItem] = [
        .assistant(AssistantMessageItem(id: "m1", text: text, isFinal: true)),
    ]
    let targets = BotLinkFocusTargets.targets(in: items, roster: roster)
    #expect(targets == [
        link("m1", [0], .text, "bot-alpha"),
        link("m1", [1], .item(0), "bot-beta"),
        link("m1", [1], .item(1), "bot-alpha", 0),
        link("m1", [1], .item(1), "bot-alpha", 1),
    ])
}

@Test func nonFinalElidedAndRetainedRepliesContributeNoTargets() {
    let items: [ConversationItem] = [
        .assistant(AssistantMessageItem(id: "streaming", text: "Working @bot-alpha", isStreaming: true)),
        .assistant(AssistantMessageItem(id: "elided", text: "Elided @bot-alpha", isFinal: true, isElided: true)),
        .assistant(AssistantMessageItem(id: "retained", text: "Retained @bot-alpha", isFinal: false)),
    ]
    #expect(BotLinkFocusTargets.targets(in: items, roster: roster).isEmpty)
}

@Test func emptyRosterYieldsNoTargets() {
    let items: [ConversationItem] = [
        .assistant(AssistantMessageItem(id: "m1", text: "See @bot-alpha.", isFinal: true)),
    ]
    #expect(BotLinkFocusTargets.targets(in: items, roster: BotLinkRoster()).isEmpty)
}

@Test func rosterChangeKeepsSurvivingLinkIDsStable() {
    let items: [ConversationItem] = [
        .assistant(AssistantMessageItem(id: "m1", text: "@bot-alpha and @bot-beta", isFinal: true)),
    ]
    let before = BotLinkFocusTargets.targets(in: items, roster: roster)
    #expect(before == [link("m1", [0], .text, "bot-alpha"), link("m1", [0], .text, "bot-beta")])

    // bot-alpha leaves the sidebar: its stop disappears, bot-beta's ID is
    // unchanged (same message, slot, name, occurrence).
    let after = BotLinkFocusTargets.targets(in: items, roster: BotLinkRoster(names: ["bot-beta"]))
    #expect(after == [link("m1", [0], .text, "bot-beta")])
    #expect(after.first == before.last)
}

@Test func enumerationIsDeterministicAcrossRebuilds() {
    let items: [ConversationItem] = [
        .assistant(AssistantMessageItem(id: "m1", text: "@bot-alpha and @bot-beta", isFinal: true)),
    ]
    #expect(
        BotLinkFocusTargets.targets(in: items, roster: roster)
            == BotLinkFocusTargets.targets(in: items, roster: roster)
    )
}

@Test func mentionLookupResolvesBySlotNameAndOccurrence() {
    let items: [ConversationItem] = [
        .assistant(AssistantMessageItem(id: "m1", text: "@bot-alpha, @bot-beta, @bot-alpha", isFinal: true)),
    ]
    // Guards must come from the trusted source ranges (a nil guard set
    // suppresses links entirely, exactly like the renderer).
    let parsed = MarkdownParser.parseForBotLinks("@bot-alpha, @bot-beta, @bot-alpha")
    let index = MarkdownMentionIndex.build(
        blocks: parsed.blocks,
        roster: roster,
        linkable: true,
        sourceGuards: parsed.botLinkGuards
    )
    #expect(index.mentions.count == 3)

    let first = link("m1", [0], .text, "bot-alpha", 0)
    let second = link("m1", [0], .text, "bot-alpha", 1)
    #expect(first.mention(in: index.mentions)?.name == "bot-alpha")
    #expect(second.mention(in: index.mentions)?.name == "bot-alpha")
    #expect(first.mention(in: index.mentions) != second.mention(in: index.mentions))

    // A stale name or an out-of-range occurrence resolves to nothing.
    #expect(link("m1", [0], .text, "bot-gone").mention(in: index.mentions) == nil)
    #expect(link("m1", [0], .text, "bot-alpha", 2).mention(in: index.mentions) == nil)
}
