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

struct AssistantMarkdownView: View {
    let blocks: [MarkdownBlock]
    let linkable: Bool
    var proseMaxWidth: CGFloat? = nil
    var baseDirectory: String? = nil
    @Environment(\.botLinkRoster) private var roster

    var body: some View {
        MarkdownBlocksView(
            blocks: blocks,
            index: MarkdownMentionIndex.build(blocks: blocks, roster: roster, linkable: linkable),
            proseMaxWidth: proseMaxWidth,
            baseDirectory: baseDirectory
        )
    }
}

/// Renders block-level Markdown with selectable inline formatting.
private struct MarkdownBlocksView: View {
    let blocks: [MarkdownBlock]
    let index: MarkdownMentionIndex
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
            Text(index.inline(at: InlineLocation(path, .text)))
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)

        case let .heading(level, _):
            Text(index.inline(at: InlineLocation(path, .heading)))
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
                        listContent(text: item.text, code: item.codeBlock, at: InlineLocation(path, .item(itemIndex)))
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
                        listContent(text: item.text, code: item.codeBlock, at: InlineLocation(path, .item(itemIndex)))
                    }
                    .padding(.leading, CGFloat(item.depth) * 16)
                }
            }
            .padding(.leading, 4)

        case let .codeBlock(language, code):
            codeOrDiagram(language: language, code: code)

        case let .image(alt, source):
            InlineImageView(alt: alt, source: source, baseDirectory: baseDirectory, style: .standard)

        case let .table(table):
            MarkdownTableView(table: table, index: index, path: path)

        case let .blockquote(blocks):
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.secondary.opacity(0.4))
                    .frame(width: 3)
                MarkdownBlocksView(blocks: blocks, index: index, prefix: path, baseDirectory: baseDirectory)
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

    @ViewBuilder
    private func listContent(text: String, code: MarkdownListCode?, at location: InlineLocation) -> some View {
        if let code {
            VStack(alignment: .leading, spacing: 8) {
                if !text.isEmpty { listText(at: location) }
                codeOrDiagram(language: code.language, code: code.code)
            }
        } else {
            listText(at: location)
        }
    }

    private func listText(at location: InlineLocation) -> some View {
        Text(index.inline(at: location))
            .font(.body)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func maxWidth(for block: MarkdownBlock) -> CGFloat? {
        if case .table = block { return .infinity }
        return proseMaxWidth
    }

    @ViewBuilder
    private func codeOrDiagram(language: String?, code: String) -> some View {
        if language?.lowercased() == "svg" {
            InlineDiagramView(code: code, style: .standard) {
                codeBlock(language: language, code: code)
            }
        } else {
            codeBlock(language: language, code: code)
        }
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
    let index: MarkdownMentionIndex
    let path: [Int]

    var body: some View {
        ResponsiveMarkdownTable(columnCount: table.headers.count, horizontalPadding: 8, verticalSpacing: 6) {
            GridRow(alignment: .top) {
                ForEach(Array(table.headers.enumerated()), id: \.offset) { col, _ in
                    Text(index.inline(at: InlineLocation(path, .header(col))))
                        .fontWeight(.semibold)
                        .markdownTableCell(in: table, column: col)
                }
            }
            Divider()
                .gridCellUnsizedAxes(.horizontal)
            ForEach(Array(table.rows.enumerated()), id: \.offset) { rowIndex, row in
                GridRow(alignment: .top) {
                    ForEach(Array(row.enumerated()), id: \.offset) { col, _ in
                        Text(index.inline(at: InlineLocation(path, .cell(rowIndex, col))))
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
