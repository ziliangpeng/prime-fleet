import FleetCore
import Foundation
import Observation

/// Owner- and session-scoped keyboard focus inside the active transcript's
/// activity trace (issue #242). Bundling owner, session and control into one
/// value guarantees that a root/child swap or session change never inherits
/// stale focus even when group or entry IDs coincide.
struct ActivityTraceFocus: Equatable {
    let ownerID: UUID
    let sessionID: String
    let control: ActivityTraceControlID
}

/// Owner- and session-scoped keyboard focus on one bot link in the active
/// transcript (issue #302), mirroring `ActivityTraceFocus`: a root/child
/// swap or session change never inherits stale focus even when message IDs
/// coincide.
struct BotLinkFocus: Equatable {
    let ownerID: UUID
    let sessionID: String
    let id: BotLinkFocusID
}

/// Reference-backed, observable keyboard-focus state for the main window
/// (issue #123). The `NSEvent` local monitor for the Tab/Space/Return cycle
/// cannot read the mic-button focus from a captured `FocusState.Binding`:
/// inside the escaping monitor callback the binding reads back stale or
/// `nil` (especially right after `window.makeFirstResponder(nil)` or with
/// Full Keyboard Access off), so Space/Return on the mic never fired. The
/// mic-button flag and the composer popover flag instead live in this plain
/// observable object owned by `@State` in `MainWindowView`; both the key
/// monitor and SwiftUI observe the same live instance, so the focus ring
/// and the Space/Return handler can never disagree.
@MainActor
@Observable
final class WindowFocusState {
    /// Whether the mic/stop button owns keyboard focus in the Tab cycle:
    /// true from `Tab` onto the button until focus moves to the composer or
    /// the sidebar, the user clicks back into the text box, or the composer
    /// disappears. Stays true while a recording runs, so a second
    /// Space/Return stops and sends.
    var isVoiceButtonFocused = false

    /// Whether one of the composer's inline popovers (slash #94 or mention
    /// #107) is open, kept by the input bar so the Tab-cycle key monitor can
    /// leave the Tab to the popover's completion (issue #119). Lives here —
    /// not in a `@State` bool behind a captured `Binding` — for the same
    /// live-read reason as `isVoiceButtonFocused` (issue #123).
    var isComposerPopoverOpen = false

    /// Whether the cross-tab quick-search overlay is currently open, kept live
    /// on this reference object so key monitors read it without stale captures.
    var isQuickSearchOpen = false

    /// The window's current `@FocusState` target, mirrored here by the
    /// window shell on every change (issue #131): the Tab-cycle key monitor
    /// reads this live instance — a captured `FocusState.Binding` reads
    /// back stale or `nil` inside the `NSEvent` monitor (the issue #123
    /// lesson), so the monitor now reads zero captured bindings.
    var appFocus: AppFocusTarget? = nil

    /// Controls exposed by the rendered voice bar and root transcript.
    var voiceClipActions: [VoiceClipAction] = []

    var focusedVoiceClipAction: VoiceClipAction? {
        guard case let .voiceClipAction(action) = appFocus else { return nil }
        return action
    }

    func clearVoiceClipActionFocus() {
        if focusedVoiceClipAction != nil { appFocus = nil }
    }

    /// Owner of the unsent-clips bar's Show-all disclosure registration
    /// (issue #311): a per-mount UUID, so an outgoing bar's `.onDisappear`
    /// never wipes an incoming bar's registration (the activity-trace
    /// `unregisterActivityTrace(ownerID:)` pattern).
    private(set) var voiceClipDisclosureOwner: UUID? = nil

    /// Whether the mounted bar's Show-all disclosure is a Tab-cycle stop:
    /// the bar shows more than three unsent clips.
    private(set) var isVoiceClipDisclosureAvailable = false

    /// Expands or collapses the bar list on Space / Return when the
    /// disclosure owns keyboard focus (issue #311).
    private(set) var activateVoiceClipDisclosure: (() -> Void)? = nil

    /// Whether the unsent-clips Show-all disclosure owns keyboard focus in
    /// the Tab cycle (issue #311).
    var isVoiceClipDisclosureFocused: Bool {
        appFocus == .voiceClipDisclosure
    }

    /// Atomically clears disclosure focus and any `.voiceClipDisclosure`
    /// `appFocus` ownership in one operation.
    func clearVoiceClipDisclosureFocus() {
        if isVoiceClipDisclosureFocused { appFocus = nil }
    }

    /// Registers the mounted bar's disclosure: whether the Show-all button
    /// is a Tab-cycle stop (more than three unsent clips) and the closure
    /// that toggles the bar list on Space / Return. Re-registering the same
    /// owner just refreshes availability and the activation closure.
    func registerVoiceClipDisclosure(
        owner: UUID,
        available: Bool,
        activate: @escaping () -> Void
    ) {
        voiceClipDisclosureOwner = owner
        isVoiceClipDisclosureAvailable = available
        activateVoiceClipDisclosure = activate
    }

    /// Unregisters the bar only if it is still the registered owner, so an
    /// outgoing bar's `.onDisappear` never wipes an incoming bar's
    /// registration.
    func unregisterVoiceClipDisclosure(owner: UUID) {
        guard voiceClipDisclosureOwner == owner else { return }
        voiceClipDisclosureOwner = nil
        isVoiceClipDisclosureAvailable = false
        activateVoiceClipDisclosure = nil
        clearVoiceClipDisclosureFocus()
    }

    /// Ordered list of visible, keyboard-focusable activity trace controls in
    /// the active transcript, kept live by `QuietInstrumentTranscriptView`
    /// (issue #242).
    private(set) var activityTraceControls: [ActivityTraceControlID] = []

    /// Activates (toggles) one activity trace control on Space / Return when
    /// `.activityTrace` owns keyboard focus (issue #242).
    private(set) var activateActivityTraceControl: ((ActivityTraceControlID) -> Void)? = nil

    /// Owner- and session-scoped trace focus state (issue #242).
    private(set) var activeTraceOwnerID: UUID? = nil
    private(set) var activeTraceSessionID: String? = nil
    private(set) var activeTraceFocus: ActivityTraceFocus? = nil

    /// The currently focused activity trace control, only while it belongs to
    /// the active transcript owner, active session, and visible control list.
    var focusedActivityTraceControl: ActivityTraceControlID? {
        guard let focus = activeTraceFocus,
              focus.ownerID == activeTraceOwnerID,
              focus.sessionID == activeTraceSessionID,
              activityTraceControls.contains(focus.control)
        else { return nil }
        return focus.control
    }

    /// Transfers keyboard focus to one visible activity trace control in the
    /// active transcript. Clears trace focus if the control is not registered.
    func focusActivityTrace(_ control: ActivityTraceControlID) {
        guard let ownerID = activeTraceOwnerID,
              let sessionID = activeTraceSessionID,
              activityTraceControls.contains(control)
        else {
            clearActivityTraceFocus()
            return
        }
        clearVoiceButtonFocus()
        activeTraceFocus = ActivityTraceFocus(
            ownerID: ownerID,
            sessionID: sessionID,
            control: control
        )
        appFocus = .activityTrace
    }

    /// Atomically clears activity trace focus and any `.activityTrace`
    /// `appFocus` ownership in one operation.
    func clearActivityTraceFocus() {
        activeTraceFocus = nil
        if appFocus == .activityTrace {
            appFocus = nil
        }
    }

    /// Atomically clears mic-button focus and any `.voiceButton` `appFocus`
    /// ownership in one operation.
    func clearVoiceButtonFocus() {
        isVoiceButtonFocused = false
        if appFocus == .voiceButton {
            appFocus = nil
        }
    }

    /// Registers the active transcript view's visible trace controls. Any
    /// owner change (root/child swap) or session switch clears old trace focus
    /// even when group/entry IDs coincide.
    func registerActivityTrace(
        ownerID: UUID,
        sessionID: String,
        controls: [ActivityTraceControlID],
        activate: @escaping (ActivityTraceControlID) -> Void
    ) {
        let ownerOrSessionChanged = activeTraceOwnerID != ownerID || activeTraceSessionID != sessionID
        activeTraceOwnerID = ownerID
        activeTraceSessionID = sessionID
        activityTraceControls = controls
        activateActivityTraceControl = activate
        if ownerOrSessionChanged {
            clearActivityTraceFocus()
        } else if let focus = activeTraceFocus, !controls.contains(focus.control) {
            clearActivityTraceFocus()
        }
    }

    /// Unregisters the transcript view only if it is still the active owner,
    /// so an outgoing view's `.onDisappear` never wipes an incoming view's
    /// `.onAppear` registration.
    func unregisterActivityTrace(ownerID: UUID) {
        guard activeTraceOwnerID == ownerID else { return }
        activeTraceOwnerID = nil
        activeTraceSessionID = nil
        activityTraceControls = []
        activateActivityTraceControl = nil
        clearActivityTraceFocus()
    }

    // MARK: - Bot links (issue #302)

    /// Ordered list of keyboard-focusable bot links in the active
    /// transcript, kept live by `QuietInstrumentTranscriptView`.
    private(set) var botLinks: [BotLinkFocusID] = []

    /// Owner- and session-scoped link focus state (issue #302).
    private(set) var activeBotLinkFocus: BotLinkFocus? = nil
    private(set) var botLinkOwnerID: UUID? = nil
    private(set) var botLinkSessionID: String? = nil

    /// The currently focused bot link, only while it belongs to the active
    /// transcript owner and session. List membership is deliberately NOT
    /// required: a focused link that disappeared (roster or transcript
    /// change) keeps owning Return as a no-op until the next Tab or
    /// Shift+Tab re-enters the cycle — the same rule as clip actions.
    var focusedBotLink: BotLinkFocusID? {
        guard let focus = activeBotLinkFocus,
              focus.ownerID == botLinkOwnerID,
              focus.sessionID == botLinkSessionID
        else { return nil }
        return focus.id
    }

    /// Transfers keyboard focus to one bot link in the active transcript.
    /// Clears link focus if no transcript view is registered.
    func focusBotLink(_ id: BotLinkFocusID) {
        guard let ownerID = botLinkOwnerID, let sessionID = botLinkSessionID else {
            clearBotLinkFocus()
            return
        }
        clearVoiceButtonFocus()
        activeBotLinkFocus = BotLinkFocus(ownerID: ownerID, sessionID: sessionID, id: id)
        appFocus = .botLink(id)
    }

    /// Atomically clears bot-link focus and any `.botLink` `appFocus`
    /// ownership in one operation.
    func clearBotLinkFocus() {
        activeBotLinkFocus = nil
        if case .botLink = appFocus {
            appFocus = nil
        }
    }

    /// Registers the active transcript view's ordered bot links. Any owner
    /// change (root/child swap) or session switch clears old link focus
    /// even when message IDs coincide. A link list change alone keeps the
    /// current focus (a stale link stays a swallowed no-op, issue #302).
    func registerBotLinks(ownerID: UUID, sessionID: String, links: [BotLinkFocusID]) {
        let ownerOrSessionChanged = botLinkOwnerID != ownerID || botLinkSessionID != sessionID
        botLinkOwnerID = ownerID
        botLinkSessionID = sessionID
        botLinks = links
        if ownerOrSessionChanged {
            clearBotLinkFocus()
        }
    }

    /// Unregisters the transcript view's links only if it is still the
    /// active owner, so an outgoing view's `.onDisappear` never wipes an
    /// incoming view's registration.
    func unregisterBotLinks(ownerID: UUID) {
        guard botLinkOwnerID == ownerID else { return }
        botLinkOwnerID = nil
        botLinkSessionID = nil
        botLinks = []
        clearBotLinkFocus()
    }
}
