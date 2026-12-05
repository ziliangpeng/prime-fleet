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
    /// The window's shared keyboard-focus binding (issue #94): the list
    /// registers as `.sidebar`, so an `Esc` in the composer can hand focus
    /// back and the arrow keys navigate the rows again.
    var sidebarFocus: FocusState<AppFocusTarget?>.Binding
    /// The active skin's tokens (issue #133): the pinned row tint and the
    /// status colors.
    @Environment(\.fleetSkin) private var skin
    /// Whether the Retired / Archived footers are expanded (issue #99);
    /// collapsed at rest, per app run.
    @State private var isRetiredExpanded = false
    @State private var isArchivedExpanded = false

    /// Rows of the visible list's recovery footer (issue #99): retired bots
    /// in Bots, archived sessions in Sessions.
    private var visibleFooterRows: Int {
        viewModel.visibleList == .bots
            ? viewModel.retiredBots.count
            : viewModel.archivedSessions.count
    }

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

                // Issue #103: always offered, on both the Bots and Sessions
                // lists, so the segmented control never shifts when the tab
                // changes. Issue #49: a plain click creates right away in the
                // home directory; Option-click keeps the sheet (issue #27).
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
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 6)

            Group {
                // Issue #99: the footer alone is content too — every active
                // bot retired (or every session archived) still shows the
                // list with its recovery footer, not the empty state.
                if viewModel.hasLoadedRoster
                    && viewModel.pinnedEntries.isEmpty
                    && viewModel.recentEntries.isEmpty
                    && visibleFooterRows == 0
                {
                    emptyState
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        List(selection: selectionBinding) {
                            if !viewModel.pinnedEntries.isEmpty {
                                Section {
                                    ForEach(viewModel.pinnedEntries, id: \.key) { entry in
                                        SidebarRowView(
                                            entry: entry,
                                            isSelected: viewModel.selectedKey == entry.key,
                                            isWorking: viewModel.isWorking(entry),
                                            isUnread: viewModel.isUnread(entry.key),
                                            hasSubagentFailure: viewModel.hasUnopenedSubagentFailure(entry.key),
                                            now: context.date,
                                            shortcutNumber: commandKeyMonitor.isCommandHeld
                                                ? viewModel.shortcutNumber(for: entry) : nil,
                                            viewModel: viewModel
                                        )
                                        .tag(entry.key)
                                        .modifier(SidebarRowBackgroundModifier(
                                            isSelected: viewModel.selectedKey == entry.key,
                                            isPinned: true
                                        ))
                                        .contextMenu {
                                            Button("Unpin") {
                                                viewModel.unpin(entry.key)
                                            }
                                            retireOrArchiveMenuItem(for: entry)
                                        }
                                    }
                                    .onMove { source, destination in
                                        viewModel.movePinned(fromOffsets: source, toOffset: destination)
                                    }
                                } header: {
                                    SidebarSectionHeader(title: "Pinned")
                                }
                            }

                            if !viewModel.recentEntries.isEmpty {
                                Section {
                                    ForEach(viewModel.recentEntries, id: \.key) { entry in
                                        SidebarRowView(
                                            entry: entry,
                                            isSelected: viewModel.selectedKey == entry.key,
                                            isWorking: viewModel.isWorking(entry),
                                            isUnread: viewModel.isUnread(entry.key),
                                            hasSubagentFailure: viewModel.hasUnopenedSubagentFailure(entry.key),
                                            now: context.date,
                                            shortcutNumber: commandKeyMonitor.isCommandHeld
                                                ? viewModel.shortcutNumber(for: entry) : nil,
                                            viewModel: viewModel
                                        )
                                        .tag(entry.key)
                                        .modifier(SidebarRowBackgroundModifier(
                                            isSelected: viewModel.selectedKey == entry.key,
                                            isPinned: false
                                        ))
                                        .contextMenu {
                                            Button("Pin") {
                                                viewModel.pin(entry.key)
                                            }
                                            retireOrArchiveMenuItem(for: entry)
                                        }
                                    }
                                } header: {
                                    SidebarSectionHeader(title: "Recent")
                                }
                            }

                            // Issue #99: the collapsed recovery footers. The
                            // Retired footer belongs to the Bots list, the
                            // Archived footer to the Sessions list; each shows
                            // only while it has rows.
                            if viewModel.visibleList == .bots, !viewModel.retiredBots.isEmpty {
                                recoveryFooter(
                                    title: "Retired (\(viewModel.retiredBots.count))",
                                    isExpanded: $isRetiredExpanded
                                ) {
                                    ForEach(viewModel.retiredBots, id: \.name) { bot in
                                        HStack {
                                            Text(bot.name)
                                                .lineLimit(1)
                                                .foregroundStyle(.secondary)
                                            Spacer(minLength: 4)
                                            Button("Reinstate") {
                                                Task { await viewModel.reinstateBot(bot.name) }
                                            }
                                            .controlSize(.small)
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
                                        HStack {
                                            Text(entry.displayName)
                                                .lineLimit(1)
                                                .foregroundStyle(.secondary)
                                            Spacer(minLength: 4)
                                            Button("Restore") {
                                                viewModel.restoreArchivedSession(entry.key)
                                            }
                                            .controlSize(.small)
                                        }
                                    }
                                }
                            }
                        }
                        .listStyle(.sidebar)
                        // Issue #136: Classic keeps the native sidebar
                        // material (vibrancy); a skin hides it so the
                        // column's painted surface shows through the rows.
                        .scrollContentBackground(skin.id == .classic ? .automatic : .hidden)
                        .focused(sidebarFocus, equals: .sidebar)
                        .confirmationDialog(
                            "Retire \(viewModel.pendingRetireBot?.displayName ?? "")?",
                            isPresented: retireDialogBinding,
                            titleVisibility: .visible
                        ) {
                            Button("Retire", role: .destructive) {
                                // Capture synchronously (#87 pattern): the
                                // dialog's dismissal cancels `pendingRetireBot`
                                // before a deferred Task would read it.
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

            // Issue #99: the archive Undo banner, at the sidebar's bottom
            // for its 5-second window.
            if let banner = viewModel.undoBanner {
                SkinHairline()
                HStack(spacing: 6) {
                    Image(systemName: "archivebox")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Archived \(banner.name)")
                        .font(.caption)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button("Undo") {
                        viewModel.undoArchiveSession()
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }

            // Issue #99: an inline line for a failed retire / reinstate /
            // archive / restore, dismissed by the user.
            if let lifecycleError = viewModel.lifecycleError {
                SkinHairline()
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(skin.statusWarning)
                        .font(.caption)
                    Text(lifecycleError)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                    Button("Dismiss") {
                        viewModel.dismissLifecycleError()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }

            if let failure = viewModel.rosterFailure {
                SkinHairline()
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(skin.statusWarning)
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
        // The sidebar column's surface (issue #136): Classic keeps it
        // transparent over the native vibrancy; a skin paints the whole
        // column — header, rows and footers alike.
        .background(skin.sidebarBackground)
    }

    private var retireDialogBinding: Binding<Bool> {
        Binding(
            get: { viewModel.pendingRetireBot != nil },
            set: { shown in
                if !shown { viewModel.cancelRetireBot() }
            }
        )
    }

    /// The context-menu item of the row's archivebox action (issue #99):
    /// "Retire Bot…" in Bots, "Archive Session" in Sessions.
    @ViewBuilder
    private func retireOrArchiveMenuItem(for entry: SidebarEntry) -> some View {
        if entry.kind == .bots {
            Button("Retire Bot…") {
                viewModel.requestRetireBot(entry.key)
            }
        } else {
            Button("Archive Session") {
                Task { await viewModel.archiveSession(entry.key) }
            }
        }
    }

    /// One collapsed recovery footer (issue #99): a header row that toggles
    /// expansion, then the rows — each carrying its own action button.
    @ViewBuilder
    private func recoveryFooter<Rows: View>(
        title: String,
        isExpanded: Binding<Bool>,
        @ViewBuilder rows: () -> Rows
    ) -> some View {
        Section {
            if isExpanded.wrappedValue {
                rows()
            }
        } header: {
            Button {
                withAnimation {
                    isExpanded.wrappedValue.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: isExpanded.wrappedValue ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(title)
                }
            }
            .buttonStyle(.plain)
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

    private func failureBannerTitle(_ failure: RosterFailure) -> String {
        switch failure {
        case .daemonUnreachable: return "daemon unreachable"
        case .fleetFileUnreadable: return "fleet.json unreadable"
        case .cliNotFound: return "prime-agent CLI not found — set PRIME_FLEET_CLI"
        }
    }

}

/// A sidebar section's header (issues #141, #143): Classic, Atmospheric
/// Precision and Quiet Instrument keep the native header look; Field Index
/// renders its monospaced uppercase ledger head (`PINNED`, `RECENT`) in
/// muted sage, and Ember & Graphite its monospaced uppercase cockpit head.
private struct SidebarSectionHeader: View {
    @Environment(\.fleetSkin) private var skin
    let title: String

    var body: some View {
        switch skin.id {
        case .fieldIndex:
            Text(title.uppercased())
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .tracking(1.2)
                .foregroundStyle(FieldIndexPalette.mutedSage)
        case .emberGraphite:
            Text(title.uppercased())
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .tracking(1.2)
                .foregroundStyle(.secondary)
        case .classic, .atmosphericPrecision, .quietInstrument:
            Text(title)
        }
    }
}

/// The sidebar row's background (issue #141). Classic and the studio skins
/// keep the native row treatment — Classic's recent rows get no custom
/// background at all, so the native selection pill stays — while Field
/// Index paints its ledger row: the sage selection wash with a 2.5 pt left
/// moss accent bar when selected (drawing its own highlight so the default
/// blue pill never clashes; the list's keyboard ↑/↓ and click selection are
/// untouched), or the subtle pinned wash at rest. The selection state
/// arrives from the list's binding, so the custom highlight can never
/// disagree with it.
private struct SidebarRowBackgroundModifier: ViewModifier {
    @Environment(\.fleetSkin) private var skin
    let isSelected: Bool
    let isPinned: Bool

    /// The tint pill's horizontal inset, mirroring the native sidebar
    /// selection pill so a row's tint aligns with where the selection
    /// highlight sits. macOS exposes no API for that inset; this documents
    /// the one magic number instead of hiding it in the modifier chain
    /// (#62).
    private static let selectionPillInset: CGFloat = 10

    func body(content: Content) -> some View {
        switch skin.id {
        case .fieldIndex:
            content.listRowBackground(
                FieldIndexSidebarRowBackground(isSelected: isSelected, isPinned: isPinned)
            )
        case .atmosphericPrecision:
            content.listRowBackground(
                AtmosphericPrecisionSidebarRowBackground(isSelected: isSelected, isPinned: isPinned)
            )
        case .quietInstrument:
            content.listRowBackground(
                QuietInstrumentSidebarRowBackground(isSelected: isSelected, isPinned: isPinned)
            )
        case .emberGraphite:
            content.listRowBackground(
                EmberGraphiteSidebarRowBackground(isSelected: isSelected, isPinned: isPinned)
            )
        case .classic:
            if isPinned {
                content.listRowBackground(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isSelected ? Color.clear : skin.pinnedRowTint)
                        .padding(.horizontal, Self.selectionPillInset)
                        .padding(.vertical, 1)
                )
            } else {
                content
            }
        }
    }
}

/// The Field Index sidebar row's ledger background (issue #141): the sage
/// selection wash (`#DCE6CE` / `#35462F`) with a 2.5 pt left moss accent
/// bar at a 5 pt corner radius when selected, the subtle pinned wash at
/// rest, nothing on an unpinned unselected row.
private struct FieldIndexSidebarRowBackground: View {
    @Environment(\.fleetSkin) private var skin
    let isSelected: Bool
    let isPinned: Bool

    var body: some View {
        ZStack(alignment: .leading) {
            if isSelected {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(FieldIndexPalette.sidebarSelectionWash)
            } else if isPinned {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(skin.pinnedRowTint)
            }
            if isSelected {
                RoundedRectangle(cornerRadius: 1.25, style: .continuous)
                    .fill(skin.accent)
                    .frame(width: 2.5)
                    .padding(.vertical, 2)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 1)
    }
}

/// The Atmospheric Precision sidebar row's background (issue #143): the
/// generous rounded 8 pt cobalt-tinted selection pill (`#E6ECFE` /
/// `#222B4C`), the soft cobalt pinned tint at rest.
private struct AtmosphericPrecisionSidebarRowBackground: View {
    @Environment(\.fleetSkin) private var skin
    let isSelected: Bool
    let isPinned: Bool

    var body: some View {
        ZStack {
            if isSelected {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(AtmosphericPrecisionPalette.sidebarSelection)
            } else if isPinned {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(skin.pinnedRowTint)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
    }
}

/// The Quiet Instrument sidebar row's background (issue #143): the serene
/// rounded 6 pt neutral selection wash with a tiny 5 pt iris dot on the
/// active row's trailing edge — no loud highlight bar.
private struct QuietInstrumentSidebarRowBackground: View {
    @Environment(\.fleetSkin) private var skin
    let isSelected: Bool
    let isPinned: Bool

    var body: some View {
        ZStack(alignment: .trailing) {
            if isSelected {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(QuietInstrumentPalette.sidebarSelectionWash)
            } else if isPinned {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(skin.pinnedRowTint)
            }
            if isSelected {
                Circle()
                    .fill(skin.accent)
                    .frame(width: 5, height: 5)
                    .padding(.trailing, 8)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
    }
}

/// The Ember & Graphite sidebar row's background (issue #143): the dense
/// active row's warm ember-tinted graphite fill at sharp 4 pt corners with
/// a crisp 3 pt left ember bar, the warm pinned tint at rest.
private struct EmberGraphiteSidebarRowBackground: View {
    @Environment(\.fleetSkin) private var skin
    let isSelected: Bool
    let isPinned: Bool

    var body: some View {
        ZStack(alignment: .leading) {
            if isSelected {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(EmberGraphitePalette.sidebarActiveFill)
            } else if isPinned {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(skin.pinnedRowTint)
            }
            if isSelected {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(skin.accent)
                    .frame(width: 3)
                    .padding(.leading, 2)
                    .padding(.vertical, 2)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 1)
    }
}

private struct SidebarRowView: View {
    @Environment(\.fleetSkin) private var skin
    let entry: SidebarEntry
    /// The list's selected row keeps its archive action visible (issue #99).
    let isSelected: Bool
    let isWorking: Bool
    let isUnread: Bool
    /// A failed subagent descendant the user has not seen yet (issue #50).
    let hasSubagentFailure: Bool
    let now: Date
    /// The Cmd+1…9 shortcut number to badge the row with while Command is held,
    /// or `nil` (not held, or beyond the ninth visible row) (P4).
    let shortcutNumber: Int?
    /// Whether the pointer hovers the row; the archive action follows it
    /// (issue #99).
    @State private var isHovered = false

    /// The row's vertical padding (issue #143): Atmospheric Precision takes
    /// generous 36 pt rows and Ember & Graphite dense 28 pt rows; the other
    /// skins keep the compact default.
    private var rowVerticalPadding: CGFloat {
        switch skin.id {
        case .atmosphericPrecision: return 9
        case .emberGraphite: return 5
        case .classic, .fieldIndex, .quietInstrument: return 2
        }
    }

    /// The row title's tint (issue #143): cobalt on Atmospheric Precision's
    /// selected row; every other skin keeps the primary label color.
    private var activeTitleStyle: Color {
        skin.id == .atmosphericPrecision && isSelected ? skin.accent : .primary
    }

    var body: some View {
        HStack(spacing: 8) {
            StatusDotView(isOnline: entry.isOnline)

            Text(entry.displayName)
                .lineLimit(1)
                .truncationMode(.tail)
                .italic(entry.isDisplayNameDerived)
                .fontWeight(isUnread ? .semibold : .regular)
                .foregroundStyle(activeTitleStyle)

            Spacer(minLength: 4)

            if isWorking {
                HStack(spacing: 4) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("working")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if let lastActivity = entry.lastActivityAt {
                Text(RelativeTime.format(lastActivity, relativeTo: now))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            // The red subagent-failure dot (issue #50): cleared when the
            // subagent panel is opened for this row.
            if hasSubagentFailure {
                Circle()
                    .fill(Color.red)
                    .frame(width: 7, height: 7)
                    .accessibilityLabel("A subagent failed")
                    .help("A subagent of this session failed — open the subagent panel (Cmd+Option+I)")
            }

            if isUnread {
                Circle()
                    .fill(skin.accent)
                    .frame(width: 7, height: 7)
                    .accessibilityLabel("Unread")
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
            }

            // Issue #99: the trailing archivebox action, hidden at rest and
            // shown while the row is hovered or selected.
            if isHovered || isSelected {
                ArchiveActionButton(entry: entry, viewModel: viewModel)
            }
        }
        .padding(.vertical, rowVerticalPadding)
        .opacity(entry.isOnline ? 1.0 : 0.5)
        .onHover { hovering in
            isHovered = hovering
        }
    }

    /// The row's owner: the archive action routes back into the view model
    /// (issue #99).
    let viewModel: FleetViewModel

    init(
        entry: SidebarEntry,
        isSelected: Bool,
        isWorking: Bool,
        isUnread: Bool,
        hasSubagentFailure: Bool,
        now: Date,
        shortcutNumber: Int?,
        viewModel: FleetViewModel
    ) {
        self.entry = entry
        self.isSelected = isSelected
        self.isWorking = isWorking
        self.isUnread = isUnread
        self.hasSubagentFailure = hasSubagentFailure
        self.now = now
        self.shortcutNumber = shortcutNumber
        self.viewModel = viewModel
    }
}

/// The compact trailing icon button of the Retire / Archive row action
/// (issue #99): the SF Symbol `archivebox`, a subtle hover tint, and the
/// list-specific tooltip. The action itself is the one the context menu and
/// the view model expose: Retire opens the confirmation, Archive runs at
/// once.
private struct ArchiveActionButton: View {
    let entry: SidebarEntry
    let viewModel: FleetViewModel
    @State private var isHovered = false

    private var tooltip: String {
        entry.kind == .bots ? "Retire bot" : "Archive session"
    }

    var body: some View {
        Button(action: handleTap) {
            Image(systemName: "archivebox")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(isHovered ? Color.primary.opacity(0.08) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .help(tooltip)
        .onHover { isHovered = $0 }
    }

    private func handleTap() {
        if entry.kind == .bots {
            viewModel.requestRetireBot(entry.key)
        } else {
            Task { await viewModel.archiveSession(entry.key) }
        }
    }
}

struct StatusDotView: View {
    @Environment(\.fleetSkin) private var skin
    let isOnline: Bool

    var body: some View {
        if isOnline {
            Circle()
                .fill(skin.statusOnline)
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

