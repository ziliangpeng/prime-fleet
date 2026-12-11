import FleetCore
import SwiftUI

/// Measures the viewport, not the grid, so scroll contents cannot affect the
/// decision to scroll. The grid keeps its intrinsic height in lazy transcripts.
struct ResponsiveMarkdownTable<Rows: View>: View {
    let columnCount: Int
    var horizontalPadding: CGFloat = 0
    let verticalSpacing: CGFloat
    @ViewBuilder let rows: () -> Rows

    @State private var availableWidth: CGFloat = 0
    private let horizontalSpacing: CGFloat = 14

    var body: some View {
        Group {
            if MarkdownTableLayout.shouldScrollHorizontally(
                columnCount: columnCount,
                availableWidth: availableWidth,
                horizontalSpacing: horizontalSpacing,
                horizontalPadding: horizontalPadding
            ) {
                ScrollView(.horizontal) {
                    grid
                }
            } else {
                grid
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
    }

    private var grid: some View {
        Grid(alignment: .leading, horizontalSpacing: horizontalSpacing, verticalSpacing: verticalSpacing) {
            rows()
        }
        .padding(.horizontal, horizontalPadding)
    }
}

extension View {
    func markdownTableCell(in table: MarkdownTable, column: Int) -> some View {
        let alignment = table.alignments.indices.contains(column) ? table.alignments[column] : .none
        let textAlignment: TextAlignment
        let frameAlignment: Alignment
        switch alignment {
        case .left, .none: (textAlignment, frameAlignment) = (.leading, .leading)
        case .center: (textAlignment, frameAlignment) = (.center, .center)
        case .right: (textAlignment, frameAlignment) = (.trailing, .trailing)
        }
        return self
            .multilineTextAlignment(textAlignment)
            .fixedSize(horizontal: false, vertical: true)
            .frame(
                minWidth: table.headers.count > 1 ? MarkdownTableLayout.minColumnWidth : 0,
                maxWidth: .infinity,
                alignment: frameAlignment
            )
    }
}
