import AppKit
import FleetCore
import SwiftUI

/// The Quiet Instrument sidebar (issue #149): the design's stone column —
/// the Bots / Sessions segmented switcher with live counts, the "+" new
/// session button, Pinned rows on a whisper-soft accent wash, Recent rows
/// below, and the Retired / Archived recovery footers — all bespoke rows in
/// a plain scroll view, so the 30 pt row geometry, the 7 pt corner radius,
/// the status dots, badges and hover washes render exactly as drawn. The
/// list registers as the window's `.sidebar` focus target, so Esc from the
/// composer and the Tab cycle keep working, and the arrow keys move the
/// selection between rows and switch lists.
struct QuietInstrumentSidebarView: View {
    let context: SkinRootContext
    @Environment(\.buildStamp) private var buildStamp

    private var viewModel: FleetViewModel { context.viewModel }

    /// Whether the Retired / Archived footers are expanded; collapsed at
    /// rest, per app run (Classic's rule, issue #99).
    @State private var isRetiredExpanded = false
    @State private var isArchivedExpanded = false
    /// The pinned row a drag currently hovers (the reorder target).
    @State private var dragOverID: SidebarEntryID?

    /// The selected row's index for arrow-key navigation, or `-1` if none.
    private var selectedRowIndex: Int {
        let key = viewModel.selectedKey
        let ordered = viewModel.visibleEntries
        return ordered.firstIndex { $0.key == key } ?? -1
    }

    private var hasVisibleRows: Bool {
        !viewModel.visibleEntries.isEmpty
    }

    var body: some View {
        QuietSidebarColumn {
            switcherRow
                .padding(.horizontal, 12)
                .padding(.top, 12)
                .padding(.bottom, 10)

            listBody
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            banners

            footer
        } caption: {
            QuietSidebarBuildFooter(stamp: buildStamp)
        }
        .background(QuietInstrumentPalette.sidebar)
        .confirmationDialog(
            "Retire \(viewModel.pendingRetireBot?.displayName ?? "")?",
            isPresented: retireDialogBinding,
            titleVisibility: .visible
        ) {
            Button("Retire", role: .destructive) {
                viewModel.beginRetireBot(viewModel.pendingRetireBot)
            }
            Button("Cancel", role: .cancel) {
                viewModel.cancelRetireBot()
            }
        } message: {
            Text(
                "Hides the bot from active bot tabs and tries to stop its worker. Keeps all files and history — 0 tokens."
            )
        }
    }

    // MARK: - Switcher

    /// The segmented switcher and the "+" button row: the chip track with
    /// two equal segments carrying live counts, and the 26×24 pt plus button
    /// (plain click quick-creates, Option-click opens the options sheet).
    private var switcherRow: some View {
        HStack(spacing: 6) {
            SidebarVisibilityButton(viewModel: viewModel)
            QuietSegmentedSwitcher(
                selection: Binding(
                    get: { viewModel.visibleList },
                    set: { viewModel.setVisibleList($0) }
                ),
                counts: { viewModel.tabCounts(for: $0) }
            )
            .frame(maxWidth: .infinity)

            Button {
                if isOptionClick {
                    context.presentNewSessionOptions()
                } else {
                    context.startNewSession()
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 26, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(QuietInstrumentPalette.chip)
            )
            .foregroundStyle(QuietInstrumentPalette.ink2)
            .help("New session (⌥-click for options)")
        }
    }

    /// Whether the click that triggered the current button action had the
    /// Option key held (Classic's #49 detection).
    private var isOptionClick: Bool {
        let flags = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        return flags.intersection(.deviceIndependentFlagsMask).contains(.option)
    }

    // MARK: - List

    private var listBody: some View {
        let list = viewModel.visibleList
        return ZStack {
            if viewModel.hasLoadedRoster && !hasVisibleRows {
                emptyState
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        TimelineView(.periodic(from: .now, by: 30)) { timeline in
                            VStack(alignment: .leading, spacing: 0) {
                                if !viewModel.staffRows.isEmpty {
                                    sectionHeader("Staff")
                                }
                                ForEach(viewModel.staffRows, id: \.entry.listID) { staff in
                                    row(staff.entry, now: timeline.date, staff: staff)
                                }

                                if !viewModel.pinnedEntries.isEmpty {
                                    sectionHeader("Pinned", pinnedList: list)
                                    VStack(spacing: 0) {
                                        ForEach(viewModel.pinnedEntries, id: \.listID) { entry in
                                            row(entry, now: timeline.date)
                                        }
                                    }
                                    .padding(.vertical, 2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .fill(QuietInstrumentPalette.pinWash)
                                    )
                                }

                                if !viewModel.sessionsInBotsEntries.isEmpty {
                                    sectionHeader("Sessions")
                                    ForEach(viewModel.sessionsInBotsEntries, id: \.listID) { entry in
                                        row(entry, now: timeline.date)
                                    }
                                }

                                sectionHeader("Recent")
                                ForEach(viewModel.recentEntries, id: \.key) { entry in
                                    row(entry, now: timeline.date)
                                }

                                if !viewModel.longRunningInBotsEntries.isEmpty {
                                    sectionHeader("Long Running")
                                    ForEach(viewModel.longRunningInBotsEntries, id: \.listID) { entry in
                                        row(entry, now: timeline.date)
                                    }
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.bottom, 8)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusable(true)
        .focused(context.sidebarFocus, equals: .sidebar)
        .onChange(of: list) { _, _ in dragOverID = nil }
        .focusEffectDisabled()
        // Left / Right switch the visible list while the sidebar owns
        // keyboard focus (Classic's issue #26 rule); Up / Down move the
        // row selection through the visible list's ordered rows.
        .onKeyPress(.leftArrow) {
            guard let target = viewModel.visibleList.leftNeighbor else { return .ignored }
            viewModel.setVisibleList(target)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            guard let target = viewModel.visibleList.rightNeighbor else { return .ignored }
            viewModel.setVisibleList(target)
            return .handled
        }
        .onKeyPress(.upArrow) {
            moveSelection(-1)
        }
        .onKeyPress(.downArrow) {
            moveSelection(1)
        }
    }

    /// Moves the selection one row up/down through the visible list's
    /// ordered rows (the same ordering the Cmd+1…9 shortcuts address).
    private func moveSelection(_ delta: Int) -> KeyPress.Result {
        let index = selectedRowIndex + delta
        guard index >= 0, viewModel.entry(atSidebarIndex: index) != nil else {
            return .ignored
        }
        viewModel.select(atSidebarIndex: index)
        return .handled
    }

    /// A section label: 11 pt semibold ink-2 (issue #420: secondary text
    /// meets WCAG AA against the sidebar ground).
    private func sectionHeader(_ title: String, pinnedList: SidebarListKind? = nil) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(QuietInstrumentPalette.sidebarSecondary)
            if let pinnedList, viewModel.pinnedEntries.count >= 2 {
                PinnedLockButton(ink: QuietInstrumentPalette.sidebarSecondary, isLocked: viewModel.isPinnedOrderLocked) {
                    viewModel.togglePinnedOrderLock(for: pinnedList)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 10)
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// One sidebar row (issue #149): the 7 pt status dot, the name (italic
    /// when derived, semibold while unread), the failure / unread badges,
    /// the passive `B` badge on Sessions rows also shown in Bots, the
    /// working spinner or the relative time, the hover-revealed retire
    /// / archive action, and the Cmd+1…9 badge while Command is held.
    /// Pinned rows drag to reorder inside the Pinned wash (issue #159).
    private func row(_ entry: SidebarEntry, now: Date, staff: StaffTreeRow? = nil) -> some View {
        let isPinned = viewModel.isPinned(entry.key)
        return QuietSidebarRow(
            entry: entry,
            isSelected: viewModel.selectedKey == entry.key,
            isWorking: viewModel.isWorking(entry),
            statusTint: viewModel.rowStatusTint(for: entry),
            isUnread: viewModel.isUnread(entry.key),
            hasSubagentFailure: viewModel.hasUnopenedSubagentFailure(entry.key),
            isPinned: isPinned,
            showsBotsBadge: viewModel.showsBotsBadge(entry),
            lastActivityText: entry.lastActivityAt.map { RelativeTime.format($0, relativeTo: now) },
            shortcutNumber: context.commandKeyMonitor.isCommandHeld
                ? viewModel.shortcutNumber(for: entry) : nil,
            onSelect: { viewModel.select(entry.key) },
            onPinToggle: viewModel.canPin(entry) ? { viewModel.togglePin(entry.key) } : nil,
            botsVisibilityAction: botsVisibilityAction(for: entry),
            onRetireOrArchive: {
                if entry.kind.isBotList {
                    viewModel.requestRetireBot(entry.key)
                } else {
                    Task { await viewModel.archiveSession(entry.key) }
                }
            },
            staffDepth: staff?.depth ?? 0,
            staffDetails: staff?.details ?? []
        )
        .modifier(QuietInstrumentPinnedDragModifier(
            entryID: entry.listID,
            isPinned: isPinned,
            viewModel: viewModel,
            onDragOver: { over in
                if over {
                    dragOverID = entry.listID
                } else if dragOverID == entry.listID {
                    dragOverID = nil
                }
            }
        ))
        .overlay(alignment: .top) {
            if isPinned, dragOverID == entry.listID {
                Rectangle()
                    .fill(QuietInstrumentPalette.accent)
                    .frame(height: 2)
                    .padding(.horizontal, 6)
            }
        }
    }

    private func botsVisibilityAction(for entry: SidebarEntry) -> (title: String, run: () -> Void)? {
        guard entry.kind == .sessions, entry.durableSessionId != nil else { return nil }
        let shown = viewModel.isShownInBots(entry)
        return (shown ? "Remove from Bots" : "Show in Bots", {
            viewModel.setShownInBots(!shown, for: entry)
        })
    }

    @ViewBuilder
    private var emptyState: some View {
        switch viewModel.visibleList {
        case .bots:
            Text("No active bots")
                .font(.callout)
                .foregroundStyle(QuietInstrumentPalette.sidebarSecondary)
        case .sessions:
            Text("No other sessions")
                .font(.callout)
                .foregroundStyle(QuietInstrumentPalette.sidebarSecondary)
        case .longRunning:
            Text("No long-running bots")
                .font(.callout)
                .foregroundStyle(QuietInstrumentPalette.sidebarSecondary)
        case .cron:
            Text("No cron bots")
                .font(.callout)
                .foregroundStyle(QuietInstrumentPalette.sidebarSecondary)
        }
    }

    // MARK: - Banners

    /// The archive undo banner and the inline error lines above the footer
    /// (issues #99, requirements/ui/sidebar/lifecycle-actions.md, requirements/ui/sidebar.md), in the design's quiet caption treatment.
    @ViewBuilder
    private var banners: some View {
        if let banner = viewModel.undoBanner {
            HStack(spacing: 8) {
                Text("Archived \(banner.name)")
                    .font(.system(size: 12))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("Undo") {
                    viewModel.undoArchiveSession()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(QuietInstrumentPalette.accent)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(QuietInstrumentPalette.ink)
            )
            .foregroundStyle(QuietInstrumentPalette.window)
            .padding(.horizontal, 8)
            .padding(.bottom, 6)
        }

        if let lifecycleError = viewModel.lifecycleError {
            QuietHairline()
            bannerRow(
                systemImage: "exclamationmark.triangle.fill",
                tint: QuietInstrumentPalette.amber,
                text: lifecycleError,
                actionTitle: "Dismiss",
                action: { viewModel.dismissLifecycleError() }
            )
        }

        if let failure = viewModel.rosterFailure {
            QuietHairline()
            bannerRow(
                systemImage: "exclamationmark.triangle.fill",
                tint: QuietInstrumentPalette.amber,
                text: rosterFailureTitle(failure),
                actionTitle: "Retry",
                action: { Task { await viewModel.refreshNow() } }
            )
            .help(failure.description)
        }

        if let failure = viewModel.staffFailure {
            QuietHairline()
            bannerRow(
                systemImage: "exclamationmark.triangle.fill",
                tint: QuietInstrumentPalette.amber,
                text: "staff.json unreadable",
                actionTitle: "Retry",
                action: { Task { await viewModel.refreshNow() } }
            )
            .help(failure.description)
        }
    }

    private func bannerRow(
        systemImage: String,
        tint: Color,
        text: String,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.system(size: 11))
                .foregroundStyle(tint)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(QuietInstrumentPalette.ink2)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button(actionTitle, action: action)
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(QuietInstrumentPalette.accent)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func rosterFailureTitle(_ failure: RosterFailure) -> String {
        switch failure {
        case .daemonUnreachable: return "daemon unreachable"
        case .fleetFileUnreadable: return "fleet.json unreadable"
        case .cliNotFound: return "prime-agent CLI not found — set PRIME_FLEET_CLI"
        }
    }

    // MARK: - Footer

    /// The collapsed Retired (Bots) / Archived (Sessions) recovery footer
    /// (issue #99): a chevron header row that toggles expansion, then the
    /// rows with their Reinstate / Restore mini buttons.
    @ViewBuilder
    private var footer: some View {
        let isBots = viewModel.visibleList.isBotList
        let entries = isBots ? viewModel.retiredBots : []
        let archived = isBots ? [] : viewModel.archivedSessions
        let count = isBots ? entries.count : archived.count

        if count > 0 {
            QuietHairline()
            let isExpanded = isBots ? isRetiredExpanded : isArchivedExpanded
            QuietSidebarRecovery(isExpanded: isExpanded) {
                QuietFooterHeader(title: "\(isBots ? "Retired" : "Archived") (\(count))", isExpanded: isExpanded) {
                    withAnimation(.easeOut(duration: 0.15)) {
                        if isBots {
                            isRetiredExpanded.toggle()
                        } else {
                            isArchivedExpanded.toggle()
                        }
                    }
                }
            } rows: {
                recoveryRows(entries: entries, archived: archived)
            }
        }
    }

    private func recoveryRows(entries: [FleetEntry], archived: [SidebarEntry]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // Two retired rows may share a name; the durable session ID is
            // the row's identity (issue #480).
            ForEach(entries, id: \.sessionId) { bot in
                footerRow(
                    name: bot.name,
                    action: { Task { await viewModel.reinstateBot(bot) } },
                    actionTitle: "Reinstate"
                )
            }
            ForEach(archived, id: \.key) { entry in
                footerRow(
                    name: entry.displayName,
                    action: { viewModel.restoreArchivedSession(entry.key) },
                    actionTitle: "Restore"
                )
            }
        }
        .padding(.vertical, 2)
    }

    /// One footer row: a hollow dot, the ink-2 name, and the mini action
    /// button (chip at rest, accent while hovered, per the design). The dot
    /// and name keep WCAG AA contrast against the sidebar ground (issue #420).
    private func footerRow(
        name: String,
        action: @escaping () -> Void,
        actionTitle: String
    ) -> some View {
        HStack(spacing: 8) {
            Circle()
                .stroke(QuietInstrumentPalette.sidebarOfflineRing, lineWidth: 1.25)
                .frame(width: 7, height: 7)
            Text(name)
                .font(.system(size: 12))
                .foregroundStyle(QuietInstrumentPalette.sidebarSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            QuietMiniButton(title: actionTitle, action: action)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
    }

    private var retireDialogBinding: Binding<Bool> {
        Binding(
            get: { viewModel.pendingRetireBot != nil },
            set: { shown in
                if !shown { viewModel.cancelRetireBot() }
            }
        )
    }
}

struct QuietSidebarColumn<Content: View, Caption: View>: View {
    @ViewBuilder let content: Content
    @ViewBuilder let caption: Caption

    var body: some View {
        VStack(spacing: 0) {
            content
            caption.layoutPriority(2)
        }
    }
}

struct QuietSidebarRecovery<Header: View, Rows: View>: View {
    let isExpanded: Bool
    @ViewBuilder let header: Header
    @ViewBuilder let rows: Rows

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if isExpanded {
                ViewThatFits(in: .vertical) {
                    rows
                    ScrollView { rows }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        // Claim available space before the main list, but not before the build caption.
        .layoutPriority(1)
    }
}

struct QuietSidebarBuildFooter: View {
    let stamp: BuildStamp?

    var body: some View {
        let help = BuildStamp.help(for: stamp)
        return Group {
            if stamp?.showsAge == true {
                TimelineView(.periodic(from: .now, by: 30)) { timeline in
                    Text(BuildStamp.label(for: stamp, now: timeline.date))
                }
            } else {
                Text(BuildStamp.label(for: stamp, now: .now))
            }
        }
        .font(.system(.caption2, design: .monospaced))
        .foregroundStyle(QuietInstrumentPalette.ink2)
        .lineLimit(1)
        .fixedSize(horizontal: false, vertical: true)
        .help(help)
        .accessibilityLabel(help)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The design's segmented switcher: a 7 pt corner-radius chip track with four
/// equal segments (`B`, `S`, `L`, `C`); the active segment lifts onto the window
/// surface with a hairline and a soft shadow, inactive ones stay ink-2 on the chip.
/// Each segment displays its single-letter code over `yellow/green/total` counts in
/// tabular digits, with full names in tooltip and accessibility.
struct QuietSegmentedSwitcher: View {
    @Binding var selection: SidebarListKind
    let counts: (SidebarListKind) -> SidebarTabCounts

    var body: some View {
        HStack(spacing: 2) {
            ForEach(SidebarListKind.allCases, id: \.self) { kind in
                segment(kind, tabCounts: counts(kind))
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(QuietInstrumentPalette.chip)
        )
    }

    private func segment(_ kind: SidebarListKind, tabCounts: SidebarTabCounts) -> some View {
        let isSelected = selection == kind
        return Button {
            selection = kind
        } label: {
            VStack(spacing: 1) {
                Text(kind.shortLabel)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? QuietInstrumentPalette.ink : QuietInstrumentPalette.ink2)
                HStack(spacing: 0) {
                    Text("\(tabCounts.attention)")
                        .foregroundStyle(
                            tabCounts.attention > 0 ? QuietInstrumentPalette.amber : QuietInstrumentPalette.ink4
                        )
                    Text("/")
                        .foregroundStyle(QuietInstrumentPalette.ink4)
                    Text("\(tabCounts.running)")
                        .foregroundStyle(
                            tabCounts.running > 0 ? QuietInstrumentPalette.green : QuietInstrumentPalette.ink4
                        )
                    Text("/")
                        .foregroundStyle(QuietInstrumentPalette.ink4)
                    Text("\(tabCounts.total)")
                        .foregroundStyle(QuietInstrumentPalette.ink3)
                }
                .font(.system(size: 9.5))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 3)
            .padding(.horizontal, 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            Group {
                if isSelected {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(QuietInstrumentPalette.window)
                        .shadow(color: .black.opacity(0.12), radius: 1, y: 1)
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(QuietInstrumentPalette.line, lineWidth: 1)
                        )
                }
            }
        )
        .help(kind.tooltip(counts: tabCounts))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(kind.accessibilityLabel(counts: tabCounts))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The recovery footer's disclosure header (issue #149): the rotating
/// chevron and the title on a hover-washed 6 pt row.
private struct QuietFooterHeader: View {
    let title: String
    let isExpanded: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9))
                    .foregroundStyle(QuietInstrumentPalette.sidebarSecondary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                Text(title)
                    .font(.system(size: 12))
                    .foregroundStyle(QuietInstrumentPalette.ink2)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isHovered ? QuietInstrumentPalette.hover : Color.clear)
        )
        .onHover { isHovered = $0 }
    }
}

/// Drag-to-reorder wiring for the pinned rows (issue #159): pinned rows
/// are draggable and accept drops from other pinned rows, forwarding the
/// reorder to the shared `movePinned` action. Recent rows never enter a
/// drag session.
private struct QuietInstrumentPinnedDragModifier: ViewModifier {
    let entryID: SidebarEntryID
    let isPinned: Bool
    let viewModel: FleetViewModel
    let onDragOver: (Bool) -> Void

    func body(content: Content) -> some View {
        if isPinned {
            content
                .draggable("\(entryID.list.rawValue):\(entryID.key)")
                .dropDestination(for: String.self) { payloads, _ in
                    onDragOver(false)
                    let list = viewModel.visibleList
                    guard entryID.list == list, let payload = payloads.first else { return false }
                    let parts = payload.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                    guard parts.count == 2, parts[0] == list.rawValue else { return false }
                    let sourceID = SidebarEntryID(list, String(parts[1]))
                    let pinned = viewModel.pinnedEntries
                    guard sourceID != entryID,
                        let from = pinned.firstIndex(where: { $0.listID == sourceID }),
                        let to = pinned.firstIndex(where: { $0.listID == entryID })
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

/// Appends the `Shown in Bots` phrase to the name's accessibility label
/// only when the passive `B` badge is shown (Sessions rows opted into
/// Bots), so labeled bot rows keep their own accessibility summary from
/// `sidebarBotLabels` (requirements/ui/sidebar/rows.md, issue #286).
private struct BotsBadgeNameAccessibility: ViewModifier {
    let showsBadge: Bool
    let name: String

    func body(content: Content) -> some View {
        if showsBadge {
            content.accessibilityLabel(Text(verbatim: "\(name), Shown in Bots"))
        } else {
            content
        }
    }
}

/// One Quiet Instrument sidebar row (issue #149): 30 pt tall, 7 pt corner
/// radius, hover wash, accent-soft selection wash; contents per the design —
/// dot, name, badges, spinner or time, hover-revealed archive action, and
/// the Cmd badge.
struct QuietSidebarRow: View {
    let entry: SidebarEntry
    let isSelected: Bool
    let isWorking: Bool
    let statusTint: SidebarRowStatusTint
    let isUnread: Bool
    let hasSubagentFailure: Bool
    let isPinned: Bool
    /// Whether the row shows the passive `B` badge: a Sessions-tab row
    /// whose session is also shown in Bots (requirements/ui/sidebar/rows.md).
    let showsBotsBadge: Bool
    let lastActivityText: String?
    let shortcutNumber: Int?
    let onSelect: () -> Void
    let onPinToggle: (() -> Void)?
    let botsVisibilityAction: (title: String, run: () -> Void)?
    let onRetireOrArchive: () -> Void
    var staffDepth = 0
    var staffDetails: [String] = []

    private static let dotWidth: CGFloat = 7
    private static let itemSpacing: CGFloat = 8
    private static let maxIndentDepth = 3

    /// One level puts a report's dot under the first letter of its manager's name.
    static func indent(depth: Int) -> CGFloat {
        CGFloat(min(depth, maxIndentDepth)) * (dotWidth + itemSpacing)
    }

    @State private var isHovered = false

    private var isSelectedRow: Bool { isSelected }

    private var lifecycleActionTitle: String { entry.kind.isBotList ? "Retire bot" : "Archive session" }

    var lifecycleActionAccessibility: SidebarActionAccessibility? {
        guard isHovered || isSelectedRow else { return nil }
        return SidebarActionAccessibility(
            label: "\(lifecycleActionTitle), \(entry.displayName)",
            activate: onRetireOrArchive
        )
    }

    var body: some View {
        HStack(spacing: Self.itemSpacing) {
            statusDot

            Text(entry.displayName)
                .font(.system(size: 12.5))
                .italic(entry.isDisplayNameDerived)
                .fontWeight(isUnread ? .semibold : .regular)
                .foregroundStyle(
                    entry.isDisplayNameDerived
                        ? QuietInstrumentPalette.ink2
                        : QuietInstrumentPalette.ink
                )
                .lineLimit(1)
                .truncationMode(.tail)
                .sidebarBotLabels(for: entry, cornerRadius: 5, selectionStyle: isSelectedRow ? .monochrome : .normal, details: staffDetails)
                .modifier(BotsBadgeNameAccessibility(showsBadge: showsBotsBadge, name: entry.displayName))

            if showsBotsBadge {
                Text("B")
                    .font(.system(size: 10.5, weight: .semibold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(QuietInstrumentPalette.chip)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(QuietInstrumentPalette.line, lineWidth: 1)
                    )
                    .foregroundStyle(QuietInstrumentPalette.ink2)
                    .help("Shown in Bots")
                    .accessibilityHidden(true)
                    .fixedSize()
                    .layoutPriority(2)
            }

            Spacer(minLength: 0)

            if hasSubagentFailure {
                Circle()
                    .fill(QuietInstrumentPalette.red)
                    .frame(width: 6, height: 6)
                    .help("A subagent failed — open the subagent panel (⌥⌘I)")
            }

            if isUnread {
                Circle()
                    .fill(QuietInstrumentPalette.accent)
                    .frame(width: 6, height: 6)
                    .help("Unread")
            }

            if isWorking {
                QuietSpinner()
                    .help("working")
                    .layoutPriority(3)
            } else if !isHovered && !isSelectedRow, let lastActivityText {
                Text(lastActivityText)
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(statusTint == .idle ? QuietInstrumentPalette.sidebarSecondary : QuietInstrumentPalette.ink)
                    .fixedSize()
                    .layoutPriority(3)
            }

            if let action = lifecycleActionAccessibility {
                Image(systemName: "archivebox")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(QuietInstrumentPalette.ink2)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: action.activate)
                    .help(lifecycleActionTitle)
                    .modifier(action)
            }

            if let shortcutNumber {
                Text("⌘\(shortcutNumber)")
                    .font(.system(size: 10.5, weight: .semibold))
                    .monospacedDigit()
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(QuietInstrumentPalette.ink)
                    )
                    .foregroundStyle(QuietInstrumentPalette.window)
                    .help("Jump to this row with ⌘\(shortcutNumber)")
                    .fixedSize()
                    .layoutPriority(3)
            }
        }
        .padding(.horizontal, 8)
        .padding(.leading, Self.indent(depth: staffDepth))
        .frame(height: 30)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .background {
            SidebarRowTintBackground(
                cornerRadius: 7,
                status: statusTint,
                isSelected: isSelectedRow,
                isHovered: isHovered,
                restingFill: rowBackground,
                tintedGround: isSelectedRow ? QuietInstrumentPalette.sidebar : .clear,
                runningTint: QuietInstrumentPalette.rowRunningTint,
                attentionTint: QuietInstrumentPalette.rowAttentionTint,
                selectionOutline: QuietInstrumentPalette.accentLine
            )
        }
        .onTapGesture { onSelect() }
        .onHover { isHovered = $0 }
        .contextMenu {
            if let onPinToggle {
                Button(isPinned ? "Unpin" : "Pin", action: onPinToggle)
            }
            if let botsVisibilityAction {
                Button(botsVisibilityAction.title, action: botsVisibilityAction.run)
            }
            if entry.kind.isBotList {
                Button("Retire Bot…", action: onRetireOrArchive)
            } else {
                Button("Archive Session", action: onRetireOrArchive)
            }
        }
    }

    private var rowBackground: Color {
        if isSelectedRow { return QuietInstrumentPalette.selection }
        if isHovered { return QuietInstrumentPalette.hover }
        return .clear
    }

    /// The row's status dot: the alive green with its soft glow ring when
    /// online, a hollow ink-2 ring when offline (issue #420: the ring keeps
    /// WCAG non-text contrast against the sidebar ground).
    @ViewBuilder
    private var statusDot: some View {
        if entry.isOnline {
            Circle()
                .fill(QuietInstrumentPalette.green)
                .frame(width: Self.dotWidth, height: Self.dotWidth)
                .background(
                    Circle()
                        .stroke(QuietInstrumentPalette.green.opacity(0.22), lineWidth: 2.5)
                        .frame(width: 8, height: 8)
                )
                .help("online")
        } else {
            Circle()
                .stroke(QuietInstrumentPalette.sidebarOfflineRing, lineWidth: 1.25)
                .frame(width: Self.dotWidth, height: Self.dotWidth)
                .help("offline")
        }
    }
}

/// The footer rows' mini action button (issue #149): an 11 pt chip at rest,
/// the accent with white text while hovered.
struct QuietMiniButton: View {
    let title: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11))
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isHovered ? AnyShapeStyle(QuietInstrumentPalette.accent) : AnyShapeStyle(QuietInstrumentPalette.chip))
                )
                .foregroundStyle(isHovered ? QuietInstrumentPalette.window : QuietInstrumentPalette.ink)
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(QuietInstrumentPalette.line, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}
