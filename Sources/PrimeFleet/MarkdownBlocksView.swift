import FleetCore
import SwiftUI

private struct BotLinkRosterKey: EnvironmentKey {
    static let defaultValue = BotLinkRoster()
}

extension EnvironmentValues {
    var botLinkRoster: BotLinkRoster {
        get { self[BotLinkRosterKey.self] }
        set { self[BotLinkRosterKey.self] = newValue }
    }
}

/// One inline slot's text with the keyboard-focused bot link treatment
/// (issue #302): the focused mention carries a theme-aware background and
/// underline, and the slot is exposed to assistive technology as that link
/// while it owns focus. Unfocused slots render exactly as before.
private struct InlineSlotText: View {
    let messageID: String
    let index: MarkdownMentionIndex
    let location: InlineLocation
    var focusedBotLink: BotLinkFocusID? = nil

    /// The mention the focused link refers to, when it still exists in this
    /// slot (same location, name, and occurrence); a stale link renders
    /// unhighlighted.
    private var focusedMention: MarkdownMentionIndex.Mention? {
        guard let link = focusedBotLink, link.location == location else { return nil }
        return link.mention(in: index.mentions)
    }

    private var text: Text {
        var value = index.inline(at: location)
        if let mention = focusedMention,
           let range = Self.characterRange(for: mention.scalarRange, in: value)
        {
            value[range].backgroundColor = Color.accentColor.opacity(0.22)
            value[range].underlineStyle = .single
        }
        return Text(value)
    }

    var body: some View {
        if let link = focusedBotLink, focusedMention != nil {
            text
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Bot link @\(link.name)")
                .background(botLinkScrollAnchors)
        } else {
            text
                .background(botLinkScrollAnchors)
        }
    }

    /// Zero-size scroll anchors for this slot's linkable mentions (issue
    /// #402): one per link, carrying the exact identity the Tab cycle
    /// focuses, so the keyboard reveal can scroll to the link's own inline
    /// run instead of centering the whole message row. Always rendered —
    /// the reveal scroll runs synchronously on focus change, like the
    /// activity-trace and clip-action stops — and invisible to layout and
    /// accessibility.
    private var botLinkScrollAnchors: some View {
        ForEach(botLinkIDs, id: \.self) { id in
            Color.clear
                .frame(width: 0, height: 0)
                .id(id)
        }
    }

    /// The linkable mentions in this slot as focus-cycle link IDs, with the
    /// same per-slot, per-name occurrence counting `BotLinkFocusTargets`
    /// uses, so each anchor's identity matches its Tab-cycle stop exactly.
    private var botLinkIDs: [BotLinkFocusID] {
        var counters: [String: Int] = [:]
        var ids: [BotLinkFocusID] = []
        for mention in index.mentions where mention.location == location {
            let occurrence = counters[mention.name, default: 0]
            counters[mention.name] = occurrence + 1
            ids.append(
                BotLinkFocusID(
                    messageID: messageID,
                    location: location,
                    name: mention.name,
                    occurrence: occurrence
                )
            )
        }
        return ids
    }

    /// Converts a unicode-scalar offset range into the attributed string's
    /// character indices. Mentions carry scalar ranges (they must survive
    /// cache round-trips); rendering needs `AttributedString` indices.
    private static func characterRange(
        for scalarRange: Range<Int>, in value: AttributedString
    ) -> Range<AttributedString.Index>? {
        guard scalarRange.lowerBound < scalarRange.upperBound else { return nil }
        var start: AttributedString.Index?
        var end: AttributedString.Index?
        var offset = 0
        var index = value.startIndex
        while index < value.endIndex {
            if offset == scalarRange.lowerBound { start = index }
            offset += value.characters[index].unicodeScalars.count
            value.characters.formIndex(after: &index)
            if offset == scalarRange.upperBound {
                end = index
                break
            }
            if offset > scalarRange.upperBound { return nil }
        }
        guard let start, let end, start < end else { return nil }
        return start..<end
    }
}

struct AssistantMarkdownView: View {
    let blocks: [MarkdownBlock]
    /// The rendering message's ID: scopes the per-link scroll anchors the
    /// keyboard reveal targets (issue #402).
    let messageID: String
    let linkable: Bool
    let sourceGuards: MarkdownLinkGuards?
    /// The bot link that owns the Tab cycle's focus in this message, if any
    /// (issue #302). Already scoped to this message by the caller; `nil`
    /// renders exactly as before.
    var focusedBotLink: BotLinkFocusID? = nil
    var proseMaxWidth: CGFloat? = nil
    var baseDirectory: String? = nil
    @Environment(\.botLinkRoster) private var roster

    var body: some View {
        MarkdownBlocksView(
            blocks: blocks,
            messageID: messageID,
            index: MarkdownMentionIndex.build(blocks: blocks, roster: roster, linkable: linkable, sourceGuards: sourceGuards),
            focusedBotLink: focusedBotLink,
            proseMaxWidth: proseMaxWidth,
            baseDirectory: baseDirectory
        )
    }
}

/// Renders block-level Markdown with selectable inline formatting.
private struct MarkdownBlocksView: View {
    let blocks: [MarkdownBlock]
    let messageID: String
    let index: MarkdownMentionIndex
    var focusedBotLink: BotLinkFocusID? = nil
    var prefix: [Int] = []
    var proseMaxWidth: CGFloat? = nil
    var baseDirectory: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { row, block in
                blockView(block, path: prefix + [row])
                    .frame(maxWidth: maxWidth(for: block), alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock, path: [Int]) -> some View {
        switch block {
        case .paragraph:
            InlineSlotText(messageID: messageID, index: index, location: InlineLocation(path, .text), focusedBotLink: focusedBotLink)
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)

        case let .heading(level, _):
            InlineSlotText(messageID: messageID, index: index, location: InlineLocation(path, .heading), focusedBotLink: focusedBotLink)
                .font(headingFont(for: level))
                .fontWeight(.semibold)
                .padding(.top, level <= 2 ? 4 : 2)
                .fixedSize(horizontal: false, vertical: true)

        case let .bulletList(items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { itemIndex, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•")
                            .foregroundStyle(.secondary)
                        InlineSlotText(messageID: messageID, index: index, location: InlineLocation(path, .item(itemIndex)), focusedBotLink: focusedBotLink)
                            .font(.body)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, CGFloat(item.depth) * 16)
                }
            }
            .padding(.leading, 4)

        case let .numberedList(items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { itemIndex, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\(item.number).")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        InlineSlotText(messageID: messageID, index: index, location: InlineLocation(path, .item(itemIndex)), focusedBotLink: focusedBotLink)
                            .font(.body)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, CGFloat(item.depth) * 16)
                }
            }
            .padding(.leading, 4)

        case let .codeBlock(language, code):
            if language?.lowercased() == "svg" {
                InlineDiagramView(code: code, style: .standard) {
                    codeBlock(language: language, code: code)
                }
            } else {
                codeBlock(language: language, code: code)
            }

        case let .image(alt, source):
            InlineImageView(alt: alt, source: source, baseDirectory: baseDirectory, style: .standard)

        case let .table(table):
            MarkdownTableView(table: table, messageID: messageID, index: index, path: path, focusedBotLink: focusedBotLink)

        case let .blockquote(blocks):
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.secondary.opacity(0.4))
                    .frame(width: 3)
                MarkdownBlocksView(
                    blocks: blocks,
                    messageID: messageID,
                    index: index,
                    focusedBotLink: focusedBotLink,
                    prefix: path,
                    baseDirectory: baseDirectory
                )
            }
            .padding(.vertical, 2)
            .padding(.leading, 2)

        case .thematicBreak:
            // A standalone `---` renders as a horizontal rule, not as the
            // paragraph "---" (issue #73).
            Rectangle()
                .fill(Color.secondary.opacity(0.25))
                .frame(height: 1)
                .padding(.vertical, 6)
        }
    }

    private func maxWidth(for block: MarkdownBlock) -> CGFloat? {
        if case .table = block { return .infinity }
        return proseMaxWidth
    }

    private func codeBlock(language: String?, code: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let language, !language.isEmpty {
                Text(language)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            ScrollView(.horizontal, showsIndicators: true) {
                Text(code)
                    .font(.system(.callout, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            QuietInstrumentPalette.markdownCode,
            in: RoundedRectangle(cornerRadius: 6)
        )
    }

    private func headingFont(for level: Int) -> Font {
        switch level {
        case 1: return .title2
        case 2: return .title3
        case 3: return .headline
        case 4: return .subheadline
        default: return .callout
        }
    }
}

private struct MarkdownTableView: View {
    let table: MarkdownTable
    let messageID: String
    let index: MarkdownMentionIndex
    let path: [Int]
    var focusedBotLink: BotLinkFocusID? = nil

    var body: some View {
        ResponsiveMarkdownTable(columnCount: table.headers.count, horizontalPadding: 8, verticalSpacing: 6) {
            GridRow(alignment: .top) {
                ForEach(Array(table.headers.enumerated()), id: \.offset) { col, _ in
                    InlineSlotText(messageID: messageID, index: index, location: InlineLocation(path, .header(col)), focusedBotLink: focusedBotLink)
                        .fontWeight(.semibold)
                        .markdownTableCell(in: table, column: col)
                }
            }
            Divider()
                .gridCellUnsizedAxes(.horizontal)
            ForEach(Array(table.rows.enumerated()), id: \.offset) { rowIndex, row in
                GridRow(alignment: .top) {
                    ForEach(Array(row.enumerated()), id: \.offset) { col, _ in
                        InlineSlotText(messageID: messageID, index: index, location: InlineLocation(path, .cell(rowIndex, col)), focusedBotLink: focusedBotLink)
                            .markdownTableCell(in: table, column: col)
                    }
                }
            }
        }
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}
