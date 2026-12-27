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

@Test func revealTargetsTheLinkItselfInsideAnOversizedMessage() {
    // Issue #402: a reply taller than the viewport must reveal the focused
    // link's own inline run, not center the whole message row (which can
    // leave the link itself off-screen).
    let text = String(repeating: "Filler paragraph.\n\n", count: 40) + "Deep link @bot-alpha here."
    let items: [ConversationItem] = [
        .assistant(AssistantMessageItem(id: "m1", text: text, isFinal: true)),
    ]
    let targets = BotLinkFocusTargets.targets(in: items, roster: roster)
    let deep = targets.last
    #expect(deep?.messageID == "m1")
    #expect(deep?.name == "bot-alpha")
    #expect(BotLinkReveal.target(for: deep!, liveLinks: targets) == .link(deep!))
}

@Test func revealFallsBackToTheMessageRowForStaleLinks() {
    // A stale link (its bot left the sidebar, or the mention vanished) has
    // no rendered anchor of its own, so the reveal keeps the message row.
    let alpha = link("m1", [0], .text, "bot-alpha")
    #expect(BotLinkReveal.target(for: alpha, liveLinks: []) == .message("m1"))

    // A live sibling link in the same slot does not adopt a stale
    // occurrence's anchor: identity includes the occurrence.
    let first = link("m1", [0], .text, "bot-alpha", 0)
    let second = link("m1", [0], .text, "bot-alpha", 1)
    #expect(BotLinkReveal.target(for: first, liveLinks: [first]) == .link(first))
    #expect(BotLinkReveal.target(for: second, liveLinks: [first]) == .message("m1"))
}

@Test func viewSideAndFocusSideDeriveIdenticalLinkIDsAcrossSlotKinds() {
    // Issue #414: the Tab cycle's stop IDs and the view's scroll-anchor IDs
    // must come out of one shared derivation. Build a message exercising
    // every inline slot kind — paragraph, heading, list items, table
    // headers and cells, nested blockquote — including duplicate mentions
    // of one bot in a slot, then compare the focus-target enumeration with
    // the IDs derived the way the view derives them (from the built index).
    let text = """
    Para @bot-alpha and @bot-beta.

    ## Heading @bot-beta

    - item @bot-alpha
    - item @bot-alpha twice: @bot-alpha

    | Col @bot-beta | Col @bot-alpha |
    |---|---|
    | cell @bot-alpha | cell @bot-beta |

    > quoted @bot-alpha
    > > nested @bot-beta
    """
    let items: [ConversationItem] = [
        .assistant(AssistantMessageItem(id: "m1", text: text, isFinal: true)),
    ]
    let focusSide = BotLinkFocusTargets.targets(in: items, roster: roster)

    // The view-side path: build the mention index exactly as the renderer
    // does for that message, then derive the IDs from the index.
    let message = AssistantMessageItem(id: "m1", text: text, isFinal: true)
    let index = MarkdownMentionIndex.build(
        blocks: message.blocks,
        roster: roster,
        linkable: true,
        sourceGuards: message.botLinkGuards
    )
    let viewSide = index.linkIDs(messageID: "m1")

    #expect(focusSide == viewSide)
    #expect(!focusSide.isEmpty)
    // Every slot kind contributed, and duplicates in one slot stay distinct.
    let slots = Set(focusSide.map(\.location))
    #expect(slots.contains { if case .text = $0.slot { return true } else { return false } })
    #expect(slots.contains { if case .heading = $0.slot { return true } else { return false } })
    #expect(slots.contains { if case .item = $0.slot { return true } else { return false } })
    #expect(slots.contains { if case .header = $0.slot { return true } else { return false } })
    #expect(slots.contains { if case .cell = $0.slot { return true } else { return false } })
    // Blockquote slots live under the quote's block path (nested quotes go
    // deeper), so some locations carry a multi-element path.
    #expect(slots.contains { $0.path.count > 1 })
    let duplicateSlot = focusSide.filter { $0.name == "bot-alpha" && $0.location.slot == .item(1) }
    #expect(duplicateSlot.map(\.occurrence) == [0, 1])
}
