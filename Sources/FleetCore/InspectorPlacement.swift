import CoreGraphics

/// Responsive placement and top-strip sizing for the inspector (requirements/ui/inspector.md).
public enum InspectorPlacement: Equatable, Sendable {
    /// Trailing column on the right side of the main pane.
    case trailing
    /// Full-width strip above the conversation inside the main pane column.
    case top

    /// Minimum window width for trailing placement.
    public static let trailingMinWindowWidth: CGFloat = 900
    /// Compact strip height when the inspector has no subagents in `.top` placement.
    public static let topEmptyHeight: CGFloat = 44
    /// Minimum height cap for a populated top inspector strip.
    public static let topMinHeight: CGFloat = 132
    /// Maximum height cap for a populated top inspector strip.
    public static let topMaxHeight: CGFloat = 320
    /// Maximum share of the main pane height a top inspector strip may claim.
    public static let topMaxHeightFraction: CGFloat = 0.40
    /// Conversation height preserved below the top inspector strip at supported window heights.
    public static let topReservedConversationHeight: CGFloat = 300

    /// Places the inspector on the right only when the window is at least 900 pt wide
    /// and at least as wide as it is tall; otherwise places it above the conversation.
    public static func placement(windowWidth: CGFloat, windowHeight: CGFloat) -> Self {
        (windowWidth >= trailingMinWindowWidth && windowWidth >= windowHeight) ? .trailing : .top
    }

    /// Maximum height for a populated top inspector strip in a main pane of `paneHeight` points.
    public static func maxTopHeight(paneHeight: CGFloat) -> CGFloat {
        let proportional = floor(paneHeight * topMaxHeightFraction)
        let leavingConversation = paneHeight - topReservedConversationHeight
        return max(topMinHeight, min(topMaxHeight, min(proportional, leavingConversation)))
    }
}
