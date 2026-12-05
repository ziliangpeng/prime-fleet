import FleetCore
import SwiftUI

/// The Field Index Markdown renderer (issue #147): the study's `.rich`
/// article treatment — 13 pt body on the paper, display-cut headings with
/// the tight tracking, the fixed archival code plate (`#232D24` ground,
/// `#DDE8D2` text), mono uppercase table heads over hairline rules, and
/// links in the moss accent. Block content comes from the shared
/// `MarkdownParser`; only the paint is the study's.
struct FieldIndexMarkdown: View {
    @Environment(\.fleetSkin) private var skin
    let blocks: [MarkdownBlock]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
        .tint(skin.accent)
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock) -> some View {
        switch block {
        case let .paragraph(text):
            Text(MarkdownParser.inlineAttributedString(text))
                .font(.system(size: 13))
                .foregroundStyle(FieldIndexInk.ink)
                .fixedSize(horizontal: false, vertical: true)

        case let .heading(level, text):
            Text(MarkdownParser.inlineAttributedString(text))
                .font(headingFont(for: level))
                .tracking(level <= 2 ? -0.8 : 0)
                .foregroundStyle(FieldIndexInk.ink)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, level <= 2 ? 5 : 3)

        case let .bulletList(items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•")
                            .foregroundStyle(FieldIndexPalette.mutedSage)
                        Text(MarkdownParser.inlineAttributedString(item.text))
                            .font(.system(size: 13))
                            .foregroundStyle(FieldIndexInk.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, CGFloat(item.depth) * 16)
                }
            }
            .padding(.leading, 19)

        case let .numberedList(items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\(item.number).")
                            .foregroundStyle(FieldIndexPalette.mutedSage)
                            .monospacedDigit()
                        Text(MarkdownParser.inlineAttributedString(item.text))
                            .font(.system(size: 13))
                            .foregroundStyle(FieldIndexInk.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, CGFloat(item.depth) * 16)
                }
            }
            .padding(.leading, 19)

        case let .codeBlock(language, code):
            VStack(alignment: .leading, spacing: 4) {
                if let language, !language.isEmpty {
                    Text(language)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(FieldIndexInk.hint)
                }
                ScrollView(.horizontal, showsIndicators: true) {
                    Text(code)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(FieldIndexInk.codeText)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                FieldIndexInk.codeGround,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )

        case let .table(table):
            FieldIndexMarkdownTable(table: table)

        case let .blockquote(blocks):
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(FieldIndexInk.hint.opacity(0.4))
                    .frame(width: 3)
                FieldIndexMarkdown(blocks: blocks)
            }
            .padding(.vertical, 2)
            .padding(.leading, 2)

        case .thematicBreak:
            Rectangle()
                .fill(skin.hairlineColor)
                .frame(height: 1)
                .padding(.vertical, 6)
        }
    }

    /// The study styles its article's h2 at 21 pt with the tight display
    /// tracking; h1 rides slightly larger, the deeper levels fall back to
    /// the body cut.
    private func headingFont(for level: Int) -> Font {
        switch level {
        case 1: return .system(size: 22, weight: .semibold)
        case 2: return .system(size: 21, weight: .semibold)
        case 3: return .system(size: 15, weight: .semibold)
        case 4: return .system(size: 13, weight: .semibold)
        default: return .system(size: 13, weight: .semibold)
        }
    }
}

/// The study's table (`.rich table`): full-width 12 pt rows over hairline
/// rules, mono uppercase heads in the weak tone.
private struct FieldIndexMarkdownTable: View {
    @Environment(\.fleetSkin) private var skin
    let table: MarkdownTable

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(table.headers.enumerated()), id: \.offset) { col, header in
                        Text(MarkdownParser.inlineAttributedString(header.uppercased()))
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .tracking(0.7)
                            .foregroundStyle(FieldIndexPalette.mutedSage)
                            .gridColumnAlignment(columnAlignment(col))
                            .padding(.vertical, 6)
                    }
                }
                Rectangle()
                    .fill(skin.hairlineColor)
                    .frame(height: 1)
                    .gridCellUnsizedAxes(.horizontal)
                ForEach(Array(table.rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { col, cell in
                            Text(MarkdownParser.inlineAttributedString(cell))
                                .font(.system(size: 12))
                                .foregroundStyle(FieldIndexInk.ink)
                                .gridColumnAlignment(columnAlignment(col))
                                .padding(.vertical, 6)
                        }
                    }
                    Rectangle()
                        .fill(skin.hairlineColor)
                        .frame(height: 1)
                        .gridCellUnsizedAxes(.horizontal)
                }
            }
        }
    }

    private func columnAlignment(_ index: Int) -> HorizontalAlignment {
        guard table.alignments.indices.contains(index) else { return .leading }
        switch table.alignments[index] {
        case .left, .none: return .leading
        case .center: return .center
        case .right: return .trailing
        }
    }
}
