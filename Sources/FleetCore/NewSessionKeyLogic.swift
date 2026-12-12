/// Pure decision logic for the New Session keyboard shortcuts (issue #49,
/// requirements/ui/keyboard.md): Cmd+N quick-creates, Cmd+Shift+N opens the options sheet.
/// The local NSEvent monitor backed by this logic is the single owner of the
/// N+Command keys: it swallows every key event for the layout's N key with
/// Command held (any extra modifier, key repeats included) before AppKit's
/// menu key-equivalent matching, which is lenient about extra modifiers and
/// ignores Option — passing a Cmd+Option+N event on lets the Cmd+N menu item
/// fire (a real unwanted create). `action` decides what the swallowed event
/// does; `shouldSwallow` decides which events are ours at all.
///
/// Matching is by the event's characters (the logical key), not the physical
/// ANSI key code (#62): on non-QWERTY layouts the key that types "n" sits
/// elsewhere, and the physical key 45 types something else — swallowing that
/// would eat a Cmd+<other letter> press and do nothing. Characters are
/// layout-correct with Command held (macOS maps command shortcuts to the
/// layout's Latin equivalent) and unaffected by Option/Control; Shift only
/// uppercases.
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
    /// `kVK_ANSI_N`: the physical key that types "n" on US/ANSI layouts.
    /// Only the fallback of `shouldSwallow` (events without characters);
    /// real matching is by characters (see above, #62).
    public static let nKeyCode: UInt16 = 45

    public static func action(
        charactersIgnoringModifiers: String?,
        commandPressed: Bool,
        shiftPressed: Bool,
        optionPressed: Bool,
        controlPressed: Bool,
        isRepeat: Bool
    ) -> NewSessionKeyAction {
        guard !isRepeat,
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

    /// Whether the key monitor should swallow this key event before AppKit
    /// sees it: every event for the layout's N key with Command held belongs
    /// to the New Session shortcuts — Cmd+N, Cmd+Shift+N and every other
    /// Command combination, key repeats included. AppKit's menu
    /// key-equivalent matching ignores Option and is lenient about extra
    /// modifiers, so any N event passed on here can fire the Cmd+N menu item
    /// (for example Cmd+Option+N, which must never create a session).
    /// Matching is by characters, so a non-QWERTY layout's physical key 45
    /// (which types another letter) is not swallowed (#62); the ANSI key code
    /// is only the fallback when the event carries no characters.
    public static func shouldSwallow(
        keyCode: UInt16,
        commandPressed: Bool,
        charactersIgnoringModifiers: String?
    ) -> Bool {
        guard commandPressed else { return false }
        if let characters = charactersIgnoringModifiers, !characters.isEmpty {
            return characters.lowercased() == "n"
        }
        return keyCode == Self.nKeyCode
    }
}
