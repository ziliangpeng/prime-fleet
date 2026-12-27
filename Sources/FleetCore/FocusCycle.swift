public enum VoiceClipAction: Hashable, Sendable {
    case discard(String)
    case undoDiscard(String)
}

/// Window-level keyboard-focus stops shared by SwiftUI and the focus cycle.
public enum AppFocusTarget: Hashable, Sendable {
    case composer
    case voiceButton
    case quickReplyButton
    case voiceClipDisclosure
    case voiceClipAction(VoiceClipAction)
    case activityTrace
    case botLink(BotLinkFocusID)
    case subagentTree
    case sidebar
}

/// Pure helpers for Tab / Shift+Tab (issue #119). Only visible regions
/// participate; when none are present, AppKit handles Tab.
public enum AppFocusCycle {
    private static func stops(
        hasComposer: Bool,
        hasComposerEditor: Bool,
        hasSidebar: Bool,
        hasSubagentTree: Bool,
        hasActivityTrace: Bool,
        hasQuickReply: Bool,
        hasVoiceClipDisclosure: Bool,
        voiceClipActions: [VoiceClipAction],
        botLinks: [BotLinkFocusID]
    ) -> [AppFocusTarget] {
        var result: [AppFocusTarget] = []
        if hasComposer {
            // The recording strip replaces the composer editor while a
            // recording runs (issue #429): the composer stop is skipped
            // then, but the mic / Stop slot and the rest of the composer
            // family keep their stops.
            if hasComposerEditor {
                result.append(.composer)
            }
            result.append(.voiceButton)
            if hasQuickReply {
                result.append(.quickReplyButton)
            }
            if hasVoiceClipDisclosure {
                result.append(.voiceClipDisclosure)
            }
        }
        result += voiceClipActions.map(AppFocusTarget.voiceClipAction)
        if hasActivityTrace {
            result.append(.activityTrace)
        }
        result += botLinks.map(AppFocusTarget.botLink)
        if hasSubagentTree {
            result.append(.subagentTree)
        }
        if hasSidebar {
            result.append(.sidebar)
        }
        return result
    }

    public static func next(
        from current: AppFocusTarget?,
        hasComposer: Bool,
        hasComposerEditor: Bool = true,
        hasSidebar: Bool = true,
        hasSubagentTree: Bool = false,
        hasActivityTrace: Bool = false,
        hasQuickReply: Bool = false,
        hasVoiceClipDisclosure: Bool = false,
        voiceClipActions: [VoiceClipAction] = [],
        botLinks: [BotLinkFocusID] = []
    ) -> AppFocusTarget? {
        let stops = Self.stops(
            hasComposer: hasComposer,
            hasComposerEditor: hasComposerEditor,
            hasSidebar: hasSidebar,
            hasSubagentTree: hasSubagentTree,
            hasActivityTrace: hasActivityTrace,
            hasQuickReply: hasQuickReply,
            hasVoiceClipDisclosure: hasVoiceClipDisclosure,
            voiceClipActions: voiceClipActions,
            botLinks: botLinks
        )
        guard !stops.isEmpty else { return nil }
        guard let current, let index = stops.firstIndex(of: current) else {
            return stops.first
        }
        return stops[(index + 1) % stops.count]
    }

    public static func previous(
        from current: AppFocusTarget?,
        hasComposer: Bool,
        hasComposerEditor: Bool = true,
        hasSidebar: Bool = true,
        hasSubagentTree: Bool = false,
        hasActivityTrace: Bool = false,
        hasQuickReply: Bool = false,
        hasVoiceClipDisclosure: Bool = false,
        voiceClipActions: [VoiceClipAction] = [],
        botLinks: [BotLinkFocusID] = []
    ) -> AppFocusTarget? {
        let stops = Self.stops(
            hasComposer: hasComposer,
            hasComposerEditor: hasComposerEditor,
            hasSidebar: hasSidebar,
            hasSubagentTree: hasSubagentTree,
            hasActivityTrace: hasActivityTrace,
            hasQuickReply: hasQuickReply,
            hasVoiceClipDisclosure: hasVoiceClipDisclosure,
            voiceClipActions: voiceClipActions,
            botLinks: botLinks
        )
        guard !stops.isEmpty else { return nil }
        guard let current, let index = stops.firstIndex(of: current) else {
            return stops.last
        }
        return stops[(index - 1 + stops.count) % stops.count]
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

/// Escape cancels a recording anywhere in the window, leaves an idle mic
/// button, or leaves keyboard focus in the subagent tree without closing it.
public enum FocusCycleEscape: Equatable, Sendable {
    case cancelRecording
    case leaveVoiceButton
    case leaveVoiceClipAction
    case leaveActivityTrace
    case leaveBotLink
    case leaveSubagentTree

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
        switch current {
        case .voiceButton: return .leaveVoiceButton
        case .voiceClipAction, .voiceClipDisclosure: return .leaveVoiceClipAction
        case .activityTrace: return .leaveActivityTrace
        case .botLink: return .leaveBotLink
        case .subagentTree: return .leaveSubagentTree
        default: return nil
        }
    }
}
