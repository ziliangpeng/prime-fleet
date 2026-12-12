import AppKit
import FleetCore
import SwiftUI

/// The Atmospheric Precision sidebar (issue #148): the bespoke frosted
/// column — a custom two-cell segmented switcher and a square "+" beside
/// it, the Pinned rail as one soft indigo-tinted card above the Recent
/// list, the 5-second archive Undo banner, and the Retired / Archived
/// recovery footer — replacing the Classic `List` with hand-drawn rows so
/// every hover wash, selection tint and hairline matches the studio design.
/// Keyboard focus follows the window's Tab cycle through the shared
/// `sidebarFocus` binding; ↑/↓ move the selection, ←/→ switch lists.
struct AtmosphericPrecisionSidebar: View {
    let context: SkinRootContext
    @Environment(\.fleetSkin) private var skin

    private var viewModel: FleetViewModel { context.viewModel }

    /// Whether the Retired / Archived footers are expanded; collapsed at
    /// rest, per app run (mirrors the Classic sidebar's behavior).
    @State private var isRecoveryExpanded = false
    /// The pinned row a drag currently hovers (the reorder target).
    @State private var dragOverKey: String?

    private var visibleFooterRows: Int {
        viewModel.visibleList == .bots
            ? viewModel.retiredBots.count
            : viewModel.archivedSessions.count
    }

    private var isSidebarFocused: Bool {
        context.focusState.appFocus == .sidebar
    }

    var body: some View {
        VStack(spacing: 0) {
            topControls
            listBody
            if let banner = viewModel.undoBanner {
                AtmosphericPrecisionUndoBanner(banner: banner) {
                    viewModel.undoArchiveSession()
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
            }
            if let lifecycleError = viewModel.lifecycleError {
                AtmosphericPrecisionSidebarErrorLine(
                    systemImage: "exclamationmark.triangle.fill",
                    tint: skin.statusWarning,
                    text: lifecycleError,
                    actionTitle: "Dismiss",
                    action: viewModel.dismissLifecycleError
                )
            }
            if let failure = viewModel.rosterFailure {
                AtmosphericPrecisionSidebarErrorLine(
                    systemImage: "exclamationmark.triangle.fill",
                    tint: skin.statusWarning,
                    text: failureTitle(failure),
                    actionTitle: "Retry",
                    action: { Task { await viewModel.refreshNow() } }
                )
                .help(failure.description)
            }
            recoveryFooter
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(AtmosphericPrecisionPalette.sidebarBackground)
        .overlay(alignment: .trailing) {
            // The keyboard-focus accent bar (the design's focused-sidebar
            // chrome): a 2 pt cobalt inset on the column's edge while the
            // sidebar owns the Tab cycle.
            if isSidebarFocused {
                Rectangle()
                    .fill(skin.accent)
                    .frame(width: 2)
            }
        }
        .focusable(true)
        .focusEffectDisabled()
        .focused(context.sidebarFocus, equals: .sidebar)
        .onKeyPress(.downArrow) { moveSelection(+1) }
        .onKeyPress(.upArrow) { moveSelection(-1) }
        .onKeyPress(.rightArrow) {
            guard viewModel.visibleList != .sessions else { return .ignored }
            viewModel.setVisibleList(.sessions)
            return .handled
        }
        .onKeyPress(.leftArrow) {
            guard viewModel.visibleList != .bots else { return .ignored }
            viewModel.setVisibleList(.bots)
            return .handled
        }
        .confirmationDialog(
            retireDialogTitle,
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
            Text("Stops any live worker, hides the bot from Bots, and keeps all files and history — 0 tokens.")
        }
    }

    // MARK: - Top controls

    /// The Bots / Sessions segmented switcher and the "+" New Session
    /// button: two equal cells in a slate track, and a bordered square
    /// button that fills cobalt on hover.
    private var topControls: some View {
        HStack(spacing: 6) {
            SidebarVisibilityButton(viewModel: viewModel)
            HStack(spacing: 2) {
                segmentButton(
                    .bots,
                    label: "Bots",
                    count: viewModel.visibleList == .bots ? visibleRowCount : nil
                )
                segmentButton(
                    .sessions,
                    label: "Sessions",
                    count: viewModel.visibleList == .sessions ? visibleRowCount : nil
                )
            }
            .padding(2)
            .background(
                AtmosphericPrecisionPalette.segmentTrack,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )

            newSessionButton
        }
        .padding(.horizontal, 10)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    private var visibleRowCount: Int {
        viewModel.pinnedEntries.count + viewModel.recentEntries.count
    }

    private func segmentButton(_ list: SidebarListKind, label: String, count: Int?) -> some View {
        let isActive = viewModel.visibleList == list
        return Button {
            viewModel.setVisibleList(list)
        } label: {
            HStack(spacing: 5) {
                Text(label)
                    .font(.system(size: 12, weight: .medium))
                if let count {
                    Text("\(count)")
                        .font(.system(size: 10.5))
                        .monospacedDigit()
                        .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .padding(.horizontal, 8)
            .background {
                if isActive {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(AtmosphericPrecisionPalette.surfaceElevated)
                        .shadow(color: .black.opacity(0.10), radius: 1.5, y: 1)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(AtmosphericPrecisionPalette.hairline, lineWidth: 0.5)
                        )
                }
            }
            .foregroundStyle(
                isActive
                    ? AtmosphericPrecisionPalette.textPrimary
                    : AtmosphericPrecisionPalette.textSecondary
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Ctrl+Tab switches between Bots and Sessions")
    }

    private var newSessionButton: some View {
        Button {
            if isOptionClick {
                context.presentNewSessionOptions()
            } else {
                context.startNewSession()
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 13, weight: .medium))
                .frame(width: 28, height: 28)
                .modifier(AtmosphericPrecisionHoverFill(
                    fill: skin.accent,
                    resting: AtmosphericPrecisionPalette.textPrimary,
                    hovered: .white,
                    cornerRadius: 7
                ))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(AtmosphericPrecisionPalette.hairlineStrong, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("New session (⌥-click for options)")
    }

    /// Whether the click that triggered the current button action had the
    /// Option key held (issue #49): reads the live event's modifiers.
    private var isOptionClick: Bool {
        let flags = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        return flags.intersection(.deviceIndependentFlagsMask).contains(.option)
    }

    // MARK: - List body

    @ViewBuilder
    private var listBody: some View {
        if viewModel.hasLoadedRoster
            && viewModel.pinnedEntries.isEmpty
            && viewModel.recentEntries.isEmpty
            && visibleFooterRows == 0
        {
            Group {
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
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            TimelineView(.periodic(from: .now, by: 30)) { timeline in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if !viewModel.pinnedEntries.isEmpty {
                            pinnedCard(now: timeline.date)
                        }
                        if !viewModel.recentEntries.isEmpty {
                            recentSection(now: timeline.date)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 4)
                    .padding(.bottom, 12)
                }
            }
        }
    }

    /// The Pinned rail: one soft indigo-tinted card with a "drag" hint, its
    /// rows reorderable by drag.
    private func pinnedCard(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            sectionLabel(title: "Pinned", tint: skin.accent, trailing: "drag", isPinned: true)
            ForEach(viewModel.pinnedEntries, id: \.key) { entry in
                row(entry, isPinned: true, now: now)
            }
        }
        .padding(.horizontal, 5)
        .padding(.top, 6)
        .padding(.bottom, 5)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(AtmosphericPrecisionPalette.pinnedCardFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(AtmosphericPrecisionPalette.pinnedCardBorder, lineWidth: 1)
        )
    }

    private func recentSection(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            sectionLabel(
                title: "Recent",
                tint: AtmosphericPrecisionPalette.textTertiary,
                trailing: nil
            )
            ForEach(viewModel.recentEntries, id: \.key) { entry in
                row(entry, isPinned: false, now: now)
            }
        }
    }

    private func sectionLabel(title: String, tint: Color, trailing: String?, isPinned: Bool = false) -> some View {
        HStack {
            HStack(spacing: 4) {
                Text(title.uppercased())
                    .font(.system(size: 10.5, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(tint)
                if isPinned, viewModel.pinnedEntries.count >= 2 {
                    PinnedSortButton(ink: tint, action: viewModel.sortPinnedByLastActivity)
                }
            }
            Spacer(minLength: 4)
            if let trailing {
                Text(trailing)
                    .font(.system(size: 10))
                    .foregroundStyle(tint.opacity(0.75))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
    }

    /// One row of the sidebar, wired to the shared view model.
    private func row(_ entry: SidebarEntry, isPinned: Bool, now: Date) -> some View {
        AtmosphericPrecisionSidebarRow(
            entry: entry,
            isSelected: viewModel.selectedKey == entry.key,
            isWorking: viewModel.isWorking(entry),
            statusTint: viewModel.rowStatusTint(for: entry),
            isUnread: viewModel.isUnread(entry.key),
            hasSubagentFailure: viewModel.hasUnopenedSubagentFailure(entry.key),
            shortcutNumber: context.commandKeyMonitor.isCommandHeld
                ? viewModel.shortcutNumber(for: entry) : nil,
            lastActivityText: entry.lastActivityAt.map { RelativeTime.format($0, relativeTo: now) },
            isPinned: isPinned,
            isDragOver: dragOverKey == entry.key,
            viewModel: viewModel,
            onDragOver: { over in
                dragOverKey = over ? entry.key : nil
            }
        )
    }

    // MARK: - Recovery footer

    /// The collapsed Retired (Bots) / Archived (Sessions) footer with its
    /// Reinstate / Restore actions (issue #99).
    @ViewBuilder
    private var recoveryFooter: some View {
        let isBots = viewModel.visibleList == .bots
        let retired = viewModel.retiredBots
        let archived = viewModel.archivedSessions
        if (isBots && !retired.isEmpty) || (!isBots && !archived.isEmpty) {
            VStack(alignment: .leading, spacing: 4) {
                AtmosphericPrecisionHairline()
                Button {
                    withAnimation(.easeOut(duration: 0.15)) {
                        isRecoveryExpanded.toggle()
                    }
                } label: {
                    HStack {
                        Image(systemName: isRecoveryExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                        Text(isBots ? "Retired (\(retired.count))" : "Archived (\(archived.count))")
                            .font(.system(size: 11.5, weight: .medium))
                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                    .modifier(AtmosphericPrecisionHoverFill(
                        fill: AtmosphericPrecisionPalette.rowHover,
                        resting: AtmosphericPrecisionPalette.textTertiary,
                        hovered: AtmosphericPrecisionPalette.textPrimary,
                        cornerRadius: 6
                    ))
                }
                .buttonStyle(.plain)
                if isRecoveryExpanded {
                    if isBots {
                        ForEach(retired, id: \.name) { bot in
                            recoveryItem(name: bot.name, actionTitle: "Reinstate") {
                                Task { await viewModel.reinstateBot(bot.name) }
                            }
                        }
                    } else {
                        ForEach(archived, id: \.key) { entry in
                            recoveryItem(name: entry.displayName, actionTitle: "Restore") {
                                viewModel.restoreArchivedSession(entry.key)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
            .background(AtmosphericPrecisionPalette.recoveryFooterFill)
        }
    }

    private func recoveryItem(name: String, actionTitle: String, action: @escaping () -> Void) -> some View {
        HStack {
            Text(name)
                .font(.system(size: 12))
                .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Button(action: action) {
                Text(actionTitle)
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .modifier(AtmosphericPrecisionHoverFill(
                        fill: skin.accent,
                        resting: skin.accent,
                        hovered: .white,
                        cornerRadius: 5
                    ))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(AtmosphericPrecisionPalette.hairlineStrong, lineWidth: 1)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(
            AtmosphericPrecisionPalette.surfaceSubtle,
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
    }

    // MARK: - Keyboard & dialogs

    /// Moves the ↑/↓ selection through the visible list's rows.
    private func moveSelection(_ delta: Int) -> KeyPress.Result {
        let entries = viewModel.visibleEntries
        guard !entries.isEmpty else { return .ignored }
        let currentIndex = entries.firstIndex { $0.key == viewModel.selectedKey }
        let nextIndex: Int
        if let currentIndex {
            nextIndex = min(max(currentIndex + delta, 0), entries.count - 1)
        } else {
            nextIndex = delta > 0 ? 0 : entries.count - 1
        }
        viewModel.select(entries[nextIndex].key)
        return .handled
    }

    private var retireDialogBinding: Binding<Bool> {
        Binding(
            get: { viewModel.pendingRetireBot != nil },
            set: { shown in
                if !shown { viewModel.cancelRetireBot() }
            }
        )
    }

    private var retireDialogTitle: String {
        "Retire \(viewModel.pendingRetireBot?.displayName ?? "")?"
    }

    private func failureTitle(_ failure: RosterFailure) -> String {
        switch failure {
        case .daemonUnreachable: return "daemon unreachable"
        case .fleetFileUnreadable: return "fleet.json unreadable"
        case .cliNotFound: return "prime-agent CLI not found — set PRIME_FLEET_CLI"
        }
    }
}

/// One hand-drawn row of the Atmospheric Precision sidebar (issue #148):
/// the hover wash / selection tint, the status dot, the unread and failed
/// attention dots, the trailing time-or-spinner slot, the archive action
/// revealed on hover or selection, and the ⌘1–9 badge while Command is
/// held. Pinned rows drag to reorder inside the Pinned card.
private struct AtmosphericPrecisionSidebarRow: View {
    @Environment(\.fleetSkin) private var skin
    let entry: SidebarEntry
    let isSelected: Bool
    let isWorking: Bool
    let statusTint: SidebarRowStatusTint
    let isUnread: Bool
    let hasSubagentFailure: Bool
    let shortcutNumber: Int?
    let lastActivityText: String?
    let isPinned: Bool
    let isDragOver: Bool
    let viewModel: FleetViewModel
    let onDragOver: (Bool) -> Void

    @State private var isHovered = false

    var body: some View {
        Button {
            viewModel.select(entry.key)
        } label: {
            HStack(spacing: 8) {
                AtmosphericPrecisionStatusDot(isOnline: entry.isOnline)
                HStack(spacing: 6) {
                    Text(entry.displayName)
                        .font(.system(size: 13, weight: isUnread ? .semibold : .medium))
                        .italic(entry.isDisplayNameDerived)
                        .foregroundStyle(AtmosphericPrecisionPalette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .sidebarBotLabels(for: entry, cornerRadius: 7, selectionStyle: isSelected ? .wash : .normal)
                    if isUnread {
                        Circle()
                            .fill(skin.accent)
                            .frame(width: 6, height: 6)
                            .accessibilityLabel("Unread")
                    }
                    if hasSubagentFailure {
                        Circle()
                            .fill(skin.statusError)
                            .frame(width: 7, height: 7)
                            .overlay(Circle().stroke(AtmosphericPrecisionPalette.redSoft, lineWidth: 3))
                            .frame(width: 13, height: 13)
                            .accessibilityLabel("A subagent failed")
                            .help("A subagent of this session failed — open the subagent panel (Cmd+Option+I)")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Spacer(minLength: 4)
                trailing
                    .fixedSize()
                    .layoutPriority(3)
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background {
            SidebarRowTintBackground(
                cornerRadius: 8,
                status: statusTint,
                isSelected: isSelected,
                isHovered: isHovered,
                restingFill: rowFill,
                tintedGround: isSelected ? AtmosphericPrecisionPalette.sidebarBackground : .clear,
                runningTint: AtmosphericPrecisionPalette.rowRunningTint,
                attentionTint: AtmosphericPrecisionPalette.rowAttentionTint,
                selectionOutline: AtmosphericPrecisionPalette.accentRing
            )
        }
        .overlay(alignment: .top) {
            if isDragOver {
                Rectangle()
                    .fill(skin.accent)
                    .frame(height: 2)
                    .padding(.horizontal, 6)
            }
        }
        .contextMenu {
            if isPinned {
                Button("Unpin") { viewModel.unpin(entry.key) }
            } else {
                Button("Pin") { viewModel.pin(entry.key) }
            }
            if entry.kind == .bots {
                Button("Retire Bot…") { viewModel.requestRetireBot(entry.key) }
            } else {
                Button("Archive Session") { Task { await viewModel.archiveSession(entry.key) } }
            }
        }
        .onHover { hovering in isHovered = hovering }
        .modifier(AtmosphericPrecisionPinnedDragModifier(
            entryKey: entry.key,
            isPinned: isPinned,
            viewModel: viewModel,
            onDragOver: onDragOver
        ))
    }

    private var rowFill: Color {
        if isSelected { return AtmosphericPrecisionPalette.rowSelected }
        if isHovered { return AtmosphericPrecisionPalette.rowHover }
        return .clear
    }

    /// The trailing slot: the working spinner or relative time at rest, the
    /// archive action on hover or selection, and — while Command is held —
    /// the ⌘N badge instead of all of it.
    @ViewBuilder
    private var trailing: some View {
        if let shortcutNumber {
            Text("⌘\(shortcutNumber)")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(skin.accent, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .foregroundStyle(.white)
                .accessibilityLabel("Shortcut Command \(shortcutNumber)")
        } else if isHovered || isSelected {
            AtmosphericPrecisionArchiveButton(entry: entry, viewModel: viewModel)
        } else if isWorking {
            AtmosphericPrecisionSpinner()
                .help("Working")
        } else if let lastActivityText {
            Text(lastActivityText)
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(statusTint == .idle ? AtmosphericPrecisionPalette.textTertiary : AtmosphericPrecisionPalette.textPrimary)
        }
    }
}

/// Drag-to-reorder wiring for the sidebar's pinned rows (issue #148):
/// pinned rows are draggable and accept drops from other pinned rows,
/// forwarding the reorder to the view model's shared `movePinned` action.
/// Recent rows never enter a drag session.
private struct AtmosphericPrecisionPinnedDragModifier: ViewModifier {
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

/// The compact trailing archivebox action (issue #99): a quiet icon button
/// revealed on hover or selection; Retire opens the confirmation, Archive
/// runs at once.
private struct AtmosphericPrecisionArchiveButton: View {
    let entry: SidebarEntry
    let viewModel: FleetViewModel
    @State private var isHovered = false

    private var tooltip: String {
        entry.kind == .bots ? "Retire bot" : "Archive session"
    }

    var body: some View {
        Button {
            if entry.kind == .bots {
                viewModel.requestRetireBot(entry.key)
            } else {
                Task { await viewModel.archiveSession(entry.key) }
            }
        } label: {
            Image(systemName: "archivebox")
                .font(.system(size: 11, weight: .medium))
                .frame(width: 22, height: 22)
                .modifier(AtmosphericPrecisionHoverFill(
                    fill: AtmosphericPrecisionPalette.surfaceHover,
                    resting: AtmosphericPrecisionPalette.textTertiary,
                    hovered: AtmosphericPrecisionPalette.textPrimary,
                    cornerRadius: 5
                ))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(tooltip)
    }
}

/// The 5-second archive Undo banner (issue #99) in the design's elevated
/// card style: the action row plus a draining cobalt progress bar.
private struct AtmosphericPrecisionUndoBanner: View {
    @Environment(\.fleetSkin) private var skin
    let banner: FleetViewModel.ArchivedUndoBanner
    let onUndo: () -> Void

    /// The banner's 5-second window (matches the view model's duration).
    private static let duration: TimeInterval = 5
    @State private var appearedAt = Date()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Archived \(banner.name)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(AtmosphericPrecisionPalette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button(action: onUndo) {
                    Text("Undo")
                        .font(.system(size: 11.5, weight: .semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .modifier(AtmosphericPrecisionHoverFill(
                            fill: skin.accent,
                            resting: skin.accent,
                            hovered: .white,
                            cornerRadius: 5
                        ))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(AtmosphericPrecisionPalette.hairline)
                        Capsule()
                            .fill(skin.accent)
                            .frame(width: geo.size.width * remainingFraction)
                    }
                }
                .frame(height: 2.5)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(AtmosphericPrecisionPalette.surfaceElevated)
                .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(AtmosphericPrecisionPalette.hairlineStrong, lineWidth: 1)
        )
        .onAppear { appearedAt = Date() }
    }

    private var remainingFraction: CGFloat {
        let elapsed = Date().timeIntervalSince(appearedAt)
        let remaining = max(0, Self.duration - elapsed)
        return CGFloat(remaining / Self.duration)
    }
}

/// One inline notice line at the sidebar's bottom: a warning icon, a
/// one-line message, and a small action (Dismiss / Retry).
private struct AtmosphericPrecisionSidebarErrorLine: View {
    let systemImage: String
    let tint: Color
    let text: String
    let actionTitle: String
    let action: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.system(size: 11))
                .foregroundStyle(tint)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button(action: action) {
                Text(actionTitle)
                    .font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(AtmosphericPrecisionPalette.recoveryFooterFill)
    }
}

/// The design's hover chrome (issue #148): the content rests in
/// `resting`, and while the pointer hovers it fills with `fill` and tints
/// `hovered` — the cobalt "+", the quiet icon buttons. The label itself
/// must not set its own `foregroundStyle` so the modifier owns the tint.
struct AtmosphericPrecisionHoverFill: ViewModifier {
    let fill: Color
    let resting: Color
    let hovered: Color
    let cornerRadius: CGFloat
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .foregroundStyle(isHovered ? hovered : resting)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(isHovered ? fill : Color.clear)
            )
            .onHover { isHovered = $0 }
    }
}
