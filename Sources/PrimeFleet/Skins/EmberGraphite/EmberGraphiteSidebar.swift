import AppKit
import FleetCore
import SwiftUI

/// The Ember & Graphite sidebar (issue #150): the design's 236 pt rail — the
/// segmented Bots / Sessions switcher with the "+" new-session button, the
/// Pinned / Recent sections with the ember status dots and relative-time
/// tails, the Cmd+1…9 shortcut badges, the Retired / Archived recovery
/// footer, and the inline error lines — all on the graphite side surface
/// with hairline chrome instead of the native sidebar material.
struct EmberGraphiteSidebar: View {
    let viewModel: FleetViewModel
    let newSessionFlow: NewSessionFlow
    /// App-lifetime Command-key tracker for the rows' Cmd+1…9 badges.
    let commandKeyMonitor: CommandKeyMonitor
    /// The window's shared keyboard-focus binding: the rail registers as
    /// `.sidebar`, so `Esc` in the composer hands focus back and the arrow
    /// keys navigate the rows.
    var sidebarFocus: FocusState<AppFocusTarget?>.Binding

    /// Whether the recovery footers are expanded; collapsed at rest.
    @State private var isRetiredExpanded = false
    @State private var isArchivedExpanded = false
    /// The pinned row a drag currently hovers (the reorder target).
    @State private var dragOverKey: String?

    private var viewModelEntries: [SidebarEntry] {
        viewModel.visibleEntries
    }

    var body: some View {
        VStack(spacing: 0) {
            topControls
            listArea
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(EmberGraphitePalette.sidebar)
        .overlay(alignment: .trailing) {
            EmberGraphiteRule()
        }
        .focused(sidebarFocus, equals: .sidebar)
        // With the rail focused, Left shows Bots and Right shows Sessions
        // (same contract as the shared sidebar); ↑/↓ move the row selection.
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
        .onKeyPress(.upArrow) { moveSelection(-1) }
        .onKeyPress(.downArrow) { moveSelection(1) }
        .confirmationDialog(
            "Retire \(viewModel.pendingRetireBot?.displayName ?? "")?",
            isPresented: retireDialogBinding,
            titleVisibility: .visible
        ) {
            Button("Retire", role: .destructive) {
                // Capture synchronously: the dialog's dismissal cancels
                // `pendingRetireBot` before a deferred Task would read it.
                let bot = viewModel.pendingRetireBot
                Task { await viewModel.confirmRetireBot(bot) }
            }
            Button("Cancel", role: .cancel) {
                viewModel.cancelRetireBot()
            }
        } message: {
            Text(
                "Stops any live worker, hides the bot from Bots, and keeps all files and history — 0 tokens."
            )
        }
    }

    private var retireDialogBinding: Binding<Bool> {
        Binding(
            get: { viewModel.pendingRetireBot != nil },
            set: { shown in
                if !shown { viewModel.cancelRetireBot() }
            }
        )
    }

    /// Moves the row selection by `delta` through the visible rows.
    private func moveSelection(_ delta: Int) -> KeyPress.Result {
        let entries = viewModelEntries
        guard !entries.isEmpty else { return .ignored }
        let currentIndex = entries.firstIndex(where: { $0.key == viewModel.selectedKey })
        let nextIndex: Int
        if let currentIndex {
            nextIndex = min(max(currentIndex + delta, 0), entries.count - 1)
        } else {
            nextIndex = delta > 0 ? 0 : entries.count - 1
        }
        viewModel.select(entries[nextIndex].key)
        return .handled
    }

    // MARK: - Top controls

    /// The segmented Bots / Sessions switcher and the "+" button.
    private var topControls: some View {
        HStack(spacing: 8) {
            SidebarVisibilityButton(viewModel: viewModel)
            segmentedSwitcher
            plusButton
        }
        .padding(.horizontal, 10)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    /// The design's segmented control: a mid-gray well with two flexing
    /// segments; the active one lifts onto the window surface.
    private var segmentedSwitcher: some View {
        HStack(spacing: 2) {
            segmentButton(.bots, title: "Bots")
            segmentButton(.sessions, title: "Sessions")
        }
        .frame(maxWidth: .infinity)
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8).fill(EmberGraphitePalette.segmentWell))
    }

    private func segmentButton(_ list: SidebarListKind, title: String) -> some View {
        let isActive = viewModel.visibleList == list
        return Button {
            viewModel.setVisibleList(list)
        } label: {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isActive ? EmberGraphitePalette.text : EmberGraphitePalette.dim)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(isActive ? EmberGraphitePalette.window : Color.clear)
                        .shadow(color: .black.opacity(0.18), radius: 1.5, y: 1)
                )
        }
        .buttonStyle(.plain)
        .help("Ctrl+Tab switches between Bots and Sessions")
    }

    /// The "+" new-session button: click creates right away in the home
    /// directory, Option-click opens the options sheet.
    private var plusButton: some View {
        Button {
            if isOptionClick {
                contextPresentOptions()
            } else {
                contextQuickCreate()
            }
        } label: {
            Text("+")
                .font(.system(size: 15))
                .foregroundStyle(EmberGraphitePalette.dim)
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(EmberGraphitePalette.hairlineStrong, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .help("New session (⌥-click for options)")
        .onHover { hovering in
            if hovering {
                NSCursor.pointingHand.push()
            } else {
                NSCursor.pop()
            }
        }
    }

    private func contextQuickCreate() {
        newSessionFlow.quickCreate(viewModel: viewModel)
    }

    private func contextPresentOptions() {
        newSessionFlow.present()
    }

    /// Whether the click that triggered the current button action had the
    /// Option key held: `NSApp.currentEvent` is the click during a button
    /// action; fall back to the live modifier state.
    private var isOptionClick: Bool {
        let flags = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        return flags.intersection(.deviceIndependentFlagsMask).contains(.option)
    }

    // MARK: - List

    @ViewBuilder
    private var listArea: some View {
        if viewModel.hasLoadedRoster
            && viewModel.pinnedEntries.isEmpty
            && viewModel.recentEntries.isEmpty
            && footerRows == 0
        {
            emptyState
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            TimelineView(.periodic(from: .now, by: 30)) { timeline in
                ScrollView {
                    VStack(alignment: .leading, spacing: 1) {
                        if !viewModel.pinnedEntries.isEmpty {
                            sectionHeader("Pinned", showsPin: true)
                            ForEach(viewModel.pinnedEntries, id: \.key) { entry in
                                row(entry, now: timeline.date)
                            }
                        }
                        if !viewModel.recentEntries.isEmpty {
                            sectionHeader("Recent", showsPin: false)
                            ForEach(viewModel.recentEntries, id: \.key) { entry in
                                row(entry, now: timeline.date)
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 2)
                    .padding(.bottom, 8)
                }
            }
        }
    }

    /// One section header: 10.5 pt bold uppercase tracked faint; the Pinned
    /// header carries the small ember pin.
    private func sectionHeader(_ title: String, showsPin: Bool) -> some View {
        HStack(spacing: 5) {
            if showsPin {
                Image(systemName: "pin.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(EmberGraphitePalette.accent)
            }
            HStack(spacing: 4) {
                Text(title.uppercased())
                    .font(.system(size: 10.5, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(EmberGraphitePalette.faint)
                if showsPin, viewModel.pinnedEntries.count >= 2 {
                    PinnedSortButton(ink: EmberGraphitePalette.faint, action: viewModel.sortPinnedByLastActivity)
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.top, 12)
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// One sidebar row: status dot, name, relative-time tail (or the working
    /// spinner), the unread / failure dots, the Cmd badge while Command is
    /// held, and the hover archive action. Pinned rows drag to reorder
    /// within the Pinned section (issue #159).
    private func row(_ entry: SidebarEntry, now: Date) -> some View {
        EmberGraphiteSidebarRow(
            entry: entry,
            isSelected: viewModel.selectedKey == entry.key,
            isPinned: viewModel.isPinned(entry.key),
            isWorking: viewModel.isWorking(entry),
            statusTint: viewModel.rowStatusTint(for: entry),
            isUnread: viewModel.isUnread(entry.key),
            hasSubagentFailure: viewModel.hasUnopenedSubagentFailure(entry.key),
            shortcutNumber: commandKeyMonitor.isCommandHeld
                ? viewModel.shortcutNumber(for: entry) : nil,
            now: now,
            onSelect: {
                viewModel.select(entry.key)
                sidebarFocus.wrappedValue = .sidebar
            },
            onPinToggle: {
                if viewModel.isPinned(entry.key) {
                    viewModel.unpin(entry.key)
                } else {
                    viewModel.pin(entry.key)
                }
            },
            onRetireOrArchive: {
                if entry.kind == .bots {
                    viewModel.requestRetireBot(entry.key)
                } else {
                    Task { await viewModel.archiveSession(entry.key) }
                }
            }
        )
        .modifier(EmberGraphitePinnedDragModifier(
            entryKey: entry.key,
            isPinned: viewModel.isPinned(entry.key),
            viewModel: viewModel,
            onDragOver: { over in
                dragOverKey = over ? entry.key : nil
            }
        ))
        .overlay(alignment: .top) {
            if dragOverKey == entry.key {
                Rectangle()
                    .fill(EmberGraphitePalette.accent)
                    .frame(height: 2)
                    .padding(.horizontal, 6)
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        let text = viewModel.visibleList == .bots
            ? "No active bots"
            : "No other sessions"
        let caption = viewModel.visibleList == .bots
            ? "Active entries from fleet.json appear here automatically."
            : "Root Prime Agent sessions that are not bots appear here."
        VStack(spacing: 6) {
            Text(text)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(EmberGraphitePalette.dim)
            Text(caption)
                .font(.system(size: 11))
                .foregroundStyle(EmberGraphitePalette.faint)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 20)
    }

    // MARK: - Footer

    /// Rows the visible list's recovery footer holds.
    private var footerRows: Int {
        viewModel.visibleList == .bots
            ? viewModel.retiredBots.count
            : viewModel.archivedSessions.count
    }

    @ViewBuilder
    private var footer: some View {
        VStack(spacing: 0) {
            if viewModel.visibleList == .bots, !viewModel.retiredBots.isEmpty {
                recoveryFooter(
                    title: "Retired (\(viewModel.retiredBots.count))",
                    isExpanded: $isRetiredExpanded
                ) {
                    ForEach(viewModel.retiredBots, id: \.name) { bot in
                        recoveryRow(name: bot.name, actionTitle: "Reinstate") {
                            Task { await viewModel.reinstateBot(bot.name) }
                        }
                    }
                }
            }
            if viewModel.visibleList == .sessions, !viewModel.archivedSessions.isEmpty {
                recoveryFooter(
                    title: "Archived (\(viewModel.archivedSessions.count))",
                    isExpanded: $isArchivedExpanded
                ) {
                    ForEach(viewModel.archivedSessions, id: \.key) { entry in
                        recoveryRow(name: entry.displayName, actionTitle: "Restore") {
                            viewModel.restoreArchivedSession(entry.key)
                        }
                    }
                }
            }
            if let lifecycleError = viewModel.lifecycleError {
                errorLine(text: lifecycleError) {
                    viewModel.dismissLifecycleError()
                }
            }
            if let failure = viewModel.rosterFailure {
                errorLine(text: failureTitle(failure), showRetry: true) {
                    Task { await viewModel.refreshNow() }
                }
            }
        }
        .overlay(alignment: .top) {
            if footerHasContent {
                EmberGraphiteRule()
            }
        }
    }

    /// Whether any footer content renders (its top rule follows).
    private var footerHasContent: Bool {
        (viewModel.visibleList == .bots && !viewModel.retiredBots.isEmpty)
            || (viewModel.visibleList == .sessions && !viewModel.archivedSessions.isEmpty)
            || viewModel.lifecycleError != nil
            || viewModel.rosterFailure != nil
    }

    private func failureTitle(_ failure: RosterFailure) -> String {
        switch failure {
        case .daemonUnreachable: return "daemon unreachable"
        case .fleetFileUnreadable: return "fleet.json unreadable"
        case .cliNotFound: return "prime-agent CLI not found — set PRIME_FLEET_CLI"
        }
    }

    /// One collapsed recovery footer: the disclosure line and, once opened,
    /// its rows with the ember-bordered Reinstate / Restore action.
    @ViewBuilder
    private func recoveryFooter<Rows: View>(
        title: String,
        isExpanded: Binding<Bool>,
        @ViewBuilder rows: () -> Rows
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) {
                    isExpanded.wrappedValue.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8))
                        .foregroundStyle(EmberGraphitePalette.faint)
                        .rotationEffect(.degrees(isExpanded.wrappedValue ? 90 : 0))
                    Text(title)
                        .font(.system(size: 11.5))
                        .foregroundStyle(EmberGraphitePalette.faint)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if isExpanded.wrappedValue {
                VStack(alignment: .leading, spacing: 0) {
                    rows()
                }
                .padding(.leading, 10)
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .padding(.bottom, 2)
    }

    /// One recovery row: an offline dot, the dim name, the small action pill.
    private func recoveryRow(name: String, actionTitle: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            EmberGraphiteStatusDot(isOnline: false)
            Text(name)
                .font(.system(size: 12))
                .foregroundStyle(EmberGraphitePalette.dim)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Button(action: action) {
                Text(actionTitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(EmberGraphitePalette.accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(EmberGraphitePalette.accent.opacity(0.4), lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 3)
    }

    /// One inline error line at the rail's bottom (lifecycle error or roster
    /// failure), with its Dismiss / Retry action.
    private func errorLine(text: String, showRetry: Bool = false, action: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
                .foregroundStyle(EmberGraphitePalette.accent)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(EmberGraphitePalette.dim)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button(showRetry ? "Retry" : "Dismiss") {
                action()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11))
            .foregroundStyle(EmberGraphitePalette.accent)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }
}

/// Drag-to-reorder wiring for the pinned rows (issue #159), the same
/// contract as the Atmospheric Precision sidebar: pinned rows are
/// draggable and accept drops from other pinned rows, forwarding the
/// reorder to the shared `movePinned` action. Recent rows never enter a
/// drag session.
private struct EmberGraphitePinnedDragModifier: ViewModifier {
    let entryKey: String
    let isPinned: Bool
    let viewModel: FleetViewModel
    let onDragOver: (Bool) -> Void

    func body(content: Content) -> some View {
        if isPinned {
            content
                .draggable(entryKey)
                .dropDestination(for: String.self) { keys, _ in
                    onDragOver(false)
                    guard let dragged = keys.first,
                        dragged != entryKey,
                        let from = viewModel.pinnedEntries.firstIndex(where: { $0.key == dragged }),
                        let to = viewModel.pinnedEntries.firstIndex(where: { $0.key == entryKey })
                    else { return false }
                    let destination = from < to ? to + 1 : to
                    viewModel.movePinned(fromOffsets: IndexSet(integer: from), toOffset: destination)
                    return true
                } isTargeted: { over in
                    onDragOver(over)
                }
        } else {
            content
        }
    }
}

/// One row of the Ember & Graphite sidebar: the graphite pill that hovers,
/// the ember selection wash, and the pinned rows' resting ember tint.
private struct EmberGraphiteSidebarRow: View {
    let entry: SidebarEntry
    let isSelected: Bool
    let isPinned: Bool
    let isWorking: Bool
    let statusTint: SidebarRowStatusTint
    let isUnread: Bool
    let hasSubagentFailure: Bool
    /// The Cmd+1…9 shortcut number while Command is held, else nil.
    let shortcutNumber: Int?
    let now: Date
    let onSelect: () -> Void
    let onPinToggle: () -> Void
    let onRetireOrArchive: () -> Void

    @State private var isHovered = false

    /// The Cmd badge replaces the tail and the dots while Command is held.
    private var showsCommandBadge: Bool { shortcutNumber != nil }

    private func rowInk(_ idleInk: Color) -> Color {
        statusTint == .idle ? idleInk : EmberGraphitePalette.text
    }

    private var rowBackground: Color {
        if isSelected { return EmberGraphitePalette.selection }
        if isPinned { return isHovered ? EmberGraphitePalette.pinnedHoverWash : EmberGraphitePalette.pinnedWash }
        if isHovered { return EmberGraphitePalette.hairline }
        return .clear
    }

    var body: some View {
        HStack(spacing: 7) {
            EmberGraphiteStatusDot(isOnline: entry.isOnline)

            Text(entry.displayName)
                .font(.system(size: 12.5))
                .foregroundStyle(
                    entry.isDisplayNameDerived ? rowInk(EmberGraphitePalette.dim) : EmberGraphitePalette.text
                )
                .italic(entry.isDisplayNameDerived)
                .lineLimit(1)
                .truncationMode(.tail)
                .sidebarBotLabels(
                    for: entry,
                    cornerRadius: 2,
                    borderless: true,
                    selectionStyle: isSelected ? .wash : .normal
                )

            Spacer(minLength: 4)

            if showsCommandBadge {
                Text("⌘\(shortcutNumber!)")
                    .font(EmberGraphitePalette.mono(10))
                    .foregroundStyle(rowInk(EmberGraphitePalette.dim))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 0.5)
                    .background(
                        RoundedRectangle(cornerRadius: 5)
                            .fill(EmberGraphitePalette.hairline)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(EmberGraphitePalette.hairlineStrong, lineWidth: 1)
                    )
                    .fixedSize()
                    .layoutPriority(3)
            } else {
                if isWorking {
                    EmberGraphiteSpinner()
                        .layoutPriority(3)
                } else if let lastActivity = entry.lastActivityAt {
                    Text(RelativeTime.format(lastActivity, relativeTo: now))
                        .font(EmberGraphitePalette.mono(10.5))
                        .foregroundStyle(rowInk(EmberGraphitePalette.faint))
                        .fixedSize()
                        .layoutPriority(3)
                }
                if hasSubagentFailure {
                    Circle()
                        .fill(EmberGraphitePalette.red)
                        .frame(width: 7, height: 7)
                        .shadow(color: EmberGraphitePalette.red.opacity(0.55), radius: 3)
                        .accessibilityLabel("A subagent failed")
                        .help("A subagent of this session failed — open the subagent panel (Cmd+Option+I)")
                }
                if isUnread {
                    Circle()
                        .fill(EmberGraphitePalette.blue)
                        .frame(width: 7, height: 7)
                        .accessibilityLabel("Unread")
                }
            }

            if isHovered || isSelected {
                Button(action: onRetireOrArchive) {
                    Image(systemName: "archivebox")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(rowInk(EmberGraphitePalette.faint))
                        .frame(width: 18, height: 18)
                        .background(
                            RoundedRectangle(cornerRadius: 5)
                                .fill(isHovered ? EmberGraphitePalette.hairline : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .help(entry.kind == .bots ? "Retire bot" : "Archive session")
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background {
            SidebarRowTintBackground(
                cornerRadius: 7,
                status: statusTint,
                isSelected: isSelected,
                isHovered: isHovered,
                restingFill: rowBackground,
                tintedGround: isPinned && !isSelected ? EmberGraphitePalette.pinnedWash : .clear,
                runningTint: EmberGraphitePalette.rowRunningTint,
                attentionTint: EmberGraphitePalette.rowAttentionTint,
                selectionOutline: EmberGraphitePalette.accent.opacity(0.45)
            )
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .contextMenu {
            if isPinned {
                Button("Unpin", action: onPinToggle)
            } else {
                Button("Pin", action: onPinToggle)
            }
            if entry.kind == .bots {
                Button("Retire Bot…", action: onRetireOrArchive)
            } else {
                Button("Archive Session", action: onRetireOrArchive)
            }
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .help(entry.kind == .bots ? "FleetOS bot · \(sidebarBotLabelHelp(for: entry))" : entry.displayName)
    }
}
