import Foundation

/// Identifies one keyboard-focusable bot link occurrence in the active
/// transcript (issue #302): the assistant message, the inline slot, the
/// linked bot name, and the mention's occurrence within that slot (the n-th
/// mention of the same bot there). The occurrence keeps two mentions of the
/// same bot in one slot distinct, and counting it per slot and name means a
/// roster change never shifts a surviving link's ID. The bundle is scoped
/// per transcript view by `WindowFocusState`, so a root/child swap or
/// session change never inherits stale focus.
public struct BotLinkFocusID: Hashable, Sendable {
    public let messageID: String
    public let location: InlineLocation
    public let name: String
    public let occurrence: Int

    public init(messageID: String, location: InlineLocation, name: String, occurrence: Int) {
        self.messageID = messageID
        self.location = location
        self.name = name
        self.occurrence = occurrence
    }

    /// The mention this ID refers to in `mentions`, when it still exists
    /// (same slot, name, and occurrence); `nil` for a stale link.
    public func mention(in mentions: [MarkdownMentionIndex.Mention]) -> MarkdownMentionIndex.Mention? {
        let matches = mentions.filter { $0.location == location && $0.name == name }
        guard matches.indices.contains(occurrence) else { return nil }
        return matches[occurrence]
    }
}

/// Ordered enumeration of the bot links the active transcript renders
/// (issue #302), derived from the same `MarkdownMentionIndex` data the
/// renderer builds: transcript order (item order, then inline order within
/// the item). Only final, non-elided assistant messages can link (Tier 1
/// linkability), and only current roster names become links, so streaming,
/// elided and retained-partial replies contribute no stops and an empty
/// roster yields an empty list.
public enum BotLinkFocusTargets {
    public static func targets(
        in items: some Sequence<ConversationItem>,
        roster: BotLinkRoster
    ) -> [BotLinkFocusID] {
        var targets: [BotLinkFocusID] = []
        for item in items {
            guard case let .assistant(message) = item,
                  message.isFinal, !message.isElided
            else { continue }
            let index = MarkdownMentionIndex.build(
                blocks: message.blocks,
                roster: roster,
                linkable: true,
                sourceGuards: message.botLinkGuards
            )
            targets.append(contentsOf: index.linkIDs(messageID: message.id))
        }
        return targets
    }
}

public extension MarkdownMentionIndex {
    /// The ordered per-slot link IDs for one message (issue #414): one
    /// `BotLinkFocusID` per mention, in `mentions` order (transcript order),
    /// with the occurrence counted per inline slot and name so two mentions
    /// of the same bot in one slot stay distinct and a roster change never
    /// shifts a surviving link's ID. Both the Tab cycle's stop list
    /// (`BotLinkFocusTargets`) and the view's scroll anchors derive their
    /// IDs from here; the result stays parallel to `mentions`.
    func linkIDs(messageID: String) -> [BotLinkFocusID] {
        var occurrences: [InlineLocation: [String: Int]] = [:]
        return mentions.map { mention in
            var counters = occurrences[mention.location] ?? [:]
            let occurrence = counters[mention.name, default: 0]
            counters[mention.name] = occurrence + 1
            occurrences[mention.location] = counters
            return BotLinkFocusID(
                messageID: messageID,
                location: mention.location,
                name: mention.name,
                occurrence: occurrence
            )
        }
    }
}

/// The scroll target a keyboard-focused bot link reveals (issue #402). The
/// link's own inline run — the zero-size scroll anchor its slot renders at
/// the mention — when the link still renders, so a reply taller than the
/// viewport brings the link itself into view instead of centering the whole
/// message row. A link that went stale (roster or transcript change) keeps
/// the pre-#402 behavior and reveals its message row, the coarser anchor
/// that exists while the message renders. The reveal never expands the
/// transcript's render window in either case.
public enum BotLinkReveal {
    public enum Target: Hashable {
        /// The scroll anchor positioned on the focused mention's rendered text.
        case link(BotLinkFocusID)
        /// The link's message row (the pre-#402 reveal, kept for stale
        /// links whose own anchor no longer renders).
        case message(String)
    }

    /// Picks the reveal target for a focused link from the live link list
    /// the active transcript registered (the same list the Tab cycle steps
    /// through): a live link reveals itself, a stale one its message.
    public static func target(for link: BotLinkFocusID, liveLinks: [BotLinkFocusID]) -> Target {
        if liveLinks.contains(link) {
            return .link(link)
        }
        return .message(link.messageID)
    }
}
