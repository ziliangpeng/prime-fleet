import FleetCore
import SwiftUI

/// Renders block-level Markdown from `FleetCore.MarkdownParser` with selectable
/// inline formatting (requirements/product.md P5).
struct MarkdownBlocksView: View {
    @Environment(\.fleetSkin) private var skin
    let blocks: [MarkdownBlock]
    var proseMaxWidth: CGFloat? = nil
    var baseDirectory: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
                    .frame(maxWidth: maxWidth(for: block), alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock) -> some View {
        switch block {
        case let .paragraph(text):
            Text(MarkdownParser.inlineAttributedString(text))
                .font(skin.bodyFont)
                .fixedSize(horizontal: false, vertical: true)

        case let .heading(level, text):
            Text(MarkdownParser.inlineAttributedString(text))
                .font(headingFont(for: level))
                .fontWeight(.semibold)
                .padding(.top, level <= 2 ? 4 : 2)
                .fixedSize(horizontal: false, vertical: true)

        case let .bulletList(items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•")
                            .foregroundStyle(.secondary)
                        Text(MarkdownParser.inlineAttributedString(item.text))
                            .font(skin.bodyFont)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, CGFloat(item.depth) * 16)
                }
            }
            .padding(.leading, 4)

        case let .numberedList(items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\(item.number).")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Text(MarkdownParser.inlineAttributedString(item.text))
                            .font(skin.bodyFont)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, CGFloat(item.depth) * 16)
                }
            }
            .padding(.leading, 4)

        case let .codeBlock(language, code):
            if language?.lowercased() == "svg" {
                InlineDiagramView(code: code, style: .standard(skin: skin)) {
                    codeBlock(language: language, code: code)
                }
            } else {
                codeBlock(language: language, code: code)
            }

        case let .image(alt, source):
            InlineImageView(alt: alt, source: source, baseDirectory: baseDirectory, style: .standard(skin: skin))

        case let .table(table):
            MarkdownTableView(table: table)

        case let .blockquote(blocks):
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.secondary.opacity(0.4))
                    .frame(width: 3)
                MarkdownBlocksView(blocks: blocks, baseDirectory: baseDirectory)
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
                    .font(skin.codeFont)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            skin.codeBlockBackground,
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

    var body: some View {
        ResponsiveMarkdownTable(columnCount: table.headers.count, horizontalPadding: 8, verticalSpacing: 6) {
            GridRow(alignment: .top) {
                ForEach(Array(table.headers.enumerated()), id: \.offset) { col, header in
                    Text(MarkdownParser.inlineAttributedString(header))
                        .fontWeight(.semibold)
                        .markdownTableCell(in: table, column: col)
                }
            }
            Divider()
                .gridCellUnsizedAxes(.horizontal)
            ForEach(Array(table.rows.enumerated()), id: \.offset) { _, row in
                GridRow(alignment: .top) {
                    ForEach(Array(row.enumerated()), id: \.offset) { col, cell in
                        Text(MarkdownParser.inlineAttributedString(cell))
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
