import AppKit
import FleetCore
import SwiftUI

/// Left sidebar: the Bots / Sessions segmented control (issue #24), then the
/// visible list's Pinned (user-ordered via drag) and Recent (automatically
/// ordered) sections, plus daemon error status at the bottom (product.md P2–P4).
struct SidebarView: View {
    let viewModel: FleetViewModel
    let newSessionFlow: NewSessionFlow
    /// App-lifetime Command-key tracker (owned by `AppRuntime`); a `@State`
    /// initializer here would install and remove a monitor on every view
    /// init (#62).
    let commandKeyMonitor: CommandKeyMonitor
    @Environment(\.colorScheme) private var colorScheme

    private var listBinding: Binding<SidebarListKind> {
        Binding(
            get: { viewModel.visibleList },
            set: { viewModel.setVisibleList($0) }
        )
    }

    private var selectionBinding: Binding<String?> {
        Binding(
            get: { viewModel.selectedKey },
            set: { newValue in
                if newValue != viewModel.selectedKey {
                    viewModel.select(newValue)
                }
            }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("Sidebar list", selection: listBinding) {
                    Text("Bots").tag(SidebarListKind.bots)
                    Text("Sessions").tag(SidebarListKind.sessions)
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
                .labelsHidden()
                .help("Ctrl+Tab switches between Bots and Sessions")

                // Issue #49: a plain click creates right away in the home
                // directory; Option-click keeps the sheet (issue #27). Only
                // offered where the result is shown.
                if viewModel.visibleList == .sessions {
                    Button {
                        if isOptionClick {
                            newSessionFlow.present()
                        } else {
                            newSessionFlow.quickCreate(viewModel: viewModel)
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help("New session (⌥-click for options)")
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 6)

            Group {
                if viewModel.hasLoadedRoster
                    && viewModel.pinnedEntries.isEmpty
                    && viewModel.recentEntries.isEmpty
                {
                    emptyState
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        List(selection: selectionBinding) {
                            if !viewModel.pinnedEntries.isEmpty {
                                Section("Pinned") {
                                    ForEach(viewModel.pinnedEntries, id: \.key) { entry in
                                        SidebarRowView(
                                            entry: entry,
                                            isWorking: viewModel.isWorking(entry),
                                            isUnread: viewModel.isUnread(entry.key),
                                            hasSubagentFailure: viewModel.hasUnopenedSubagentFailure(entry.key),
                                            now: context.date,
                                            shortcutNumber: commandKeyMonitor.isCommandHeld
                                                ? viewModel.shortcutNumber(for: entry) : nil,
                                            isWaking: viewModel.isWaking(entry.key),
                                            wakeError: viewModel.wakeError(for: entry.key),
                                            isSelected: viewModel.selectedKey == entry.key,
                                            onWake: {
                                                Task { await viewModel.wake(entry.key) }
                                            },
                                            onDismissWakeError: {
                                                viewModel.clearWakeError(for: entry.key)
                                            }
                                        )
                                        .tag(entry.key)
                                        .listRowBackground(
                                            pinnedRowBackground(isSelected: viewModel.selectedKey == entry.key)
                                        )
                                        .contextMenu {
                                            Button("Unpin") {
                                                viewModel.unpin(entry.key)
                                            }
                                            wakeMenuItem(for: entry, viewModel: viewModel)
                                        }
                                    }
                                    .onMove { source, destination in
                                        viewModel.movePinned(fromOffsets: source, toOffset: destination)
                                    }
                                }
                            }

                            if !viewModel.recentEntries.isEmpty {
                                Section("Recent") {
                                    ForEach(viewModel.recentEntries, id: \.key) { entry in
                                        SidebarRowView(
                                            entry: entry,
                                            isWorking: viewModel.isWorking(entry),
                                            isUnread: viewModel.isUnread(entry.key),
                                            hasSubagentFailure: viewModel.hasUnopenedSubagentFailure(entry.key),
                                            now: context.date,
                                            shortcutNumber: commandKeyMonitor.isCommandHeld
                                                ? viewModel.shortcutNumber(for: entry) : nil,
                                            isWaking: viewModel.isWaking(entry.key),
                                            wakeError: viewModel.wakeError(for: entry.key),
                                            isSelected: viewModel.selectedKey == entry.key,
                                            onWake: {
                                                Task { await viewModel.wake(entry.key) }
                                            },
                                            onDismissWakeError: {
                                                viewModel.clearWakeError(for: entry.key)
                                            }
                                        )
                                        .tag(entry.key)
                                        .contextMenu {
                                            Button("Pin") {
                                                viewModel.pin(entry.key)
                                            }
                                            wakeMenuItem(for: entry, viewModel: viewModel)
                                        }
                                    }
                                }
                            }
                        }
                        .listStyle(.sidebar)
                    }
                }
            }
            // Issue #26: with the sidebar (its list, the picker, or the empty
            // state) focused, Left shows Bots and Right shows Sessions; the
            // composer never sees these, so its caret keys are untouched.
            // Up/Down row selection is not intercepted. Attached to the whole
            // sidebar so the empty state is covered too, and `.ignored` when
            // the target list is already visible, so future sections (for
            // example expandable ones) can claim the key (#62).
            .onKeyPress(.leftArrow) {
                guard viewModel.visibleList != .bots else { return .ignored }
                viewModel.setVisibleList(.bots)
                return .handled
            }
            .onKeyPress(.rightArrow) {
                guard viewModel.visibleList != .sessions else { return .ignored }
                viewModel.setVisibleList(.sessions)
                return .handled
            }

            if let failure = viewModel.rosterFailure {
                Divider()
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                    Text(failureBannerTitle(failure))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button("Retry") {
                        Task { await viewModel.refreshNow() }
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .help(failure.description)
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        switch viewModel.visibleList {
        case .bots:
            ContentUnavailableView(
                "No active bots",
                systemImage: "tray",
                description: Text("Active entries from fleet.json appear here automatically.")
            )
        case .sessions:
            ContentUnavailableView(
                "No other sessions",
                systemImage: "tray",
                description: Text("Root Prime Agent sessions that are not bots appear here.")
            )
        }
    }

    /// Whether the click that triggered the current button action had the
    /// Option key held (issue #49). `NSApp.currentEvent` is the click during a
    /// button action; fall back to the live modifier state. Any other
    /// modifiers held alongside Option still count as an Option click.
    private var isOptionClick: Bool {
        let flags = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        return flags.intersection(.deviceIndependentFlagsMask).contains(.option)
    }

    private var pinnedRowTint: Color {
        Color.blue.opacity(colorScheme == .dark ? 0.18 : 0.12)
    }

    /// The pinned tint pill's horizontal inset, mirroring the native sidebar
    /// selection pill so an unpinned row's tint aligns with where the
    /// selection highlight sits. macOS exposes no API for that inset; this
    /// documents the one magic number instead of hiding it in the modifier
    /// chain (#62).
    private static let selectionPillInset: CGFloat = 10

    private func pinnedRowBackground(isSelected: Bool) -> some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(isSelected ? Color.clear : pinnedRowTint)
            .padding(.horizontal, Self.selectionPillInset)
            .padding(.vertical, 1)
    }

    private func failureBannerTitle(_ failure: RosterFailure) -> String {
        switch failure {
        case .daemonUnreachable: return "daemon unreachable"
        case .fleetFileUnreadable: return "fleet.json unreadable"
        case .cliNotFound: return "prime-agent CLI not found — set PRIME_FLEET_CLI"
        }
    }

    /// The "Wake" context-menu item of an offline row (issue #48); online rows
    /// show no wake action.
    @ViewBuilder
    private func wakeMenuItem(for entry: SidebarEntry, viewModel: FleetViewModel) -> some View {
        if !entry.isOnline {
            Button("Wake") {
                Task { await viewModel.wake(entry.key) }
            }
            .disabled(viewModel.isWaking(entry.key))
        }
    }
}

private struct SidebarRowView: View {
    let entry: SidebarEntry
    let isWorking: Bool
    let isUnread: Bool
    /// A failed subagent descendant the user has not seen yet (issue #50).
    let hasSubagentFailure: Bool
    let now: Date
    /// The Cmd+1…9 shortcut number to badge the row with while Command is held,
    /// or `nil` (not held, or beyond the ninth visible row) (P4).
    let shortcutNumber: Int?
    /// True while this row's worker is being started through the daemon: the
    /// wake button becomes a spinner and a second wake is ignored (#48).
    let isWaking: Bool
    /// Error of this row's last failed wake; shown as a dismissible inline
    /// icon with the error as its tooltip (#48).
    let wakeError: String?
    /// Whether this row is the visible list's selection: offline rows show the
    /// wake button on hover and while selected (#48).
    let isSelected: Bool
    /// Wake this row's session through the daemon (the wake button and the
    /// double-click, #48/#75).
    let onWake: () -> Void
    /// Dismiss this row's wake error (#48).
    let onDismissWakeError: () -> Void

    @State private var isHovering = false

    var body: some View {
        // The row is ONE interactive surface. Its decorative content —
        // status dot, name, times, badges — is not hit-testable, so a click
        // anywhere except the wake button falls through the SwiftUI cell to
        // the row's background interposer below (#75): double-clicking the
        // name or the dot wakes the row like the ⏻ button does, while
        // single clicks, selection and drags still reach the List unchanged
        // through the interposer's forwarding.
        HStack(spacing: 8) {
            StatusDotView(isOnline: entry.isOnline)
                .allowsHitTesting(false)

            Text(entry.displayName)
                .lineLimit(1)
                .truncationMode(.tail)
                .italic(entry.isDisplayNameDerived)
                .fontWeight(isUnread ? .semibold : .regular)
                .allowsHitTesting(false)

            Spacer(minLength: 4)

            if isWorking {
                HStack(spacing: 4) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("working")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .allowsHitTesting(false)
            } else if let lastActivity = entry.lastActivityAt {
                Text(RelativeTime.format(lastActivity, relativeTo: now))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .allowsHitTesting(false)
            }

            // The red subagent-failure dot (issue #50): cleared when the
            // subagent panel is opened for this row. Not hit-testable (see
            // above); its tooltip lives on the row's interposer.
            if hasSubagentFailure {
                Circle()
                    .fill(Color.red)
                    .frame(width: 7, height: 7)
                    .accessibilityLabel("A subagent failed")
                    .allowsHitTesting(false)
            }

            if isUnread {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 7, height: 7)
                    .accessibilityLabel("Unread")
                    .allowsHitTesting(false)
            }

            if let shortcutNumber {
                Text("\(shortcutNumber)")
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        Capsule().fill(Color.secondary.opacity(0.18))
                    )
                    .accessibilityLabel("Shortcut Command \(shortcutNumber)")
                    .allowsHitTesting(false)
            }

            // Offline rows only: wake the session without sending anything
            // (#48). The one part of the row that keeps its own hit area:
            // its single click must keep waking without the double-click
            // detour.
            if !entry.isOnline {
                wakeControl
            }
        }
        .padding(.vertical, 2)
        .opacity(entry.isOnline ? 1.0 : 0.5)
        // The row's hover gesture stays — removing it would stop the hover
        // state over the row, and (an undocumented interaction found by the
        // issue #75 probe) the SwiftUI cell then stops hit-testing the wake
        // button too: with no hover gesture on the row, every click on the
        // trailing ⏻ falls to the background interposer and a single click
        // never wakes. Keep this modifier exactly here.
        .onHover { isHovering = $0 }
        // Issue #75: the interposer behind the row content. Double-clicking
        // the row wakes an offline bot or session through the daemon — the
        // same action as the ⏻ button, without aiming at the small trailing
        // control. A SwiftUI gesture cannot see the clicks here (the
        // AppKit-backed List runs its own mouse handling for selection and
        // swallows the events before SwiftUI's gesture recognizers), so a
        // local interposer view checks the NSEvent's clickCount instead. It
        // never swallows: every click is forwarded unchanged, so
        // single-click selection stays immediate, and keyboard selection,
        // the context menu and drag-reorder keep working. A live row ignores
        // the double-click (it is already running; the selection from the
        // first click is all the user gets). It also carries the failure
        // dot's tooltip (NSView.toolTip): the dot itself is not hit-testable
        // anymore, so its SwiftUI .help could not be relied on. The optional
        // tooltip covers the whole row surface.
        .background(
            DoubleClickCatcher(
                onDoubleClick: {
                    guard !entry.isOnline else { return }
                    onWake()
                },
                toolTip: hasSubagentFailure
                    ? "A subagent of this session failed — open the subagent panel (Cmd+Option+I)"
                    : nil
            )
        )
    }

    /// The trailing wake control of an offline row (#48): a spinner while
    /// waking, a dismissible error icon after a failed wake, otherwise a small
    /// power button — the error icon and the button are visible on hover and
    /// while the row is selected, so a quiet row stays quiet (#62).
    @ViewBuilder
    private var wakeControl: some View {
        if isWaking {
            ProgressView()
                .controlSize(.mini)
                .help("Waking…")
                .accessibilityLabel("Waking")
        } else if let wakeError, isHovering || isSelected {
            Button {
                onDismissWakeError()
            } label: {
                Image(systemName: "exclamationmark.triangle")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .foregroundStyle(.orange)
            .help("Wake failed: \(wakeError) (click to dismiss)")
            .accessibilityLabel("Wake failed")
        } else if isHovering || isSelected {
            Button {
                onWake()
            } label: {
                Image(systemName: "power")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .foregroundStyle(.secondary)
            .help("Wake this session through the daemon")
            .accessibilityLabel("Wake")
        }
    }
}

struct StatusDotView: View {
    let isOnline: Bool

    var body: some View {
        if isOnline {
            Circle()
                .fill(Color.green)
                .frame(width: 8, height: 8)
                .accessibilityLabel("Online")
        } else {
            Circle()
                .stroke(Color.secondary, lineWidth: 1.5)
                .frame(width: 8, height: 8)
                .accessibilityLabel("Offline")
        }
    }
}

/// A background interposer that reports double-clicks on its row to
/// `onDoubleClick` (issue #75). Only `mouseDown` is overridden, and only to
/// count clicks; every event is forwarded unchanged (`super` passes it along
/// the responder chain to the List), so the row's normal behavior —
/// selection, drag, hover — is untouched. Because the row's decorative
/// SwiftUI content is not hit-testable (see `SidebarRowView.body`), clicks
/// that miss the wake button land here. The optional tooltip replaces the
/// failure dot's `.help` (the dot is not hit-testable either, so its
/// SwiftUI tooltip could not be relied on). No global monitors, no AX, no
/// permission prompts.
private struct DoubleClickCatcher: NSViewRepresentable {
    let onDoubleClick: () -> Void
    /// Row-level tooltip text, or `nil` for none.
    let toolTip: String?

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.onDoubleClick = onDoubleClick
        view.toolTipText = toolTip
        return view
    }

    func updateNSView(_ view: CatcherView, context: Context) {
        view.onDoubleClick = onDoubleClick
        view.toolTipText = toolTip
    }

    final class CatcherView: NSView {
        var onDoubleClick: (() -> Void)?
        var toolTipText: String? {
            didSet {
                if toolTip != toolTipText { toolTip = toolTipText }
            }
        }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount >= 2 {
                onDoubleClick?()
            }
            super.mouseDown(with: event)
        }
    }
}
