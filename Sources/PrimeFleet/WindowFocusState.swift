import FleetCore
import Foundation
import Observation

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

    /// The window's current `@FocusState` target, mirrored here by the
    /// window shell on every change (issue #131): the Tab-cycle key monitor
    /// reads this live instance — a captured `FocusState.Binding` reads
    /// back stale or `nil` inside the `NSEvent` monitor (the issue #123
    /// lesson), so the monitor now reads zero captured bindings.
    var appFocus: AppFocusTarget? = nil

    /// Currently focused activity trace control in the active transcript when
    /// `.activityTrace` owns keyboard focus (issue #242).
    var focusedActivityTraceControl: ActivityTraceControlID? = nil

    /// Ordered list of visible, keyboard-focusable activity trace controls in
    /// the active transcript, kept live by `QuietInstrumentTranscriptView`
    /// (issue #242).
    var activityTraceControls: [ActivityTraceControlID] = []

    /// Activates (toggles) one activity trace control on Space / Return when
    /// `.activityTrace` owns keyboard focus (issue #242).
    var activateActivityTraceControl: ((ActivityTraceControlID) -> Void)? = nil

    /// Identifies the transcript view that currently owns the activity trace
    /// registration so an outgoing view's `.onDisappear` never wipes an
    /// incoming root/child view's `.onAppear` registration (issue #242).
    private var activeTraceOwnerID: UUID? = nil

    func registerActivityTrace(
        ownerID: UUID,
        controls: [ActivityTraceControlID],
        activate: @escaping (ActivityTraceControlID) -> Void
    ) {
        activeTraceOwnerID = ownerID
        activityTraceControls = controls
        activateActivityTraceControl = activate
        if let active = focusedActivityTraceControl, !controls.contains(active) {
            focusedActivityTraceControl = nil
            if appFocus == .activityTrace {
                appFocus = nil
            }
        }
    }

    func unregisterActivityTrace(ownerID: UUID) {
        guard activeTraceOwnerID == ownerID else { return }
        activeTraceOwnerID = nil
        activityTraceControls = []
        focusedActivityTraceControl = nil
        activateActivityTraceControl = nil
        if appFocus == .activityTrace {
            appFocus = nil
        }
    }
}
