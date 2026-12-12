import AppKit
import FleetCore
import SwiftUI

/// The Field Index sidebar column (issue #147): the study's bespoke source
/// list — window-chrome strip with traffic dots and the PRIME FLEET eyebrow,
/// the sunk segmented Bots/Sessions control beside a bordered "+", the
/// wash-backed Pinned block over the plain Recent list, and the Retired /
/// Archived recovery footers. Built as a plain scroll stack (no native
/// `List`) so every row surface, hairline and hover wash is the study's own;
/// selection, pinning, waking, shortcuts and lifecycle actions all bind to
/// the same `FleetViewModel` paths the Classic sidebar uses.
struct FieldIndexSidebarColumn: View {
    let viewModel: FleetViewModel
    let newSessionFlow: NewSessionFlow
    let commandKeyMonitor: CommandKeyMonitor
    var sidebarFocus: FocusState<AppFocusTarget?>.Binding
    @Environment(\.fleetSkin) private var skin

    @State private var isRetiredExpanded = false
    @State private var isArchivedExpanded = false
    /// The pinned row a drag currently hovers (the reorder target).
    @State private var dragOverKey: String?

    private var recoverableCount: Int {
        viewModel.visibleList == .bots
            ? viewModel.retiredBots.count
            : viewModel.archivedSessions.count
    }

    var body: some View {
        VStack(spacing: 0) {
            chromeStrip
            sideControls
            sideList
            undoBanner
            lifecycleError
            rosterFailure
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(skin.sidebarBackground)
        .overlay(alignment: .trailing) {
            Rectangle().fill(skin.hairlineColor).frame(width: 1)
        }
        .confirmationDialog(
            "Retire \(viewModel.pendingRetireBot?.displayName ?? "")?",
            isPresented: Binding(
                get: { viewModel.pendingRetireBot != nil },
                set: { if !$0 { viewModel.cancelRetireBot() } }
            ),
            titleVisibility: .visible
        ) {
            Button("Retire", role: .destructive) {
                // Capture synchronously: dismissing the dialog cancels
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

    // MARK: - Chrome strip

    /// The study's `.chrome`: 45 pt strip with the three decorative traffic
    /// dots on the left and the PRIME FLEET monospaced eyebrow on the right.
    private var chromeStrip: some View {
        HStack {
            HStack(spacing: 7) {
                ForEach(FieldIndexInk.trafficLights.indices, id: \.self) { index in
                    Circle()
                        .fill(FieldIndexInk.trafficLights[index])
                        .overlay(Circle().strokeBorder(Color.black.opacity(0.12), lineWidth: 1))
                        .frame(width: 11, height: 11)
                }
            }
            Spacer(minLength: 8)
            FieldIndexEyebrow(text: "Prime Fleet", size: 9)
        }
        .padding(.horizontal, 14)
        .frame(height: FieldIndexMetrics.chromeHeight)
        .overlay(alignment: .bottom) {
            Rectangle().fill(skin.hairlineColor).frame(height: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Prime Fleet")
    }

    // MARK: - Controls

    /// The study's `.sideControls`: the sunk segment track (Bots / Sessions)
    /// and the bordered "+" — a plain click quick-creates, Option-click opens
    /// the New Session sheet (issue #49).
    private var sideControls: some View {
        HStack(spacing: 5) {
            SidebarVisibilityButton(viewModel: viewModel)
            FieldIndexSegmentControl(
                selection: Binding(
                    get: { viewModel.visibleList },
                    set: { viewModel.setVisibleList($0) }
                )
            )
            Button {
                if isOptionClick {
                    newSessionFlow.present()
                } else {
                    newSessionFlow.quickCreate(viewModel: viewModel)
                }
            } label: {
                Text("＋")
                    .font(.system(size: 12))
                    .foregroundStyle(FieldIndexInk.ink)
                    .frame(width: 27, height: 27)
                    .background(skin.windowBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(skin.hairlineColor, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .help("New session (Option-click for options)")
        }
        .padding(.horizontal, 8)
        .padding(.top, 16)
        .padding(.bottom, 10)
    }

    /// Whether the click that triggered the current button action had the
    /// Option key held (issue #49), matching the Classic sidebar's probe.
    private var isOptionClick: Bool {
        let flags = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        return flags.intersection(.deviceIndependentFlagsMask).contains(.option)
    }

    // MARK: - List

    /// The study's `.sideList`: the Pinned block (moss-washed, acid head)
    /// above the plain Recent list, then the recovery footer. A plain scroll
    /// stack; the minute clamps come from the entries themselves.
    private var sideList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if listLoadedAndEmpty {
                    emptyNote
                } else {
                    section(
                        title: "Pinned",
                        count: viewModel.pinnedEntries.count,
                        isPinned: true
                    ) {
                        if viewModel.pinnedEntries.isEmpty {
                            noneRow
                        } else {
                            ForEach(viewModel.pinnedEntries, id: \.key) { entry in
                                row(entry, isPinned: true)
                            }
                        }
                    }

                    section(
                        title: "Recent",
                        count: viewModel.recentEntries.count,
                        isPinned: false
                    ) {
                        if viewModel.recentEntries.isEmpty {
                            noneRow
                        } else {
                            ForEach(viewModel.recentEntries, id: \.key) { entry in
                                row(entry, isPinned: false)
                            }
                        }
                    }

                    if recoverableCount > 0 {
                        recoveryFooter
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 0)
            .padding(.bottom, 12)
        }
        .scrollIndicators(.hidden, axes: .horizontal)
        .focused(sidebarFocus, equals: .sidebar)
        // Issue #26 parity: with the list focused, ← shows Bots and → shows
        // Sessions; ↑/↓ move the selection through the visible rows.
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
    }

    /// True when the roster has loaded and the visible list plus its
    /// recovery footer have nothing to show: the quiet empty note replaces
    /// the sections (issue #99's every-row-retired case).
    private var listLoadedAndEmpty: Bool {
        viewModel.hasLoadedRoster
            && viewModel.pinnedEntries.isEmpty
            && viewModel.recentEntries.isEmpty
            && recoverableCount == 0
    }

    private var emptyNote: some View {
        VStack(alignment: .leading, spacing: 6) {
            FieldIndexEyebrow(
                text: viewModel.visibleList == .bots ? "No active bots" : "No other sessions"
            )
            Text(
                viewModel.visibleList == .bots
                    ? "Active entries from fleet.json appear here automatically."
                    : "Root Prime Agent sessions that are not bots appear here."
            )
            .font(.system(size: 11))
            .foregroundStyle(FieldIndexInk.hint)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 5)
        .padding(.top, 14)
    }

    private var noneRow: some View {
        Text("None")
            .font(.system(size: 11))
            .foregroundStyle(FieldIndexInk.hint)
            .padding(.horizontal, 7)
            .padding(.vertical, 6)
    }

    /// One list section (`.pinned` / plain): the monospaced head with the
    /// two-digit count, then the rows. The Pinned section sits on the
    /// study's moss wash at 48% opacity with the acid head color.
    @ViewBuilder
    private func section<Rows: View>(
        title: String,
        count: Int,
        isPinned: Bool,
        @ViewBuilder rows: () -> Rows
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                HStack(spacing: 4) {
                    FieldIndexEyebrow(
                        text: title,
                        color: isPinned ? skin.accent : nil
                    )
                    if isPinned, count >= 2 {
                        PinnedSortButton(ink: skin.accent, action: viewModel.sortPinnedByLastActivity)
                    }
                }
                Spacer(minLength: 4)
                Text(String(format: "%02d", count))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(FieldIndexInk.hint)
            }
            .padding(.horizontal, 5)
            .padding(.top, 12)
            .padding(.bottom, 5)
            rows()
        }
        .padding(.horizontal, 2)
        .padding(.bottom, isPinned ? 4 : 7)
        .background(
            isPinned
                ? AnyShapeStyle(skin.pinnedRowTint.opacity(0.48))
                : AnyShapeStyle(.clear),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    /// One sidebar row: the hand-drawn row wrapped with the pinned
    /// drag-to-reorder wiring (issue #159) — pinned rows drag and accept
    /// pinned drops, recent rows never enter a drag session.
    private func row(_ entry: SidebarEntry, isPinned: Bool) -> some View {
        FieldIndexSidebarRow(
            entry: entry,
            isSelected: viewModel.selectedKey == entry.key,
            viewModel: viewModel,
            commandKeyMonitor: commandKeyMonitor,
            now: Date()
        )
        .modifier(FieldIndexPinnedDragModifier(
            entryKey: entry.key,
            isPinned: isPinned,
            viewModel: viewModel,
            onDragOver: { over in
                dragOverKey = over ? entry.key : nil
            }
        ))
        .overlay(alignment: .top) {
            if dragOverKey == entry.key {
                Rectangle()
                    .fill(skin.accent)
                    .frame(height: 2)
                    .padding(.horizontal, 6)
            }
        }
    }

    /// ↑/↓ move the selection through the visible list (wraps at the ends).
    private func moveSelection(_ delta: Int) -> KeyPress.Result {
        let entries = viewModel.visibleEntries
        guard !entries.isEmpty else { return .ignored }
        let index = entries.firstIndex { $0.key == viewModel.selectedKey }
            ?? (delta > 0 ? entries.count - 1 : 0)
        let next = (index + delta + entries.count) % entries.count
        viewModel.select(entries[next].key)
        return .handled
    }

    // MARK: - Recovery footer

    /// The study's `.recover` strip: the collapsed "▸ Retired (N)" /
    /// "▸ Archived (N)" toggle with the restore rows beneath.
    private var recoveryFooter: some View {
        VStack(alignment: .leading, spacing: 7) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) {
                    if viewModel.visibleList == .bots {
                        isRetiredExpanded.toggle()
                    } else {
                        isArchivedExpanded.toggle()
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                    Text(
                        viewModel.visibleList == .bots
                            ? "Retired (\(viewModel.retiredBots.count))"
                            : "Archived (\(viewModel.archivedSessions.count))"
                    )
                }
                .font(.system(size: 11))
                .foregroundStyle(FieldIndexPalette.mutedSage)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)

            if isExpanded {
                if viewModel.visibleList == .bots {
                    ForEach(viewModel.retiredBots, id: \.name) { bot in
                        recoveryRow(name: bot.name) {
                            Task { await viewModel.reinstateBot(bot.name) }
                        }
                    }
                } else {
                    ForEach(viewModel.archivedSessions, id: \.key) { entry in
                        recoveryRow(name: entry.displayName) {
                            viewModel.restoreArchivedSession(entry.key)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 10)
        .overlay(alignment: .top) {
            Rectangle().fill(skin.hairlineColor).frame(height: 1)
        }
    }

    private var isExpanded: Bool {
        viewModel.visibleList == .bots ? isRetiredExpanded : isArchivedExpanded
    }

    /// One restore row: the name at left, the underlined restore action at
    /// right (the study's `.recover article`).
    private func recoveryRow(name: String, onRestore: @escaping () -> Void) -> some View {
        HStack {
            Text(name)
                .font(.system(size: 11))
                .foregroundStyle(FieldIndexPalette.mutedSage)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Button(
                viewModel.visibleList == .bots ? "Reinstate" : "Restore",
                action: onRestore
            )
            .buttonStyle(.plain)
            .font(.system(size: 11))
            .foregroundStyle(skin.accent)
            .underline()
        }
    }

    // MARK: - Banners

    /// The archive Undo banner (issue #99) in the study's `.undo` wash.
    @ViewBuilder
    private var undoBanner: some View {
        if viewModel.undoBanner != nil {
            HStack {
                Text("Session archived")
                    .font(.system(size: 11))
                    .foregroundStyle(FieldIndexInk.ink)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("Undo") {
                    viewModel.undoArchiveSession()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(skin.accent)
            }
            .padding(8)
            .background(skin.pinnedRowTint)
            .overlay(alignment: .top) {
                Rectangle().fill(skin.hairlineColor).frame(height: 1)
            }
        }
    }

    /// A failed retire / reinstate / archive / restore, dismissable.
    @ViewBuilder
    private var lifecycleError: some View {
        if let message = viewModel.lifecycleError {
            bannerStrip(tint: skin.statusError, text: message, actionTitle: "Dismiss") {
                viewModel.dismissLifecycleError()
            }
        }
    }

    /// The roster failure strip with its Retry action.
    @ViewBuilder
    private var rosterFailure: some View {
        if let failure = viewModel.rosterFailure {
            bannerStrip(
                tint: skin.statusWarning,
                text: failureTitle(failure),
                actionTitle: "Retry"
            ) {
                Task { await viewModel.refreshNow() }
            }
        }
    }

    private func bannerStrip(
        tint: Color,
        text: String,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
                .foregroundStyle(tint)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(FieldIndexPalette.mutedSage)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(actionTitle, action: action)
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(skin.accent)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(tint.opacity(0.08))
        .overlay(alignment: .top) {
            Rectangle().fill(skin.hairlineColor).frame(height: 1)
        }
    }

    private func failureTitle(_ failure: RosterFailure) -> String {
        switch failure {
        case .daemonUnreachable: return "daemon unreachable"
        case .fleetFileUnreadable: return "fleet.json unreadable"
        case .cliNotFound: return "prime-agent CLI not found — set PRIME_FLEET_CLI"
        }
    }
}

/// The study's segmented control (`.seg`): a 7 pt-radius sunk track at 2 pt
/// padding, each label flexing equally; the active segment lifts onto the
/// paper with a soft shadow and the 600 weight.
struct FieldIndexSegmentControl: View {
    @Binding var selection: SidebarListKind
    @Environment(\.fleetSkin) private var skin

    private var options: [(kind: SidebarListKind, label: String)] {
        [(.bots, "Bots"), (.sessions, "Sessions")]
    }

    var body: some View {
        HStack(spacing: 1) {
            ForEach(options, id: \.kind) { option in
                let isActive = selection == option.kind
                Button {
                    selection = option.kind
                } label: {
                    Text(option.label)
                        .font(.system(size: 12, weight: isActive ? .semibold : .regular))
                        .foregroundStyle(FieldIndexInk.ink)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .background(
                            isActive
                                ? AnyShapeStyle(skin.windowBackground)
                                : AnyShapeStyle(.clear),
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                        .shadow(
                            color: .black.opacity(0.12),
                            radius: isActive ? 1.5 : 0,
                            y: isActive ? 1 : 0
                        )
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isActive ? .isSelected : [])
            }
        }
        .padding(2)
        .background(
            FieldIndexInk.segmentTrack,
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
    }
}

/// One sidebar row (issue #147): the study's 33 pt ledger row — status dot,
/// ellipsized name (italic while derived), unread and failure specks, the
/// trailing minute mark (or the working spinner, or the ⌘N badge while
/// Command is held), and the hover archive action — over the sage selection
/// wash with the 2 pt moss bar, or the hover wash at rest.
struct FieldIndexSidebarRow: View {
    let entry: SidebarEntry
    let isSelected: Bool
    let viewModel: FleetViewModel
    let commandKeyMonitor: CommandKeyMonitor
    let now: Date
    @Environment(\.fleetSkin) private var skin
    @State private var isHovered = false

    private var isWorking: Bool { viewModel.isWorking(entry) }
    private var isUnread: Bool { viewModel.isUnread(entry.key) }
    private var hasFailure: Bool { viewModel.hasUnopenedSubagentFailure(entry.key) }

    /// The ⌘N badge while Command is held (P4), only for the first nine
    /// visible rows.
    private var shortcutNumber: Int? {
        commandKeyMonitor.isCommandHeld ? viewModel.shortcutNumber(for: entry) : nil
    }

    var body: some View {
        HStack(spacing: 7) {
            FieldIndexStatusDot(isOnline: entry.isOnline)
            Text(entry.displayName)
                .font(.system(size: 13))
                .foregroundStyle(FieldIndexInk.ink)
                .italic(entry.isDisplayNameDerived)
                .fontWeight(isUnread ? .semibold : .regular)
                .lineLimit(1)
                .truncationMode(.tail)
                .sidebarBotLabels(for: entry, cornerRadius: 4, selectionStyle: isSelected ? .wash : .normal)
            if isUnread {
                Circle()
                    .fill(skin.accent)
                    .frame(width: 5, height: 5)
                    .accessibilityLabel("Unread")
            }
            if hasFailure {
                Circle()
                    .fill(skin.statusError)
                    .frame(width: 5, height: 5)
                    .accessibilityLabel("A subagent failed")
                    .help("A subagent of this session failed — open the subagent panel (Cmd+Option+I)")
            }
            Spacer(minLength: 0)
            trailingSlot
                .fixedSize()
                .layoutPriority(3)
            if isHovered || isSelected {
                archiveButton
            } else {
                Color.clear.frame(width: 18, height: 22)
            }
        }
        .padding(.horizontal, 7)
        .frame(height: FieldIndexMetrics.rowHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(rowBackground)
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture {
            viewModel.select(entry.key)
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .contextMenu {
            if viewModel.isPinned(entry.key) {
                Button("Unpin") { viewModel.unpin(entry.key) }
            } else {
                Button("Pin") { viewModel.pin(entry.key) }
            }
            if entry.kind == .bots {
                Button("Retire Bot…") { viewModel.requestRetireBot(entry.key) }
            } else {
                Button("Archive Session") {
                    Task { await viewModel.archiveSession(entry.key) }
                }
            }
        }
        .help(sidebarBotLabelHelp(for: entry))
    }

    /// The row's trailing slot: the ⌘N badge while Command is held, the
    /// dotted spinner while working, otherwise the study's minute mark
    /// (`now`, `2m`, `1h`).
    @ViewBuilder
    private var trailingSlot: some View {
        if let shortcutNumber {
            Text("⌘\(shortcutNumber)")
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(FieldIndexPalette.mutedSage)
                .padding(.horizontal, 3)
                .padding(.vertical, 1)
                .background(skin.windowBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(skin.hairlineColor, lineWidth: 1)
                )
                .accessibilityLabel("Shortcut Command \(shortcutNumber)")
        } else if isWorking {
            FieldIndexSpin()
        } else if let lastActivity = entry.lastActivityAt {
            Text(RelativeTime.format(lastActivity, relativeTo: now))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(
                    viewModel.rowStatusTint(for: entry) == .idle
                        ? FieldIndexPalette.mutedSage
                        : FieldIndexInk.ink
                )
        }
    }

    private var rowBackground: some View {
        SidebarRowTintBackground(
            cornerRadius: 5,
            status: viewModel.rowStatusTint(for: entry),
            isSelected: isSelected,
            isHovered: isHovered,
            restingFill: isSelected ? FieldIndexPalette.sidebarSelectionWash : (isHovered ? skin.pinnedRowTint : .clear),
            tintedGround: isSelected ? skin.sidebarBackground : .clear,
            runningTint: FieldIndexInk.rowRunningTint,
            attentionTint: FieldIndexInk.rowAttentionTint,
            selectionOutline: skin.accent.opacity(0.45)
        )
        .overlay(alignment: .leading) {
            if isSelected {
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(skin.accent)
                    .frame(width: 2)
            }
        }
    }

    /// The trailing archivebox action (issue #99): Retire for bots (through
    /// the confirmation), Archive for sessions.
    private var archiveButton: some View {
        Button {
            if entry.kind == .bots {
                viewModel.requestRetireBot(entry.key)
            } else {
                Task { await viewModel.archiveSession(entry.key) }
            }
        } label: {
            FieldIndexIconView(icon: .archive, size: 13, color: FieldIndexPalette.mutedSage)
                .frame(width: 18, height: 22)
        }
        .buttonStyle(.plain)
        .help(entry.kind == .bots ? "Retire \(entry.displayName)" : "Archive \(entry.displayName)")
    }
}

/// Drag-to-reorder wiring for the study's pinned rows (issue #159), the
/// same contract as the Atmospheric Precision sidebar: pinned rows are
/// draggable and accept drops from other pinned rows, forwarding the
/// reorder to the shared `movePinned` action. Recent rows never enter a
/// drag session.
private struct FieldIndexPinnedDragModifier: ViewModifier {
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

/// The study's status dot (`.dot`): a 7 pt ring in the hint tone while
/// offline, filled with the live green while online.
struct FieldIndexStatusDot: View {
    let isOnline: Bool

    var body: some View {
        Group {
            if isOnline {
                Circle().fill(FieldIndexInk.live)
            } else {
                Circle().strokeBorder(FieldIndexInk.hint, lineWidth: 1.5)
            }
        }
        .frame(width: 7, height: 7)
        .accessibilityLabel(isOnline ? "Online" : "Offline")
    }
}
