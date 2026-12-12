import AppKit
import FleetCore
import SwiftUI

/// Ember & Graphite's dedicated root view (issues #144, #150): the full
/// bespoke studio layout, replacing the temporary delegation to Classic. A
/// custom `HStack` split — bespoke sidebar, hairline, conversation pane,
/// optional trailing subagent inspector — gives pixel-level control over
/// every surface, border and header, instead of the system split-view
/// chrome. Everything reads the shared window state from `SkinRootContext`,
/// so all live features (streaming, markdown, voice input/playback, focus
/// cycling, subagent tree, skin switching through the header slot's picker)
/// work exactly as in the other skins.
struct EmberGraphiteRootView: View {
    let context: SkinRootContext

    private var viewModel: FleetViewModel { context.viewModel }

    /// Below this window width the subagent panel stays hidden (issue #50).
    static let subagentPanelMinWindowWidth: CGFloat = SideQuestionLayoutMode.panelMinWindowWidth
    /// The sidebar column's fixed width (the design's 236 pt rail).
    static let sidebarWidth: CGFloat = 236
    /// The panel resize handle's hit strip (matches the shared handle).
    static let resizeHandleWidth: CGFloat = 14

    /// The panel width while a resize drag is in progress (issue #64); nil
    /// when no drag runs, so the panel shows the persisted width.
    @State private var dragWidth: Double?
    /// When the current archive Undo toast appeared, for its 5 s countdown.
    @State private var undoToastShownAt: Date?

    /// The active skin's tokens, injected by the window shell.
    @Environment(\.fleetSkin) private var skin

    var body: some View {
        GeometryReader { geo in
            let panelFits = geo.size.width >= Self.subagentPanelMinWindowWidth
            let panelWanted = viewModel.isSubagentPanelVisible
            let panelShown = panelFits && panelWanted
            let sidebarVisible = viewModel.isSidebarVisible
            let sidebarWidth = Self.sidebarWidth
            let reservedLeadingWidth = skin.reservedLeadingWidth - (sidebarVisible ? 0 : Double(sidebarWidth))
            let panelMaxWidth = SubagentPanelWidth.maxWidth(
                windowWidth: Double(geo.size.width),
                reservedLeadingWidth: reservedLeadingWidth
            )
            let panelWidth = min(dragWidth ?? SubagentPanelWidth.effective(viewModel.subagentPanelWidth), panelMaxWidth)
            // The transcript's bubble width is relative to the conversation pane.
            let centerWidth = geo.size.width - (sidebarVisible ? sidebarWidth : 0)
                - (panelShown ? panelWidth + Self.resizeHandleWidth : 0)
            HStack(spacing: 0) {
                if sidebarVisible {
                    EmberGraphiteSidebar(
                        viewModel: viewModel,
                        newSessionFlow: context.newSessionFlow,
                        commandKeyMonitor: context.commandKeyMonitor,
                        sidebarFocus: context.sidebarFocus
                    )
                    .frame(width: sidebarWidth)
                }

                if viewModel.isViewingSubagentChild {
                    // The child view owns the whole pane: its breadcrumb strip
                    // replaces the header, its read-only footer the composer.
                    EmberGraphiteChildView(viewModel: viewModel, voiceClipPlayer: context.voiceClipPlayer)
                        .frame(maxWidth: .infinity)
                } else if let entry = viewModel.selectedEntry {
                    centerPane(for: entry, paneWidth: centerWidth)
                        .frame(maxWidth: .infinity)
                } else {
                    VStack(spacing: 0) {
                        EmptyConversationSidebarHeader(viewModel: viewModel)
                        nothingSelectedPane
                    }
                    .frame(maxWidth: .infinity)
                }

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
                        EmberGraphiteTreePanel(viewModel: viewModel)
                    }
                    .frame(width: panelWidth)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .background(EmberGraphitePalette.window)
            .overlay(alignment: .bottom) {
                undoToast
            }
            .onChange(of: panelShown) { _, shown in
                if !shown { dragWidth = nil }
            }
            .onChange(of: viewModel.undoBanner) { old, new in
                if new != nil, old == nil {
                    undoToastShownAt = Date()
                }
            }
        }
    }

    // MARK: - Center pane

    /// The root conversation pane: header strip, transcript, composer and
    /// status line, each closed by the design's hairlines.
    private func centerPane(for entry: SidebarEntry, paneWidth: CGFloat) -> some View {
        VStack(spacing: 0) {
            ConversationHeaderSlot(
                viewModel: viewModel,
                entry: entry,
                isWorking: viewModel.isSelectedEntryWorking,
                isWaking: viewModel.isWaking(entry.key),
                connectionState: viewModel.connectionState,
                isDemoMode: viewModel.isDemoMode,
                modelName: entry.status?.modelName
            )
            transcriptColumn(for: entry, paneWidth: paneWidth)
            EmberGraphiteRule()
            EmberGraphiteComposer(
                viewModel: viewModel,
                entry: entry,
                composerFocus: context.composerFocus,
                focusState: context.focusState
            )
            EmberGraphiteRule()
            EmberGraphiteStatusLine(viewModel: viewModel, entry: entry)
        }
        .background(EmberGraphitePalette.window)
    }

    /// The transcript column with its connection states: the reconnecting /
    /// error banner on top, then the scrollable conversation or one of the
    /// empty states (offline, waking, attaching, error).
    @ViewBuilder
    private func transcriptColumn(for entry: SidebarEntry, paneWidth: CGFloat) -> some View {
        let items = viewModel.conversationItems
        let pending = viewModel.pendingMessages(for: entry.key)
        let isWaking = viewModel.isWaking(entry.key)
        let isDwelling = viewModel.isDwellingWake(entry.key)
        let isEmpty = items.isEmpty && pending.isEmpty

        VStack(spacing: 0) {
            statusBanner
            switch viewModel.connectionState {
            case .none:
                centeredMessage("Nothing selected")
            case .offline where isEmpty && isWaking:
                wakePane(text: "Waking \(entry.displayName)…")
            case .offline where isEmpty && isDwelling:
                let remaining = viewModel.dwellRemainingSeconds(for: entry.key)
                    ?? Int(WakeCoordinator.dwellDuration)
                VStack(spacing: 12) {
                    wakePill(text: "Waking in \(remaining) s…")
                    Text("Staying on this row wakes it through the daemon. Select another row to cancel.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(EmberGraphitePalette.faint)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .offline where isEmpty:
                if let wakeError = viewModel.wakeError(for: entry.key) {
                    VStack(spacing: 10) {
                        Text("Wake failed")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(EmberGraphitePalette.red)
                        Text(wakeError)
                            .font(.system(size: 12))
                            .foregroundStyle(EmberGraphitePalette.dim)
                            .multilineTextAlignment(.center)
                        pillButton("Retry") {
                            Task { await viewModel.wake(entry.key) }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 8) {
                        Text("\(entry.displayName) is offline")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(EmberGraphitePalette.dim)
                        Text("No live session in the daemon. Stay on this row for a few seconds or send a message to wake it.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(EmberGraphitePalette.faint)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, 30)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            case .attaching where isEmpty && !isWaking:
                wakePane(text: "Attaching to \(entry.displayName)…")
            case let .error(reason) where isEmpty:
                VStack(spacing: 10) {
                    Text("Unable to attach")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(EmberGraphitePalette.red)
                    Text(reason)
                        .font(.system(size: 12))
                        .foregroundStyle(EmberGraphitePalette.dim)
                        .multilineTextAlignment(.center)
                    pillButton("Retry") {
                        viewModel.retryAttach()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            default:
                EmberGraphiteTranscriptList(
                    paneWidth: paneWidth,
                    sessionId: entry.sessionId,
                    items: items,
                    itemsRevision: viewModel.conversationItemsRevision,
                    pendingMessages: pending,
                    isWorking: viewModel.isSelectedEntryWorking,
                    isWaking: isWaking,
                    isDwelling: isDwelling,
                    dwellRemaining: viewModel.dwellRemainingSeconds(for: entry.key),
                    voiceClipPlayer: context.voiceClipPlayer,
                    onRetryVoiceClip: { viewModel.retryVoiceClip($0.id) },
                    spawnLineStatus: viewModel.subagentOutcome(forSpawnLine:),
                    onOpenSpawnLine: viewModel.openSpawnLine
                )
            }
        }
        .frame(maxHeight: .infinity)
    }

    /// The inline banner for a degraded connection (reconnecting or errored):
    /// a quiet amber strip above the transcript, with its Retry action.
    @ViewBuilder
    private var statusBanner: some View {
        switch viewModel.connectionState {
        case let .reconnecting(message):
            HStack(spacing: 8) {
                EmberGraphiteSpinner(tint: EmberGraphitePalette.accent, size: 9)
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(EmberGraphitePalette.dim)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 5)
            .background(EmberGraphitePalette.accent.opacity(0.08))
            EmberGraphiteRule()
        case let .error(reason):
            HStack(spacing: 8) {
                Text(reason)
                    .font(.system(size: 11))
                    .foregroundStyle(EmberGraphitePalette.dim)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button("Retry") {
                    viewModel.retryAttach()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(EmberGraphitePalette.accent)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 5)
            .background(EmberGraphitePalette.red.opacity(0.08))
            EmberGraphiteRule()
        default:
            EmptyView()
        }
    }

    // MARK: - Small panes

    /// A centered spinner with a caption (waking / attaching).
    private func wakePane(text: String) -> some View {
        VStack(spacing: 12) {
            EmberGraphiteSpinner()
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(EmberGraphitePalette.dim)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The sticky wake pill the design floats at the transcript's top.
    private func wakePill(text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(EmberGraphitePalette.dim)
            .padding(.horizontal, 14)
            .padding(.vertical, 3)
            .background(
                Capsule().fill(EmberGraphitePalette.menuBackground)
            )
            .overlay(Capsule().strokeBorder(EmberGraphitePalette.menuBorder, lineWidth: 1))
            .shadow(color: .black.opacity(0.15), radius: 5, y: 2)
    }

    /// A small bordered pill button for the retry actions.
    private func pillButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5))
                .foregroundStyle(EmberGraphitePalette.accent)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(EmberGraphitePalette.accent.opacity(0.5), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }

    /// The pane shown with no sidebar selection.
    private var nothingSelectedPane: some View {
        VStack(spacing: 8) {
            Text("Nothing selected")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(EmberGraphitePalette.dim)
            Text(viewModel.isSidebarVisible ? "Pick a bot or session on the left." : "Show the sidebar to pick a bot or session.")
                .font(.system(size: 11.5))
                .foregroundStyle(EmberGraphitePalette.faint)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(EmberGraphitePalette.window)
    }

    private func centeredMessage(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(EmberGraphitePalette.faint)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Undo toast

    /// The archive Undo toast (issue #99): the design's floating capsule at
    /// the window's bottom center — the banner text, a live 5 s countdown
    /// and the Undo action.
    @ViewBuilder
    private var undoToast: some View {
        if let banner = viewModel.undoBanner {
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                let elapsed = undoToastShownAt.map { timeline.date.timeIntervalSince($0) } ?? 0
                let remaining = max(1, 5 - Int(elapsed))
                HStack(spacing: 12) {
                    Text("Archived \(banner.name)")
                        .font(.system(size: 12.5))
                        .foregroundStyle(EmberGraphitePalette.text)
                        .lineLimit(1)
                    Text("\(remaining)s")
                        .font(EmberGraphitePalette.mono(11))
                        .foregroundStyle(EmberGraphitePalette.faint)
                        .frame(minWidth: 26)
                    Button("Undo") {
                        viewModel.undoArchiveSession()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(EmberGraphitePalette.blue)
                }
                .padding(.leading, 14)
                .padding(.trailing, 8)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(EmberGraphitePalette.menuBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(EmberGraphitePalette.menuBorder, lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
            }
            .padding(.bottom, 10)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}
