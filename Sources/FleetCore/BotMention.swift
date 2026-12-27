/// The `@` bot-mention popover of the chat composer (issue #107): a pure,
/// unit-tested token parser and state machine, mirroring the slash-command
/// popover of issue #94 (`SlashCommand.swift`). The popover itself, its
/// keyboard wiring and the candidate list live in `PrimeFleet`
/// (`InputBarView`) and `FleetViewModel`; everything here is plain data plus
/// decisions, so the behaviour is testable without a GUI.
///
/// Typing `@` at the start of the composer or right after whitespace opens
/// a list of the active bots in sidebar order,
/// filtered live while typing (case-insensitive substring on the bot name).
/// Accepting a row replaces the `@<query>` token with `@<bot-name> ` (no
/// double space when a space already follows the token). An `@` inside a
/// word (an email address like `user@example.com`) never triggers.
import Foundation

/// One selectable row of the bot-mention popover: a bot's name and its
/// online state (the popover's status dot).
public struct BotMentionCandidate: Equatable, Identifiable, Sendable {
    public let name: String
    public let isOnline: Bool

    public init(name: String, isOnline: Bool) {
        self.name = name
        self.isOnline = isOnline
    }

    public var id: String { name }
}

/// The `@<query>` token the caret currently sits in: its UTF-16 range
/// (covering the `@` through the caret) and the query typed after the `@`.
public struct BotMentionToken: Equatable, Sendable {
    public let range: Range<Int>
    public let query: String

    public init(range: Range<Int>, query: String) {
        self.range = range
        self.query = query
    }
}

/// What accepting the selected row does (issue #107): the composer's new
/// text plus the caret's new UTF-16 offset (right after the inserted or
/// existing space).
public struct BotMentionReplacement: Equatable, Sendable {
    public let text: String
    public let cursorUTF16: Int

    public init(text: String, cursorUTF16: Int) {
        self.text = text
        self.cursorUTF16 = cursorUTF16
    }
}

/// Pure parse of the composer's draft (issue #107): the `@` token ending at
/// the caret, if any. Works on UTF-16 offsets (what `NSTextView` reports),
/// scanning code units so multi-unit characters (CJK is single-unit, emoji
/// are surrogate pairs) never split a character. `@` only counts at the very
/// start of the text or immediately after whitespace or a newline — an `@`
/// inside a word (an email address) returns nothing, and a query containing
/// whitespace (the scan stops before it reaches the `@`) returns nothing
/// too. An out-of-bounds caret offset returns nothing.
public enum BotMentionParser {
    public static func activeToken(in text: String, cursorUTF16: Int) -> BotMentionToken? {
        let nsText = text as NSString
        guard cursorUTF16 >= 0, cursorUTF16 <= nsText.length else { return nil }
        // Scan backwards over non-whitespace code units (surrogate halves of
        // a pair are not whitespace, so an emoji before the caret is skipped
        // as a whole) until whitespace or the start of the text.
        var start = cursorUTF16
        while start > 0, !isWhitespaceUnit(nsText.character(at: start - 1)) {
            start -= 1
        }
        guard start < cursorUTF16, nsText.character(at: start) == atSignUnit else { return nil }
        // The `@` must stand on its own: at index 0 or right after
        // whitespace/newline, so `foo@bar` (an email address) never opens
        // the popover.
        if start > 0, !isWhitespaceUnit(nsText.character(at: start - 1)) {
            return nil
        }
        let query = nsText.substring(with: NSRange(location: start + 1, length: cursorUTF16 - start - 1))
        return BotMentionToken(range: start..<cursorUTF16, query: query)
    }

    private static let atSignUnit: unichar = 0x40

    /// Whether one UTF-16 code unit is whitespace. Surrogate halves belong
    /// to a surrogate pair (an emoji), never whitespace.
    private static func isWhitespaceUnit(_ unit: unichar) -> Bool {
        guard !(0xD800...0xDFFF).contains(unit), let scalar = Unicode.Scalar(unit) else {
            return false
        }
        return scalar.properties.isWhitespace
    }
}

/// The popover's state machine (issue #107): the filtered rows, the selected
/// row and the token they belong to. The composer calls
/// `update(text:cursorUTF16:bots:)` on every draft or caret change;
/// `moveSelection`, `select`, `accept` and `escape` answer the popover's keys
/// (↑/↓, Tab/Return, Esc) and row clicks. An Esc keeps the popover closed
/// for the current token only — typing on reopens it, and a new token
/// (moving the caret, another `@`) reopens it right away.
public struct BotMentionSession: Equatable, Sendable {
    public private(set) var items: [BotMentionCandidate] = []
    public private(set) var selectedIndex: Int = 0
    public private(set) var activeToken: BotMentionToken? = nil

    /// The token an Esc dismissed, so typing on in the same token keeps the
    /// popover closed until the token changes.
    private var dismissedToken: BotMentionToken?

    public init() {}

    /// The popover is visible: a live token that was not dismissed, with at
    /// least one matching row. (A token with no matches stays logically
    /// active — Enter accepts nothing — but renders nothing.)
    public var isOpen: Bool {
        activeToken != nil && !items.isEmpty && dismissedToken == nil
    }

    /// Recompute the popover for the current draft and caret. Pure: same
    /// inputs, same state; the selected bot is kept by name while it still
    /// matches, otherwise the selection resets to the top.
    public mutating func update(text: String, cursorUTF16: Int, bots: [BotMentionCandidate]) {
        let token = BotMentionParser.activeToken(in: text, cursorUTF16: cursorUTF16)
        if token != dismissedToken {
            dismissedToken = nil
        }
        activeToken = token
        guard token != nil, dismissedToken == nil else {
            items = []
            selectedIndex = 0
            return
        }
        let query = token?.query ?? ""
        let filtered = query.isEmpty
            ? bots
            : bots.filter { $0.name.localizedCaseInsensitiveContains(query) }
        let selectedName = items.indices.contains(selectedIndex) ? items[selectedIndex].name : nil
        items = filtered
        if let selectedName, let index = filtered.firstIndex(where: { $0.name == selectedName }) {
            selectedIndex = index
        } else {
            selectedIndex = 0
        }
    }

    /// ↑/↓ while the popover is open: move the selection, clamped to the
    /// rows. A closed popover or an empty list is a no-op.
    public mutating func moveSelection(_ delta: Int) {
        guard isOpen, !items.isEmpty else { return }
        selectedIndex = min(max(selectedIndex + delta, 0), items.count - 1)
    }

    /// Set the selection from a popover row click (clamped like the keys).
    public mutating func select(_ index: Int) {
        guard isOpen, !items.isEmpty else { return }
        selectedIndex = min(max(index, 0), items.count - 1)
    }

    /// Tab/Return or a popover row click while the popover is open: replace
    /// the token's `@<query>` with `@<bot-name> ` and report the new text
    /// plus the caret position right after the space. When a space already
    /// follows the token, none is inserted (no double space) but the caret
    /// still lands past that space. Returns `nil` when there is nothing to
    /// accept — the caller still consumes the key — or when the caret is not
    /// in or at the end of the token (issue #449): acceptance follows the
    /// live caret, so a stale caret elsewhere in the draft never rewrites
    /// the token.
    public mutating func accept(in text: String, cursorUTF16: Int) -> BotMentionReplacement? {
        guard isOpen, items.indices.contains(selectedIndex), let token = activeToken,
            token.range.contains(cursorUTF16) || cursorUTF16 == token.range.upperBound
        else {
            return nil
        }
        let bot = items[selectedIndex]
        let nsText = text as NSString
        let inserted = "@\(bot.name)"
        let followedBySpace = token.range.upperBound < nsText.length
            && nsText.character(at: token.range.upperBound) == Self.spaceUnit
        let replacement = followedBySpace ? inserted : inserted + " "
        let newText = nsText.replacingCharacters(
            in: NSRange(location: token.range.lowerBound, length: token.range.count),
            with: replacement
        ) as String
        // The caret lands right after the inserted or existing space —
        // `lowerBound` still anchors the replacement, which occupies
        // `inserted`'s length either way.
        let newCursor = token.range.lowerBound + (inserted as NSString).length + 1
        activeToken = nil
        dismissedToken = nil
        items = []
        selectedIndex = 0
        return BotMentionReplacement(text: newText, cursorUTF16: newCursor)
    }

    /// Esc: close the popover for the current token but keep the text
    /// (issue #107). Returns whether the popover consumed the key; `false`
    /// means it was already closed, so the composer turns the Esc into its
    /// own unfocus.
    public mutating func escape() -> Bool {
        guard isOpen else { return false }
        dismissedToken = activeToken
        return true
    }

    private static let spaceUnit: unichar = 0x20
}
