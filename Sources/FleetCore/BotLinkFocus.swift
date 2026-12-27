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
            var occurrences: [InlineLocation: [String: Int]] = [:]
            for mention in index.mentions {
                var counters = occurrences[mention.location] ?? [:]
                let occurrence = counters[mention.name, default: 0]
                counters[mention.name] = occurrence + 1
                occurrences[mention.location] = counters
                targets.append(
                    BotLinkFocusID(
                        messageID: message.id,
                        location: mention.location,
                        name: mention.name,
                        occurrence: occurrence
                    )
                )
            }
        }
        return targets
    }
}
