/// Pure decision logic for the New Session keyboard shortcuts (issue #49,
/// product.md P9): Cmd+N quick-creates, Cmd+Shift+N opens the options sheet.
/// Matching is exact — any other modifier combination (or a key repeat) is
/// left to AppKit's normal behavior. SwiftUI's own `keyboardShortcut`
/// resolution is lenient about extra modifiers and picks the first item that
/// matches the bare key ("first match wins", including the macOS main menu),
/// so a Cmd+Shift+N event can fire the Cmd+N item; the app therefore routes
/// these two shortcuts through a local NSEvent monitor backed by this logic
/// and swallows the event before any menu matching.
import Foundation

public enum NewSessionKeyAction: Equatable, Sendable {
    /// Cmd+N: create right away in the home directory, daemon default model.
    case quickCreate
    /// Cmd+Shift+N: open the New Session sheet (folder picker + model).
    case presentOptions
    /// Anything else: not a New Session shortcut.
    case none
}

public enum NewSessionKeyLogic {
    /// `kVK_ANSI_N` (the virtual key code for the "n" key).
    public static let nKeyCode: UInt16 = 45

    public static func action(
        charactersIgnoringModifiers: String?,
        keyCode: UInt16,
        commandPressed: Bool,
        shiftPressed: Bool,
        optionPressed: Bool,
        controlPressed: Bool,
        isRepeat: Bool
    ) -> NewSessionKeyAction {
        guard !isRepeat,
            keyCode == Self.nKeyCode,
            charactersIgnoringModifiers?.lowercased() == "n"
        else { return .none }
        if commandPressed && !shiftPressed && !optionPressed && !controlPressed {
            return .quickCreate
        }
        if commandPressed && shiftPressed && !optionPressed && !controlPressed {
            return .presentOptions
        }
        return .none
    }
}
