import Foundation

public enum MarkdownTableLayout {
    public static let minColumnWidth: CGFloat = 60

    /// `horizontalPadding` is the inset on each side of the table.
    /// A nonpositive width is treated as not yet measured.
    public static func shouldScrollHorizontally(
        columnCount: Int,
        availableWidth: CGFloat,
        horizontalSpacing: CGFloat,
        horizontalPadding: CGFloat
    ) -> Bool {
        guard columnCount > 1, availableWidth > 0 else { return false }
        let minimumWidth = CGFloat(columnCount) * minColumnWidth
            + CGFloat(columnCount - 1) * horizontalSpacing
            + 2 * horizontalPadding
        return availableWidth < minimumWidth
    }
}
