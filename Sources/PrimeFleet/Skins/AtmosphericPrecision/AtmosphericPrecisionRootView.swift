import FleetCore
import SwiftUI

/// Atmospheric Precision's dedicated root view (issue #148): the full
/// bespoke studio layout — a hand-drawn sidebar column, a crisp hairline,
/// the conversation pane (header band, waking banner, transcript, composer
/// dock), and the resizable subagent inspector as the trailing column —
/// replacing the temporary delegation to `ClassicRootView`. The whole tree
/// is a plain `HStack` of fixed-width custom columns (no
/// `NavigationSplitView` chrome), so every background, hairline and shadow
/// is the skin's own. Live state, focus bindings and helpers arrive
/// through the shared `SkinRootContext`.
struct AtmosphericPrecisionRootView: View {
    let context: SkinRootContext

    @Environment(\.fleetSkin) private var skin

    private var viewModel: FleetViewModel { context.viewModel }

    /// Below this window width the subagent panel stays hidden (issue #50).
    static let subagentPanelMinWindowWidth: CGFloat = SideQuestionLayoutMode.panelMinWindowWidth

    /// The sidebar column's fixed width (the design's 252 pt rail).
    static let sidebarWidth: CGFloat = 252

    /// The leading width the panel's maximum reserves: the sidebar's 252 pt,
    /// the center pane's readable minimum and the resize handle's strip, so
    /// a wide panel never overflows the HStack and clips the columns (PR
    /// #68 review's lesson, applied to this layout's own geometry).
    static let panelReservedLeadingWidth: Double = 252 + 380 + 14

    /// The panel width while a resize drag is in progress; nil when no drag
    /// runs, so the panel shows the persisted width (issue #64).
    @State private var dragWidth: Double?

    var body: some View {
        GeometryReader { geo in
            let panelFits = geo.size.width >= Self.subagentPanelMinWindowWidth
            // Read in the body so the window tracks the flag and re-renders
            // when it changes (a read inside a Binding closure alone is not
            // observed).
            let panelWanted = viewModel.isSubagentPanelVisible
            let panelShown = panelFits && panelWanted
            let sidebarVisible = viewModel.isSidebarVisible
            let reservedLeadingWidth = Self.panelReservedLeadingWidth - (sidebarVisible ? 0 : Double(Self.sidebarWidth + 1))
            let panelMaxWidth = SubagentPanelWidth.maxWidth(
                windowWidth: Double(geo.size.width),
                reservedLeadingWidth: reservedLeadingWidth
            )
            let panelWidth = min(dragWidth ?? SubagentPanelWidth.effective(viewModel.subagentPanelWidth), panelMaxWidth)
            HStack(spacing: 0) {
                if sidebarVisible {
                    AtmosphericPrecisionSidebar(context: context)
                        .frame(width: Self.sidebarWidth)

                    Rectangle()
                        .fill(AtmosphericPrecisionPalette.hairline)
                        .frame(width: 1)
                }

                AtmosphericPrecisionCenterPane(context: context)
                    .frame(maxWidth: .infinity)

                if panelShown {
                    SubagentPanelResizeHandle(
                        committedWidth: viewModel.subagentPanelWidth,
                        onResize: { dragWidth = min(SubagentPanelWidth.normalized($0), panelMaxWidth) },
                        onEnd: { width in
                            dragWidth = nil
                            viewModel.setSubagentPanelWidth(width)
                        }
                    )
                    SideQuestionInspector(viewModel: viewModel) {
                        AtmosphericPrecisionInspector(context: context)
                    }
                    .frame(width: panelWidth)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .background(AtmosphericPrecisionPalette.canvasBackground)
            // A hidden panel ends any drag: a live drag width captured
            // before the panel hid (window narrowed below the minimum, or
            // the panel toggled off mid-drag) would survive as a stale value
            // and apply when the panel comes back (PR #68 review).
            .onChange(of: panelShown) { _, shown in
                if !shown { dragWidth = nil }
            }
        }
    }
}

/// The center conversation pane (issue #148): the header band, the offline
/// waking banner, the connection placeholder states, the bespoke
/// transcript, and the composer dock — or the read-only subagent child
/// view while a tree node below the root is selected.
struct AtmosphericPrecisionCenterPane: View {
    let context: SkinRootContext

    @Environment(\.fleetSkin) private var skin

    private var viewModel: FleetViewModel { context.viewModel }

    var body: some View {
        VStack(spacing: 0) {
            if viewModel.isViewingSubagentChild {
                if let notice = viewModel.childViewNotice {
                    childNotice(notice)
                }
                AtmosphericPrecisionChildView(context: context)
            } else if let entry = viewModel.selectedEntry {
                rootConversation(entry)
            } else {
                EmptyConversationSidebarHeader(viewModel: viewModel)
                ContentUnavailableView("Nothing selected", systemImage: "message")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AtmosphericPrecisionPalette.canvasBackground)
    }

    // MARK: - Root conversation

    private func rootConversation(_ entry: SidebarEntry) -> some View {
        VStack(spacing: 0) {
            AtmosphericPrecisionHeaderBar(context: context, entry: entry)
            contentBody(for: entry)
            AtmosphericPrecisionComposer(context: context, entry: entry)
        }
    }

    @ViewBuilder
    private func contentBody(for entry: SidebarEntry) -> some View {
        let items = viewModel.conversationItems
        let pending = viewModel.pendingMessages(for: entry.key)
        let isWaking = viewModel.isWaking(entry.key)
        let isDwelling = viewModel.isDwellingWake(entry.key)

        switch viewModel.connectionState {
        case .none:
            ContentUnavailableView("Nothing selected", systemImage: "message")
                .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .offline where items.isEmpty && pending.isEmpty && isWaking:
            VStack(spacing: 10) {
                AtmosphericPrecisionSpinner()
                Text("Waking \(entry.displayName)…")
                    .font(.system(size: 13))
                    .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .offline where items.isEmpty && pending.isEmpty && isDwelling:
            let remaining = viewModel.dwellRemainingSeconds(for: entry.key)
                ?? Int(WakeCoordinator.dwellDuration)
            ContentUnavailableView(
                "Waking in \(remaining) s…",
                systemImage: "moon.zzz",
                description: Text("Staying on this row wakes it through the daemon. Select another row to cancel.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .offline where items.isEmpty && pending.isEmpty:
            if let wakeError = viewModel.wakeError(for: entry.key) {
                ContentUnavailableView {
                    Label("Wake failed", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(wakeError)
                } actions: {
                    Button("Retry") {
                        Task { await viewModel.wake(entry.key) }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "\(entry.displayName) is offline",
                    systemImage: "moon.zzz",
                    description: Text(
                        "No live session in the daemon. Stay on this row for a few seconds or send a message to wake it."
                    )
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

        case .attaching where items.isEmpty && pending.isEmpty && !isWaking:
            VStack(spacing: 10) {
                AtmosphericPrecisionSpinner()
                Text("Attaching to \(entry.displayName)…")
                    .font(.system(size: 13))
                    .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case let .error(reason) where items.isEmpty && pending.isEmpty:
            ContentUnavailableView {
                Label("Unable to attach", systemImage: "exclamationmark.triangle")
            } description: {
                Text(reason)
            } actions: {
                Button("Retry") {
                    viewModel.retryAttach()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        default:
            VStack(spacing: 0) {
                statusBanner
                if isDwelling || isWaking {
                    wakingBanner(entry: entry, isDwelling: isDwelling)
                }
                AtmosphericPrecisionTranscript(
                    entryName: entry.displayName,
                    sessionId: entry.sessionId,
                    items: items,
                    itemsRevision: viewModel.conversationItemsRevision,
                    pendingMessages: pending,
                    isWorking: viewModel.isSelectedEntryWorking,
                    isWaking: isWaking,
                    voiceClipPlayer: context.voiceClipPlayer,
                    onRetryVoiceClip: { viewModel.retryVoiceClip($0.id) },
                    spawnLineStatus: viewModel.subagentOutcome(forSpawnLine:),
                    onOpenSpawnLine: viewModel.openSpawnLine
                )
            }
        }
    }

    // MARK: - Banners

    /// The reconnecting / connection-error strip above the transcript.
    @ViewBuilder
    private var statusBanner: some View {
        switch viewModel.connectionState {
        case let .reconnecting(message):
            HStack(spacing: 8) {
                AtmosphericPrecisionSpinner()
                Text(message)
                    .font(.system(size: 11.5))
                    .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 6)
            .background(AtmosphericPrecisionPalette.amberSoft)
            AtmosphericPrecisionHairline()

        case let .error(reason):
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(skin.statusWarning)
                Text(reason)
                    .font(.system(size: 11.5))
                    .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
                    .lineLimit(1)
                Spacer()
                Button("Retry") {
                    viewModel.retryAttach()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(skin.accent)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 6)
            .background(AtmosphericPrecisionPalette.amberSoft)
            AtmosphericPrecisionHairline()

        default:
            EmptyView()
        }
    }

    /// The offline dwell banner (issue #83): the amber strip with the
    /// countdown ("Waking in 3s…") and the draining progress bar while the
    /// user stays on an offline row, or the amber "Waking…" strip once the
    /// wake is in flight.
    private func wakingBanner(entry: SidebarEntry, isDwelling: Bool) -> some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                AtmosphericPrecisionSpinner(tint: AtmosphericPrecisionPalette.amber)
                if isDwelling {
                    let remaining = viewModel.dwellRemainingSeconds(for: entry.key)
                        ?? Int(WakeCoordinator.dwellDuration)
                    Text("Waking in \(remaining)s…")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(AtmosphericPrecisionPalette.amber)
                } else {
                    Text("Waking \(entry.displayName)…")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(AtmosphericPrecisionPalette.amber)
                }
            }
            Spacer()
            if isDwelling {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(AtmosphericPrecisionPalette.amber.opacity(0.22))
                        let total = Double(WakeCoordinator.dwellDuration)
                        let remaining = Double(
                            viewModel.dwellRemainingSeconds(for: entry.key)
                                ?? Int(WakeCoordinator.dwellDuration)
                        )
                        Capsule()
                            .fill(AtmosphericPrecisionPalette.amber)
                            .frame(width: geo.size.width * CGFloat(remaining / total))
                    }
                }
                .frame(width: 110, height: 4)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(AtmosphericPrecisionPalette.amberSoft)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(AtmosphericPrecisionPalette.amber.opacity(0.25))
                .frame(height: 1)
        }
    }

    /// The one-line notice after a viewed child disappeared from the roster
    /// (issue #51).
    private func childNotice(_ notice: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(skin.statusWarning)
            Text(notice)
                .font(.system(size: 11.5))
                .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
                .lineLimit(2)
            Spacer()
            Button {
                viewModel.clearChildViewNotice()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(skin.statusWarning.opacity(0.08))
    }
}
