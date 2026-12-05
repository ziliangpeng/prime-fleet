/// Subagent panel sizing (issue #64): the trailing panel column is
/// user-resizable between these bounds; the default is the fixed width the
/// panel had before (issue #50).
public enum SubagentPanelWidth {
    /// The panel's default width: issue #50's fixed ~260 pt column.
    public static let defaultValue: Double = 260
    /// The narrowest width the user can drag the panel to.
    public static let minimum: Double = 200
    /// The widest width the user can drag the panel to.
    public static let maximum: Double = 480

    /// The horizontal space (points) the leading columns claim whenever the
    /// panel is shown: the `NavigationSplitView` refuses to shrink below its
    /// measured minimum (~587 pt: the sidebar's 190 pt floor plus the detail
    /// column's own floor and the divider), and the panel's 14 pt resize
    /// handle (widened hit strip, issue #73) sits between it and the panel.
    /// A panel wider than the window minus this amount overflows the
    /// window's `HStack` and clips the sidebar on the left and the panel on
    /// the right (PR #68 review).
    public static let reservedLeadingWidth: Double = 601

    /// The width to use for a raw value (dragged, hand-edited state file):
    /// clamped into the allowed range and rounded to whole points.
    public static func normalized(_ width: Double) -> Double {
        min(maximum, max(minimum, width)).rounded()
    }

    /// The effective panel width for a stored value; `nil` (missing key,
    /// older state file) means the default.
    public static func effective(_ stored: Double?) -> Double {
        normalized(stored ?? defaultValue)
    }

    /// The widest width the panel may take in a window of `windowWidth`
    /// points: at most `maximum`, but never wider than the space left beside
    /// the split view and the resize handle (`reservedLeadingWidth`), and
    /// never below `minimum`. The window applies this both while a drag runs
    /// (the drag stops here) and when it renders a persisted width. The
    /// reserved leading width is a parameter (issue #131) defaulting to the
    /// Classic shell's value: a future skin with different leading columns
    /// passes its own without reintroducing overflow.
    public static func maxWidth(
        windowWidth: Double,
        reservedLeadingWidth: Double = Self.reservedLeadingWidth
    ) -> Double {
        min(maximum, max(minimum, (windowWidth - reservedLeadingWidth).rounded()))
    }

    /// The width to render for a stored value in a window of `windowWidth`
    /// points: the stored preference capped at what the window can fit. The
    /// stored preference itself is left as chosen — a narrower window shows
    /// a capped panel, and a later wider window shows the full stored width
    /// again (the capping never rewrites `state.json` by itself). The
    /// reserved leading width parameter (issue #131) flows into the cap; it
    /// defaults to the Classic shell's value.
    public static func effective(
        _ stored: Double?,
        windowWidth: Double,
        reservedLeadingWidth: Double = Self.reservedLeadingWidth
    ) -> Double {
        min(
            effective(stored),
            maxWidth(windowWidth: windowWidth, reservedLeadingWidth: reservedLeadingWidth)
        )
    }
}
