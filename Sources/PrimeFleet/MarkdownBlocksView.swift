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

    var body: some View {
        let value = index.inline(at: location)
        let mentions = mentionRanges(in: value)
        if mentions.isEmpty {
            Text(value)
        } else {
            let text = markedText(value, mentions: mentions)
            Group {
                if let link = focusedBotLink, mentions.contains(where: { $0.id == link }) {
                    text
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Bot link @\(link.name)")
                } else {
                    text
                }
            }
            .overlayPreferenceValue(Text.LayoutKey.self) { layouts in
                GeometryReader { proxy in
                    let points = anchorPoints(in: layouts, proxy: proxy)
                    let ids = mentions.map(\.id).filter { points[$0] != nil }
                    LinkAnchorLayout(points: ids.compactMap { points[$0] }) {
                        ForEach(ids, id: \.self) { id in
                            Color.clear
                                .frame(width: 0, height: 0)
                                .id(id)
                        }
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }

    /// Place the ID-bearing child itself: a visual offset is not the frame
    /// ScrollViewProxy uses. The overlay leaves the Text's size unchanged.
    private struct LinkAnchorLayout: Layout {
        let points: [CGPoint]

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            proposal.replacingUnspecifiedDimensions()
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            for (subview, point) in zip(subviews, points) {
                subview.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), proposal: .zero)
            }
        }
    }

    private struct LinkAttribute: TextAttribute {
        let id: BotLinkFocusID
    }

    private typealias MentionRange = (id: BotLinkFocusID, range: Range<AttributedString.Index>)

    /// Join the attributed fragments into one selectable Text. Marking the
    /// mention (not its URL) keeps repeated links to the same bot distinct.
    private func markedText(_ value: AttributedString, mentions: [MentionRange]) -> Text {
        var text = Text(verbatim: "")
        var start = value.startIndex
        for (id, range) in mentions {
            if start < range.lowerBound {
                let prefix = Text(AttributedString(value[start..<range.lowerBound]))
                text = Text("\(text)\(prefix)")
            }
            var mention = AttributedString(value[range])
            if id == focusedBotLink {
                mention.backgroundColor = Color.accentColor.opacity(0.22)
                mention.underlineStyle = .single
            }
            let link = Text(mention).customAttribute(LinkAttribute(id: id))
            text = Text("\(text)\(link)")
            start = range.upperBound
        }
        if start < value.endIndex {
            let tail = Text(AttributedString(value[start..<value.endIndex]))
            text = Text("\(text)\(tail)")
        }
        return text
    }

    /// Position zero-size scroll targets on SwiftUI's actual laid-out runs
    /// (issue #402). Use the first rendered fragment of each mention if it
    /// wraps. Targets exist before focus changes and don't affect the Text's
    /// layout or selection.
    private func anchorPoints(
        in layouts: [Text.LayoutKey.AnchoredLayout], proxy: GeometryProxy
    ) -> [BotLinkFocusID: CGPoint] {
        var points: [BotLinkFocusID: CGPoint] = [:]
        for entry in layouts {
            let origin = proxy[entry.origin]
            for line in entry.layout {
                for run in line {
                    guard let id = run[LinkAttribute.self]?.id, points[id] == nil else { continue }
                    let rect = run.typographicBounds.rect
                    points[id] = CGPoint(x: origin.x + rect.midX, y: origin.y + rect.midY)
                }
            }
        }
        return points
    }

    /// Pair each mention's character range with the same ID used by the
    /// focus cycle. The index lists each slot's mentions in text order, so
    /// one scan can convert their scalar offsets to character boundaries.
    private func mentionRanges(in value: AttributedString) -> [MentionRange] {
        var counters: [String: Int] = [:]
        var offset = 0
        var cursor = value.startIndex
        func advance(to target: Int) -> AttributedString.Index? {
            while offset < target, cursor < value.endIndex {
                offset += value.characters[cursor].unicodeScalars.count
                value.characters.formIndex(after: &cursor)
            }
            return offset == target ? cursor : nil
        }
        return index.mentions.compactMap { mention in
            guard mention.location == location else { return nil }
            let occurrence = counters[mention.name, default: 0]
            counters[mention.name] = occurrence + 1
            guard let start = advance(to: mention.scalarRange.lowerBound),
                  let end = advance(to: mention.scalarRange.upperBound), start < end else { return nil }
            let id = BotLinkFocusID(messageID: messageID, location: location, name: mention.name, occurrence: occurrence)
            return (id, start..<end)
        }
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
