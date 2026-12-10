/// The window's keyboard-focus targets for the Tab cycle (issue #119): the
/// composer, the voice mic/stop button, and the sidebar list. Lives in
/// `FleetCore` so both the app layer (`@FocusState`) and pure logic share
/// one definition; `nil` means "no target currently focused".
public enum AppFocusTarget: Hashable, Sendable {
    case composer
    case voiceButton
    case sidebar
}

/// Pure helpers for Tab / Shift+Tab (issue #119). Only visible regions
/// participate; with neither a composer nor a sidebar, AppKit handles Tab.
public enum AppFocusCycle {
    public static func next(
        from current: AppFocusTarget?, hasComposer: Bool, hasSidebar: Bool = true
    ) -> AppFocusTarget? {
        guard hasComposer else { return hasSidebar ? .sidebar : nil }
        switch current {
        case .composer: return .voiceButton
        case .voiceButton: return hasSidebar ? .sidebar : .composer
        case .sidebar, nil: return .composer
        }
    }

    public static func previous(
        from current: AppFocusTarget?, hasComposer: Bool, hasSidebar: Bool = true
    ) -> AppFocusTarget? {
        guard hasComposer else { return hasSidebar ? .sidebar : nil }
        switch current {
        case .composer, nil: return hasSidebar ? .sidebar : .voiceButton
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

/// Escape either cancels a recording anywhere in the window or leaves an idle mic button.
public enum FocusCycleEscape: Equatable, Sendable {
    case cancelRecording
    case leaveVoiceButton

    /// Only a focused composer editor can consume Escape for its popover.
    public static func hasActiveComposerPopover(
        isComposerFirstResponder: Bool, isComposerPopoverOpen: Bool
    ) -> Bool {
        isComposerFirstResponder && isComposerPopoverOpen
    }

    public static func action(
        keyCode: Int,
        hasModifiers: Bool,
        hasMarkedText: Bool,
        hasActiveComposerPopover: Bool,
        voiceInputState: VoiceInputState,
        current: AppFocusTarget?
    ) -> FocusCycleEscape? {
        guard keyCode == 53, !hasModifiers, !hasMarkedText, !hasActiveComposerPopover else { return nil }
        if case .recording = voiceInputState { return .cancelRecording }
        return current == .voiceButton ? .leaveVoiceButton : nil
    }
}
