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
}
