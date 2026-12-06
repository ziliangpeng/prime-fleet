/// The window's keyboard-focus targets for the Tab cycle (issue #119): the
/// composer, the voice mic/stop button, and the sidebar list. Lives in
/// `FleetCore` so both the app layer (`@FocusState`) and pure logic share
/// one definition; `nil` means "no target currently focused".
public enum AppFocusTarget: Hashable, Sendable {
    case composer
    case voiceButton
    case sidebar
}

/// Pure helpers for the Tab / Shift+Tab focus cycle (issue #119), testable
/// without AppKit. With a composer visible the cycle has three stops
/// (`composer` → `voiceButton` → `sidebar` → `composer`, reversed by
/// Shift+Tab); without one (a read-only subagent child view or nothing
/// selected) every Tab lands on the sidebar.
public enum AppFocusCycle {
    /// The next Tab stop from `current`. `nil` (nothing focused) enters at
    /// the composer when one is visible.
    public static func next(from current: AppFocusTarget?, hasComposer: Bool) -> AppFocusTarget {
        guard hasComposer else { return .sidebar }
        switch current {
        case .composer: return .voiceButton
        case .voiceButton: return .sidebar
        case .sidebar, nil: return .composer
        }
    }

    /// The previous Tab stop (Shift+Tab) from `current`. `nil` (nothing
    /// focused) enters at the sidebar, the same place a collapsed cycle
    /// lands.
    public static func previous(from current: AppFocusTarget?, hasComposer: Bool) -> AppFocusTarget {
        guard hasComposer else { return .sidebar }
        switch current {
        case .composer, nil: return .sidebar
        case .voiceButton: return .composer
        case .sidebar: return .voiceButton
        }
    }
}

/// Which Tab press a key-down event is for the focus cycle (issues #119,
/// #165), testable without AppKit: the app layer reduces an `NSEvent` to a
/// virtual keyCode plus two modifier facts and asks this enum to classify.
public enum FocusCycleTab: Equatable, Sendable {
    /// Plain Tab (no choice modifier held): cycles forward.
    case plain
    /// Shift+Tab (Shift is the only choice modifier held): cycles backward.
    case shift

    /// Classifies a key-down event, or returns `nil` when it is not a
    /// focus-cycle Tab. Both plain Tab and Shift+Tab always arrive as
    /// virtual keyCode 48 (`kVK_Tab`); no other keyCode is ever Tab —
    /// notably 25, which is `kVK_ANSI_9` (the "9"/"(" key), not the
    /// `NSBackTabCharacter` value 0x19 (issue #165). Tab with Ctrl, Option
    /// or Command held passes through (`nil`) too.
    public static func kind(keyCode: Int, shift: Bool, hasOtherModifiers: Bool) -> FocusCycleTab? {
        guard keyCode == 48, !hasOtherModifiers else { return nil }
        return shift ? .shift : .plain
    }
}
