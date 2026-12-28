import AppKit
import FleetCore
import SwiftUI

/// The Quiet Instrument main pane (issue #149): the 52 pt header bar, the
/// bespoke transcript with its 64 pt timestamp gutter, the wake strip, and
/// the composer — or the subagent child pane while a tree node other than
/// the root is selected. Everything renders from the shared view model
/// through the skin's context, so streaming, markdown, voice clips and the
/// connection states behave exactly like Classic, only restyled.
struct QuietInstrumentMainPaneView: View {
    let context: SkinRootContext
    /// Whether one of the composer's inline popovers is open, reported to
    /// the window's Tab-cycle key monitor (issue #119).
    var composerPopoverOpen: Binding<Bool>

    private var viewModel: FleetViewModel { context.viewModel }

    var body: some View {
        if viewModel.isViewingSubagentChild {
            QuietInstrumentChildPaneView(context: context)
        } else if let entry = viewModel.selectedEntry {
            let items = viewModel.conversationItems
            let pending = viewModel.pendingMessages(for: entry.key)
            let spinner = showsAttachingSpinner(entry, items: items, pending: pending)
            let presentation = viewModel.conversationPresentation(showingSpinner: spinner)
            VStack(spacing: 0) {
                if let notice = viewModel.botLinkNotice {
                    ChildFallbackNoticeView(notice: notice, onDismiss: viewModel.clearBotLinkNotice)
                    QuietHairline()
                }
                if let notice = viewModel.childViewNotice {
                    ChildFallbackNoticeView(notice: notice) {
                        viewModel.clearChildViewNotice()
                    }
                    QuietHairline()
                }
                QuietConversationHeaderView(context: context, entry: entry)
                conversationBody(entry, items: items, pending: pending, spinner: spinner)
                wakeStrip(entry)
                QuietInstrumentComposerView(
                    context: context,
                    entry: entry,
                    composerPopoverOpen: composerPopoverOpen
                )
            }
            .background(QuietInstrumentPalette.window)
            .onChange(of: presentation, initial: true) { _, token in
                viewModel.observeConversationPresentation(token)
                if let token {
                    DispatchQueue.main.async { viewModel.finishConversationPresentation(token) }
                }
            }
            .onChange(of: savedTranscriptFailure(for: entry)) { _, message in
                guard let message else { return }
                NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                     userInfo: [.announcement: message])
            }
            .onDisappear { viewModel.observeConversationPresentation(nil) }
        } else {
            VStack(spacing: 0) {
                EmptyConversationSidebarHeader(viewModel: viewModel)
                Text("Nothing selected")
                    .font(.callout)
                    .foregroundStyle(QuietInstrumentPalette.ink3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    // MARK: - Conversation body

    private func showsAttachingSpinner(_ entry: SidebarEntry, items: [ConversationItem], pending: [PendingMessage]) -> Bool {
        guard case .attaching = viewModel.connectionState else { return false }
        return items.isEmpty && pending.isEmpty && !viewModel.isWaking(entry.key)
    }

    @ViewBuilder
    private func conversationBody(
        _ entry: SidebarEntry, items: [ConversationItem], pending: [PendingMessage], spinner: Bool
    ) -> some View {
        switch viewModel.connectionState {
        case .none:
            quietState("Nothing selected", systemImage: "message")

        case let .error(reason) where items.isEmpty && pending.isEmpty:
            quietState("Unable to attach", systemImage: "exclamationmark.triangle", reason: reason) {
                Button("Retry") { viewModel.retryAttach() }
                    .buttonStyle(.plain)
                    .foregroundStyle(QuietInstrumentPalette.accent)
            }

        case .attaching where spinner:
            VStack(spacing: 10) {
                QuietSpinner(size: 14)
                Text("Attaching to \(entry.displayName)…")
                    .font(.callout)
                    .foregroundStyle(QuietInstrumentPalette.ink2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        default:
            let wakeError = visibleWakeError(for: entry)
            if let wakeError, items.isEmpty && pending.isEmpty {
                quietState("Wake failed", systemImage: "exclamationmark.triangle", reason: wakeError) {
                    wakeRetry(entry)
                }
            } else {
                if let wakeError {
                    wakeFailureBanner(wakeError, entry: entry)
                } else if viewModel.transcriptSource == .saved,
                          let failure = viewModel.savedTranscriptRefreshError {
                    connectionFailureBanner("Showing a saved copy. Could not refresh: \(failure)")
                } else if viewModel.transcriptSource != .saved {
                    statusBanner
                }
                transcript(entry, items: items, pending: pending)
                    .overlay(alignment: .topTrailing) { savedTranscriptTag(entry) }
            }
        }
    }

    private func savedTranscriptFailure(for entry: SidebarEntry) -> String? {
        guard viewModel.transcriptSource == .saved else { return nil }
        if let error = visibleWakeError(for: entry) { return "Showing a saved copy. Wake failed: \(error)" }
        return viewModel.savedTranscriptRefreshError.map { "Showing a saved copy. Could not refresh: \($0)" }
    }

    @ViewBuilder
    private func savedTranscriptTag(_ entry: SidebarEntry) -> some View {
        if viewModel.transcriptSource == .saved, savedTranscriptFailure(for: entry) == nil {
            let offline = !entry.isOnline || viewModel.isWaking(entry.key)
            if offline || viewModel.showsSavedTranscriptUpdatingTag {
                Text(offline ? "Saved copy" : "Saved copy · updating…")
                    .font(.caption)
                    .foregroundStyle(QuietInstrumentPalette.ink2)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(QuietInstrumentPalette.window, in: Capsule())
                    .padding(8)
                    .allowsHitTesting(false)
                    .accessibilityLabel(offline ? "Showing a saved copy." : "Showing a saved copy. Updating.")
            }
        }
    }

    private func visibleWakeError(for entry: SidebarEntry) -> String? {
        switch viewModel.connectionState {
        case .offline, .reconnecting:
            guard !entry.isOnline, !viewModel.isWaking(entry.key) else { return nil }
            return viewModel.wakeError(for: entry.key)
        default:
            return nil
        }
    }

    private func wakeRetry(_ entry: SidebarEntry) -> some View {
        Button("Retry") { Task { await viewModel.wake(entry.key) } }
            .buttonStyle(.plain)
            .foregroundStyle(QuietInstrumentPalette.accent)
    }

    private func wakeFailureBanner(_ reason: String, entry: SidebarEntry) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(QuietInstrumentPalette.amber)
            VStack(alignment: .leading, spacing: 2) {
                Text("Wake failed").fontWeight(.medium)
                Text(reason)
                    .lineLimit(2)
                    .help(reason)
            }
            .foregroundStyle(QuietInstrumentPalette.ink2)
            Spacer(minLength: 8)
            wakeRetry(entry)
        }
        .font(.system(size: 12))
        .padding(.horizontal, 18)
        .padding(.vertical, 6)
        .background(QuietInstrumentPalette.amberSoft)
        .overlay(alignment: .bottom) { QuietHairline() }
    }

    private func transcript(
        _ entry: SidebarEntry,
        items: [ConversationItem],
        pending: [PendingMessage]
    ) -> some View {
        QuietInstrumentTranscriptView(
            entryName: entry.displayName,
            sessionId: entry.sessionId,
            items: items,
            itemsRevision: viewModel.conversationItemsRevision,
            transcriptEpoch: viewModel.conversation.transcriptEpoch,
            replacementRevision: viewModel.conversation.replacementRevision,
            pendingMessages: pending,
            isWorking: viewModel.isSelectedEntryWorking,
            isWaking: viewModel.isWaking(entry.key),
            voiceClipPlayer: context.voiceClipPlayer,
            onRetryVoiceClip: { viewModel.retryVoiceClip($0.id) },
            onUndoDiscardVoiceClip: viewModel.isInlineSideQuestionComposerActive ? nil : { clip in
                guard !context.rebirthDialog.blocksMainWindow else { return }
                viewModel.restoreDiscardedVoiceClip(clip.id)
            },
            spawnLineStatus: { viewModel.subagentOutcome(forSpawnLine: $0, under: viewModel.selectedSubagentTree) },
            onOpenSpawnLine: { viewModel.openSpawnLine($0, under: viewModel.selectedSubagentTree) },
            focusState: context.focusState,
            rebirthDialog: context.rebirthDialog,
            continueAction: viewModel.selectedContinueAction,
            onContinue: { viewModel.activateContinue($0) }
        )
        .id(entry.sessionId)
    }

    /// The reconnecting / connection-error banner over a non-empty
    /// transcript (Classic's states, in the design's amber wash).
    @ViewBuilder
    private var statusBanner: some View {
        switch viewModel.connectionState {
        case let .reconnecting(message):
            HStack(spacing: 8) {
                QuietSpinner()
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(QuietInstrumentPalette.ink2)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 6)
            .background(QuietInstrumentPalette.amberSoft)
            QuietHairline()

        case let .error(reason):
            connectionFailureBanner(reason)

        default:
            EmptyView()
        }
    }

    private func connectionFailureBanner(_ reason: String) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(QuietInstrumentPalette.amber)
                Text(reason)
                    .font(.system(size: 12))
                    .foregroundStyle(QuietInstrumentPalette.ink2)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button("Retry") {
                    viewModel.retryAttach()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(QuietInstrumentPalette.accent)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 6)
            .background(QuietInstrumentPalette.amberSoft)
            QuietHairline()
        }
    }

    // MARK: - Wake strip

    /// The amber wake strip above the composer (issue #149): the spinner and
    /// the live dwell countdown while staying on an offline row, or the
    /// waking state once the wake is running (issues #83, #97, restyled).
    @ViewBuilder
    private func wakeStrip(_ entry: SidebarEntry) -> some View {
        if viewModel.isWaking(entry.key) || viewModel.isDwellingWake(entry.key) {
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                HStack(spacing: 10) {
                    QuietSpinner()
                    Text(wakeText(entry, at: timeline.date))
                        .font(.system(size: 12.5))
                    Spacer(minLength: 12)
                    Text("offline \(entry.kind.rowNoun.lowercased()) · stays asleep if you move on")
                        .font(.system(size: 12.5))
                        .opacity(0.8)
                        .lineLimit(1)
                }
                .foregroundStyle(QuietInstrumentPalette.amber)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(QuietInstrumentPalette.amberSoft)
                )
                .padding(.horizontal, 18)
                .padding(.bottom, 8)
            }
        }
    }

    private func wakeText(_ entry: SidebarEntry, at now: Date) -> String {
        if viewModel.isWaking(entry.key) {
            return "Waking \(entry.displayName)…"
        }
        let remaining = viewModel.dwellRemainingSeconds(for: entry.key)
            ?? Int(WakeCoordinator.dwellDuration)
        return "Waking in \(remaining) s…"
    }

    /// The pane's quiet empty state: a small system image, a title, an
    /// optional reason line, and optional actions, centered in ink-3.
    private func quietState<Actions: View>(
        _ title: String,
        systemImage: String,
        reason: String? = nil,
        @ViewBuilder actions: () -> Actions = { EmptyView() }
    ) -> some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 22))
                .foregroundStyle(QuietInstrumentPalette.ink4)
            Text(title)
                .font(.callout)
                .foregroundStyle(QuietInstrumentPalette.ink2)
            if let reason {
                Text(reason)
                    .font(.system(size: 12))
                    .foregroundStyle(QuietInstrumentPalette.ink3)
                    .multilineTextAlignment(.center)
            }
            actions()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(20)
    }
}

// MARK: - Header

/// The conversation header bar (issue #149): 52 pt tall, closed by a
/// hairline — the status dot, the 13.5 pt semibold name, the kind and pinned
/// pills, the model caption, then the pin star and the inspector toggle on
/// the trailing edge.
struct QuietConversationHeaderView: View {
    let context: SkinRootContext
    let entry: SidebarEntry

    private var viewModel: FleetViewModel { context.viewModel }

    var body: some View {
        HStack(spacing: 10) {
            if !viewModel.isSidebarVisible {
                SidebarVisibilityButton(viewModel: viewModel)
            }
            QuietStatusDot(isOnline: entry.isOnline)

            Text(entry.displayName)
                .font(.system(size: 13.5, weight: .semibold))
                .tracking(-0.2)
                .italic(entry.isDisplayNameDerived)
                .foregroundStyle(QuietInstrumentPalette.ink)
                .lineLimit(1)
                .truncationMode(.middle)

            QuietPill(text: entry.kind.isBotList ? "FleetOS bot" : "session")

            if viewModel.isSelectedEntryPinned {
                QuietPill(text: "pinned", tone: .accent)
            }

            if let modelName = entry.status?.modelName, !modelName.isEmpty {
                Text(modelName)
                    .font(.system(size: 12))
                    .foregroundStyle(QuietInstrumentPalette.ink3)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 12)

            if viewModel.isDemoMode {
                QuietPill(text: "Fixtures Demo", tone: .accent)
            }

            if viewModel.canPinSelectedEntry {
                QuietIconButton(
                    systemImage: viewModel.isSelectedEntryPinned ? "star.fill" : "star",
                    action: { viewModel.togglePin(entry.key) },
                    isOn: viewModel.isSelectedEntryPinned,
                    help: "Pin / unpin (⌘⇧X)"
                )
            }

            QuietIconButton(
                systemImage: "sidebar.right",
                action: { viewModel.toggleSubagentPanel() },
                isOn: viewModel.isSubagentPanelVisible,
                help: "Subagent panel (⌥⌘I)"
            )
        }
        .padding(.leading, 18)
        .padding(.trailing, 16)
        .frame(height: 52)
        .overlay(alignment: .bottom) { QuietHairline() }
        .background(QuietInstrumentPalette.window)
    }
}

/// The header's status dot: the alive green with its glow ring when online,
/// a hollow ink-4 ring when offline.
struct QuietStatusDot: View {
    let isOnline: Bool

    var body: some View {
        if isOnline {
            Circle()
                .fill(QuietInstrumentPalette.green)
                .frame(width: 7, height: 7)
                .background(
                    Circle()
                        .stroke(QuietInstrumentPalette.green.opacity(0.22), lineWidth: 2.5)
                        .frame(width: 8, height: 8)
                )
                .accessibilityLabel("Online")
        } else {
            Circle()
                .stroke(QuietInstrumentPalette.ink4, lineWidth: 1.25)
                .frame(width: 7, height: 7)
                .accessibilityLabel("Offline")
        }
    }
}

// MARK: - Transcript

/// The bespoke transcript (issue #149): the fixed 64 pt timestamp gutter on
/// the left of every row, the design's bubbles, activity groups, voice
/// clips and spawn chips on the right. The follow-at-bottom behaviour, the
/// tail render window and the measured-bottom re-anchoring are the shared
/// FleetCore machinery (issues #35, #71, #73, #90, #105), driven exactly
/// like Classic's list so streaming behaves identically.
struct QuietInstrumentTranscriptView: View {
    let entryName: String
    let sessionId: String
    let items: [ConversationItem]
    var itemsRevision: UInt64 = 0
    /// Row-identity epoch of the root transcript (issue #331): a bumped
    /// epoch rebuilds every row. The child pane keeps its current behavior
    /// with the default 0.
    var transcriptEpoch: UInt64 = 0
    /// Rises only when a transcript replacement was installed (issue #331):
    /// the pinned window re-anchors on this signal, never on ordinary live
    /// output. The child pane keeps the default 0.
    var replacementRevision: UInt64 = 0
    let pendingMessages: [PendingMessage]
    let isWorking: Bool
    let isWaking: Bool
    var voiceClipPlayer: VoiceClipPlayer
    var onRetryVoiceClip: (VoiceClipItem) -> Void = { _ in }
    var onUndoDiscardVoiceClip: ((VoiceClipItem) -> Void)? = nil
    var spawnLineStatus: (SpawnLineItem) -> SubagentOutcome? = { _ in nil }
    var onOpenSpawnLine: (SpawnLineItem) -> Void = { _ in }
    /// The child pane's task prompt card (issue #149), rendered above the
    /// items aligned with the body column; `nil` on the root transcript.
    var leadingCardText: String? = nil
    /// Shared window focus state (issue #242) so the Tab cycle can step
    /// through activity trace controls; `nil` in standalone fixtures.
    var focusState: WindowFocusState? = nil
    var rebirthDialog: RebirthDialog? = nil
    var continueAction: ContinueAction? = nil
    var onContinue: (ContinueAction) -> Void = { _ in }

    /// Pure follow/at-bottom state (issue #35).
    @State private var follow = ConversationFollowState()
    /// Handle for scrolling to the measured bottom (issue #90).
    @State private var bottomScroller = TranscriptBottomScroller()
    /// The bottom-anchored render window (issues #71, #73).
    @State private var window = TranscriptWindowState()
    /// Session-scoped group and row disclosure state (issue #242).
    @State private var traceDisclosure = ActivityTraceDisclosureState()
    /// Native SwiftUI focus for individual activity trace buttons (issue #242).
    @FocusState private var focusedTraceControl: ActivityTraceControlID?
    /// Ownership token so an outgoing transcript's `.onDisappear` never clears
    /// an incoming root/child transcript's focus registration (issue #242).
    /// Also owns the bot-link registration (issue #302): same view lifetime.
    @State private var traceOwnerID = UUID()
    /// The sidebar's current roster (issue #302): mentions become Tab stops
    /// only while their bot is in the sidebar, exactly like rendered links.
    @Environment(\.botLinkRoster) private var botLinkRoster
    /// Tail snapshot of the previously observed revision (issue #71), plus
    /// the full previous items for the replacement planner (issue #331).
    @State private var previousTailItem: ConversationItem?
    @State private var previousItems: [ConversationItem] = []
    private let bottomID = "quiet-instrument-bottom-anchor"

    private var windowedItems: ArraySlice<ConversationItem> {
        window.windowedItems(items)
    }

    /// Row identity combines the session, the transcript epoch and the item
    /// id (issues #331, #450): a bumped epoch rebuilds the rows, and the
    /// session prefix keeps row state from leaking into another session on
    /// colliding item ids. Disclosure state is positional, so the epoch
    /// handler below clears it with the rebuild — otherwise an expansion
    /// would move to another row.
    private var transcriptRows: [TranscriptRow] {
        Array(windowedItems.enumerated().map { offset, item in
            TranscriptRow(sessionId: sessionId, epoch: transcriptEpoch, index: offset, item: item)
        })
    }

    private var undoActions: [VoiceClipAction] {
        guard onUndoDiscardVoiceClip != nil else { return [] }
        return windowedItems.compactMap { item in
            guard case let .voiceClip(clip) = item, clip.deliveryState == .discarded else { return nil }
            return .undoDiscard(clip.id)
        }
    }

    private func recordTailBaseline() {
        previousTailItem = items.last
        previousItems = items
    }

    var body: some View {
        GeometryReader { geo in
            // The user bubble's and voice clip's width cap: 72% of the
            // transcript column (the design's `max-width:72%`).
            let bubbleMaxWidth = max(220, geo.size.width * 0.6)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        if let leadingCardText {
                            HStack(spacing: 0) {
                                QuietGutterTime(date: nil, dimmed: false)
                                QuietTaskCard(text: leadingCardText)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.trailing, 28)
                            }
                            .padding(.bottom, 6)
                        }

                        if items.isEmpty && pendingMessages.isEmpty && !isWorking && !isWaking {
                            Text("No messages in this session yet.")
                                .font(.callout)
                                .foregroundStyle(QuietInstrumentPalette.ink3)
                                .padding(.top, 24)
                                .padding(.bottom, 8)
                        }

                        if window.hiddenCount(itemCount: items.count) > 0 {
                            QuietShowEarlierButton(
                                hiddenCount: window.hiddenCount(itemCount: items.count)
                            ) {
                                window.revealEarlier(itemCount: items.count)
                                syncTraceFocusState()
                            }
                            .padding(.bottom, 6)
                        }

                        let timestampLayout = TranscriptTimestamps.layout(for: windowedItems)
                        ForEach(transcriptRows) { row in
                            let index = row.index
                            let item = row.item
                            let spawnLineOutcome: SubagentOutcome?
                            if case let .spawnLine(spawn) = item {
                                spawnLineOutcome = spawnLineStatus(spawn)
                            } else {
                                spawnLineOutcome = nil
                            }
                            return QuietTranscriptRow(
                                item: item,
                                gutterDimmed: timestampLayout.itemDimmed[index],
                                entryDimmed: timestampLayout.entryDimmed[index],
                                spawnLineOutcome: spawnLineOutcome,
                                voiceClipPlayer: voiceClipPlayer,
                                onRetryVoiceClip: onRetryVoiceClip,
                                onUndoDiscardVoiceClip: onUndoDiscardVoiceClip,
                                focusedVoiceClipAction: focusState?.focusedVoiceClipAction,
                                focusedBotLink: focusState?.focusedBotLink,
                                onOpenSpawnLine: onOpenSpawnLine,
                                bubbleMaxWidth: bubbleMaxWidth,
                                traceDisclosure: $traceDisclosure,
                                focusedTraceControl: $focusedTraceControl,
                                activeTraceControl: focusState != nil
                                    ? focusState?.focusedActivityTraceControl
                                    : focusedTraceControl
                            )
                        }

                        if isWorking {
                            QuietWorkingIndicatorRow(items: items)
                        }

                        ForEach(pendingMessages) { pending in
                            QuietPendingBubble(
                                pending: pending,
                                isWorking: isWorking,
                                isWaking: isWaking,
                                bubbleMaxWidth: bubbleMaxWidth
                            )
                        }

                        if let continueAction {
                            QuietContinueTail(action: continueAction) { onContinue(continueAction) }
                        }

                        Color.clear
                            .frame(height: 16)
                            .id(bottomID)
                    }
                    .padding(.leading, 18)
                    .padding(.top, 14)
                    .padding(.bottom, 8)
                    .background(
                        TranscriptScrollObserver(
                            onUserScroll: { distance, movedUp in
                                let wasFollowing = follow.isFollowing
                                follow.handleUserScroll(bottomDistance: distance, movedUp: movedUp)
                                if follow.isFollowing {
                                    window.unpin()
                                } else if wasFollowing {
                                    window.pin(itemCount: items.count)
                                }
                            },
                            onBottomDistanceChanged: { distance, userScrollActive in
                                let wasFollowing = follow.isFollowing
                                follow.observeBottomDistance(distance)
                                if !wasFollowing, follow.isFollowing {
                                    window.unpin()
                                }
                                if follow.requestReAnchorAfterLayoutChange(
                                    bottomDistance: distance,
                                    userScrollActive: userScrollActive
                                ) {
                                    bottomScroller.scheduleScrollToMeasuredBottom()
                                }
                            },
                            bottomScroller: bottomScroller,
                            rebirthDialog: rebirthDialog
                        )
                    )
                }
                .overlay(alignment: .bottom) {
                    newMessagesButton(proxy: proxy)
                }
                .animation(.easeOut(duration: 0.2), value: follow.hasNewMessages)
                .onAppear {
                    follow.resume()
                    scrollToBottom(proxy)
                    recordTailBaseline()
                    syncTraceFocusState()
                }
                .onDisappear {
                    // The surface hosting the playing clip's controls is
                    // gone (issue #428): stop playback with it.
                    voiceClipPlayer.stop()
                    clearTraceFocusState()
                }
                .onChange(of: sessionId) { _, _ in
                    // Another session's transcript replaced this surface
                    // (issue #428): the playing clip's controls are gone.
                    voiceClipPlayer.stop()
                    window.reset()
                    traceDisclosure.reset()
                    if focusState == nil {
                        focusedTraceControl = nil
                    }
                    focusState?.clearActivityTraceFocus()
                    follow.resume()
                    scrollToBottom(proxy)
                    recordTailBaseline()
                    syncTraceFocusState()
                }
                .onChange(of: transcriptEpoch) { _, _ in
                    // A bumped epoch rebuilds every row's identity: the
                    // positional disclosure state, native trace focus, and
                    // bot-link focus die with the rows instead of moving to
                    // another row (issues #331, #302).
                    traceDisclosure.reset()
                    if focusState == nil {
                        focusedTraceControl = nil
                    }
                    focusState?.clearActivityTraceFocus()
                    focusState?.clearBotLinkFocus()
                    syncTraceFocusState()
                }
                .onChange(of: replacementRevision) { _, _ in
                    // Decide the new pin and tail change from the same
                    // pre-replacement baseline (#331). Do not record the
                    // baseline until the items revision handler has compared
                    // its tail against it; identical replacements need no update.
                    let outcome = TranscriptWindow.replacementOutcome(
                        oldItems: previousItems,
                        newItems: items,
                        previousTailItem: previousTailItem,
                        pinnedStartIndex: window.pinnedStartIndex)
                    window.reanchorPinnedStart(outcome.pinnedStartIndex)
                    if outcome.tailChanged || follow.isFollowing {
                        if follow.contentArrived() {
                            scrollToBottom(proxy)
                        }
                    }
                }
                .onChange(of: itemsRevision) { _, _ in
                    // Growing the head alone must not show "New messages" (#481).
                    let tailChanged = ConversationFollowState.tailContentChanged(previousTail: previousTailItem, new: items)
                    recordTailBaseline()
                    syncTraceFocusState()
                    if tailChanged || follow.isFollowing {
                        if follow.contentArrived() {
                            scrollToBottom(proxy)
                        }
                    }
                }
                .onChange(of: items.count) { _, _ in
                    syncTraceFocusState()
                }
                .onChange(of: window) { _, _ in
                    syncTraceFocusState()
                }
                .onChange(of: traceDisclosure) { _, _ in
                    syncTraceFocusState()
                }
                .onChange(of: botLinkRoster) { _, _ in
                    registerBotLinks()
                }
                .onChange(of: focusState?.focusedBotLink) { _, link in
                    // Reveal the anchor at the focused mention's laid-out
                    // text, or the message row when the link goes stale.
                    // Neither path expands the render window or fights
                    // bottom-follow (issues #302, #402).
                    guard let link, let focusState else { return }
                    switch BotLinkReveal.target(for: link, liveLinks: focusState.botLinks) {
                    case let .link(link):
                        scrollToKeyboardControl(link, proxy: proxy)
                    case let .message(messageID):
                        // The scroll target is the row's session- and
                        // epoch-qualified id (issues #331, #450), built by
                        // the same function as the row identity itself
                        // (issue #401).
                        scrollToKeyboardControl(
                            TranscriptRow.rowID(sessionId: sessionId, epoch: transcriptEpoch, itemID: messageID),
                            proxy: proxy
                        )
                    }
                }
                .preference(key: VoiceClipActionFocusPreference.self, value: .init(undos: undoActions))
                .onChange(of: focusState?.focusedVoiceClipAction) { _, action in
                    if let action, undoActions.contains(action) {
                        scrollToKeyboardControl(action, proxy: proxy)
                    }
                }
                .onChange(of: focusState?.focusedActivityTraceControl) { _, newControl in
                    // Only write native @FocusState when actively transferring
                    // focus TO a trace control. Never write `nil` on relinquish:
                    // async `focusedTraceControl = nil` would call AppKit's
                    // `makeFirstResponder(nil)`, ejecting a newly clicked
                    // text field's caret or wiping a detail text selection.
                    if let newControl {
                        if focusedTraceControl != newControl {
                            focusedTraceControl = newControl
                        }
                        scrollToKeyboardControl(newControl, proxy: proxy)
                    }
                }
                .onChange(of: focusedTraceControl) { oldControl, newControl in
                    guard let focusState else { return }
                    if let newControl {
                        focusState.focusActivityTrace(newControl)
                    } else if oldControl != nil, focusState.focusedActivityTraceControl == oldControl {
                        // Genuine native focus loss after the button held
                        // SwiftUI focus (click, text selection, another control).
                        focusState.clearActivityTraceFocus()
                    }
                }
                .onChange(of: pendingMessages.count) { oldCount, newCount in
                    if newCount > oldCount {
                        follow.resume()
                        window.unpin()
                        scrollToBottom(proxy)
                    }
                }
                .onChange(of: isWorking) { _, nowWorking in
                    if nowWorking, follow.isFollowing {
                        scrollToBottom(proxy)
                    }
                }
                .onChange(of: isWaking) { _, nowWaking in
                    if nowWaking, follow.isFollowing {
                        scrollToBottom(proxy)
                    }
                }
            }
        }
    }

    /// A deliberate keyboard focus move must not fight bottom-follow or
    /// expand the transcript's render window.
    private func scrollToKeyboardControl<ID: Hashable>(_ id: ID, proxy: ScrollViewProxy) {
        let wasFollowing = follow.isFollowing
        follow.userScrolled(leftBottom: true)
        if wasFollowing { window.pin(itemCount: items.count) }
        proxy.scrollTo(id, anchor: .center)
        // At the bottom there might be no bounds-change event after scrolling.
        DispatchQueue.main.async {
            if let distance = bottomScroller.currentBottomDistance {
                follow.observeBottomDistance(distance)
                if follow.isFollowing { window.unpin() }
            }
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        proxy.scrollTo(bottomID, anchor: .bottom)
    }

    private func syncTraceFocusState() {
        guard let focusState else { return }
        let controls = traceDisclosure.focusableControls(in: windowedItems)
        focusState.registerActivityTrace(
            ownerID: traceOwnerID,
            sessionID: sessionId,
            controls: controls
        ) { control in
            activateTraceControl(control)
        }
        registerBotLinks()
    }

    /// Registers the transcript's ordered bot links as Tab-cycle stops
    /// (issue #302), derived from the same mention data the renderer builds.
    private func registerBotLinks() {
        guard let focusState else { return }
        focusState.registerBotLinks(
            ownerID: traceOwnerID,
            sessionID: sessionId,
            links: BotLinkFocusTargets.targets(in: windowedItems, roster: botLinkRoster)
        )
    }

    private func clearTraceFocusState() {
        focusState?.unregisterActivityTrace(ownerID: traceOwnerID)
        focusState?.unregisterBotLinks(ownerID: traceOwnerID)
    }

    private func activateTraceControl(_ control: ActivityTraceControlID) {
        switch control {
        case let .group(groupID):
            withAnimation(.easeOut(duration: 0.15)) {
                traceDisclosure.toggleGroup(groupID)
            }
        case let .entry(groupID, entryID):
            for item in windowedItems {
                guard case let .activityGroup(group) = item, group.id == groupID else { continue }
                if let entry = group.entries.first(where: { $0.id == entryID }) {
                    withAnimation(.easeOut(duration: 0.15)) {
                        traceDisclosure.toggleEntry(entry, inGroup: groupID)
                    }
                }
                break
            }
        }
    }

    @ViewBuilder
    private func newMessagesButton(proxy: ScrollViewProxy) -> some View {
        if follow.hasNewMessages {
            Button {
                follow.resume()
                window.unpin()
                scrollToBottom(proxy)
            } label: {
                Label("New messages", systemImage: "arrow.down")
                    .font(.callout)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(QuietInstrumentPalette.chrome)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(QuietInstrumentPalette.line, lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
            }
            .buttonStyle(.plain)
            .foregroundStyle(QuietInstrumentPalette.ink2)
            .padding(.bottom, 12)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

struct QuietContinueTail: View {
    let action: ContinueAction
    let onActivate: () -> Void

    nonisolated static func showsButton(status: ContinueAction.Status, canActivate: Bool) -> Bool {
        status == .claiming || canActivate
    }

    var body: some View {
        HStack(spacing: 0) {
            QuietGutterTime(date: nil, dimmed: false)
            HStack(spacing: 8) {
                if Self.showsButton(status: action.status, canActivate: action.canActivate) {
                    Button("Continue", action: onActivate)
                        .disabled(!action.canActivate)
                }
                switch action.status {
                case .notSent:
                    Text("Not sent")
                case .deliveryUnknown:
                    Text("Delivery could not be confirmed")
                case .available, .claiming:
                    EmptyView()
                }
            }
            .font(.callout)
            .padding(.vertical, 4)
        }
    }
}

/// The "Show earlier messages" control at the window's head (issue #71), in
/// the design's quiet chip treatment.
private struct QuietShowEarlierButton: View {
    let hiddenCount: Int
    let onShow: () -> Void

    var body: some View {
        Button(action: onShow) {
            Label("Show earlier messages (\(hiddenCount) hidden)", systemImage: "chevron.up.2")
                .font(.system(size: 12))
                .foregroundStyle(QuietInstrumentPalette.ink3)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(QuietInstrumentPalette.hover)
                )
        }
        .buttonStyle(.plain)
        .help("Load older messages into the transcript")
    }
}

// MARK: - Rows

/// Identifiable transcript row for the main stack (issue #331): identity is
/// the session- and epoch-qualified item id, so a bumped epoch rebuilds the
/// row and its ephemeral state, and row state never crosses a session
/// boundary even when item ids collide (issue #450).
struct TranscriptRow: Identifiable {
    let sessionId: String
    let epoch: UInt64
    let index: Int
    let item: ConversationItem

    /// The row identity in one place (issues #331, #401, #450): `ForEach`
    /// identity and keyboard scroll targets both go through it, so they
    /// cannot drift apart when the qualification changes.
    static func rowID(sessionId: String, epoch: UInt64, itemID: String) -> String {
        "\(sessionId)#\(epoch)#\(itemID)"
    }

    var id: String { Self.rowID(sessionId: sessionId, epoch: epoch, itemID: item.id) }
}

/// One transcript row (issue #149): the gutter time on a fixed 64 pt column,
/// the item's bespoke body to its right. The design keeps "when" and "what"
/// in separate columns so the text never jitters.
private struct QuietTranscriptRow: View {
    @Environment(\.transcriptWorkingDirectory) private var transcriptWorkingDirectory
    let item: ConversationItem
    let gutterDimmed: Bool
    let entryDimmed: [Bool]
    let spawnLineOutcome: SubagentOutcome?
    let voiceClipPlayer: VoiceClipPlayer
    var onRetryVoiceClip: (VoiceClipItem) -> Void
    let onUndoDiscardVoiceClip: ((VoiceClipItem) -> Void)?
    let focusedVoiceClipAction: VoiceClipAction?
    /// The keyboard-focused bot link in the active transcript (issue #302);
    /// `nil` in standalone fixtures and when no link owns the Tab cycle.
    var focusedBotLink: BotLinkFocusID? = nil
    let onOpenSpawnLine: (SpawnLineItem) -> Void
    let bubbleMaxWidth: CGFloat
    @Binding var traceDisclosure: ActivityTraceDisclosureState
    var focusedTraceControl: FocusState<ActivityTraceControlID?>.Binding
    let activeTraceControl: ActivityTraceControlID?

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            QuietGutterTime(date: item.timestamp, dimmed: gutterDimmed)
            rowBody
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 28)
        }
    }

    @ViewBuilder
    private var rowBody: some View {
        switch item {
        case let .startPrompt(prompt):
            QuietStartPromptRow(text: prompt.text)
        case let .user(message):
            QuietUserBubble(text: message.text, bubbleMaxWidth: bubbleMaxWidth)
        case let .assistant(message):
            AssistantMarkdownView(
                blocks: message.blocks,
                messageID: message.id,
                linkable: message.isFinal && !message.isElided,
                sourceGuards: message.botLinkGuards,
                focusedBotLink: focusedBotLink.flatMap { $0.messageID == message.id ? $0 : nil },
                proseMaxWidth: 760,
                baseDirectory: transcriptWorkingDirectory
            )
            .padding(.vertical, 4)
        case let .activityGroup(group):
            QuietActivityGroupView(
                group: group,
                entryDimmed: entryDimmed,
                disclosure: $traceDisclosure,
                focusedControl: focusedTraceControl,
                activeControl: activeTraceControl
            )
        case let .compaction(compaction):
            QuietCompactionDivider(item: compaction)
        case let .error(error):
            QuietErrorLine(item: error)
        case let .spawnLine(spawnLine):
            QuietSpawnLineRow(
                item: spawnLine,
                status: spawnLineOutcome,
                onOpen: { onOpenSpawnLine(spawnLine) }
            )
        case let .voiceClip(clip):
            QuietVoiceClipBubble(
                clip: clip,
                player: voiceClipPlayer,
                onRetryVoiceClip: onRetryVoiceClip,
                onUndoDiscardVoiceClip: onUndoDiscardVoiceClip,
                isUndoFocused: focusedVoiceClipAction == .undoDiscard(clip.id),
                bubbleMaxWidth: bubbleMaxWidth
            )
            .id(VoiceClipAction.undoDiscard(clip.id))
        }
    }
}

/// The gutter's clock: 11 pt tabular ink-3, dimmed to ink-4 when the minute
/// repeats the previous row's, right-aligned on the fixed column with the
/// full tooltip. A different day shows the date too (issue #93).
struct QuietGutterTime: View {
    let date: Date?
    let dimmed: Bool

    var body: some View {
        Group {
            if let date {
                Text(TimestampText.clock(date))
                    .help(Text(TimestampText.tooltip(date)))
            } else {
                Text("").fixedSize()
            }
        }
        .font(.system(size: 11))
        .monospacedDigit()
        .foregroundStyle(dimmed ? QuietInstrumentPalette.ink4 : QuietInstrumentPalette.ink3)
        .lineLimit(1)
        .minimumScaleFactor(0.5)
        .frame(width: 50, alignment: .trailing)
        .padding(.trailing, 14)
        .padding(.top, 5)
    }
}

/// The collapsed session start prompt (issue #149): a quiet "session start
/// prompt" disclosure that expands the full prompt text on a code card.
private struct QuietStartPromptRow: View {
    let text: String

    @State private var isExpanded = false
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9))
                        .foregroundStyle(QuietInstrumentPalette.ink3)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    Text("session start prompt")
                        .font(.system(size: 12.5))
                        .foregroundStyle(QuietInstrumentPalette.ink3)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isHovered ? QuietInstrumentPalette.hover : Color.clear)
            )
            .onHover { isHovered = $0 }

            if isExpanded {
                Text(text)
                    .font(.system(size: 12.5))
                    .foregroundStyle(QuietInstrumentPalette.ink2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(QuietInstrumentPalette.code)
                    )
            }
        }
    }
}

/// The user message bubble (issue #149): right-aligned on the neutral stone
/// fill, the 16/16/5/16 corner radii, 72% max width.
private struct QuietUserBubble: View {
    let text: String
    let bubbleMaxWidth: CGFloat

    var body: some View {
        HStack {
            Spacer(minLength: 60)
            Text(text)
                .font(.system(size: 13.5))
                .foregroundStyle(QuietInstrumentPalette.ink)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    UnevenRoundedRectangle(
                        topLeadingRadius: 16,
                        bottomLeadingRadius: 16,
                        bottomTrailingRadius: 5,
                        topTrailingRadius: 16
                    )
                    .fill(QuietInstrumentPalette.bubble)
                )
                .frame(maxWidth: bubbleMaxWidth, alignment: .trailing)
        }
    }
}

/// A pending message bubble (issue #149): the dashed outline on transparent
/// ground, the mode pill and the delivery caption below, right-aligned like
/// a sent bubble.
private struct QuietPendingBubble: View {
    let pending: PendingMessage
    let isWorking: Bool
    let isWaking: Bool
    let bubbleMaxWidth: CGFloat

    var body: some View {
        HStack {
            Spacer(minLength: 60)
            VStack(alignment: .trailing, spacing: 3) {
                Text(pending.text)
                    .font(.system(size: 13.5))
                    .foregroundStyle(QuietInstrumentPalette.ink)
                    .opacity(0.75)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        UnevenRoundedRectangle(
                            topLeadingRadius: 16,
                            bottomLeadingRadius: 16,
                            bottomTrailingRadius: 5,
                            topTrailingRadius: 16
                        )
                        .strokeBorder(
                            QuietInstrumentPalette.ink4,
                            style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                        )
                    )
                    .frame(maxWidth: bubbleMaxWidth, alignment: .trailing)

                HStack(spacing: 6) {
                    QuietPill(text: pending.mode.label, tone: .accent)
                    Text(statusCaption)
                        .font(.system(size: 11))
                        .foregroundStyle(QuietInstrumentPalette.ink3)
                }
            }
        }
    }

    private var statusCaption: String {
        if pending.isPreparing { return "Preparing…" }
        if isWaking {
            return "waking…"
        }
        if isWorking {
            return "queued · sends when the current turn yields"
        }
        return "sending…"
    }
}

/// The compaction divider (issue #149): hairlines through the quiet caption.
private struct QuietCompactionDivider: View {
    let item: CompactionItem

    var body: some View {
        HStack(spacing: 8) {
            Rectangle()
                .fill(QuietInstrumentPalette.line)
                .frame(height: 1)
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(QuietInstrumentPalette.ink3)
                .fixedSize()
            Rectangle()
                .fill(QuietInstrumentPalette.line)
                .frame(height: 1)
        }
        .padding(.vertical, 4)
    }

    private var label: String {
        if let tokens = item.tokensBefore {
            return "\(item.label) (\(TokenCountFormat.format(tokens)))"
        }
        return item.label
    }
}

/// The short error line (issue #149): the red icon and message.
private struct QuietErrorLine: View {
    let item: ErrorItem

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 12))
            Text(item.message)
                .font(.system(size: 12.5))
                .textSelection(.enabled)
        }
        .foregroundStyle(QuietInstrumentPalette.red)
        .padding(.vertical, 2)
    }
}

/// The subagent spawn chip (issues #52, #149): the ⑂ glyph, the child name,
/// the outcome pill and the "Open ›" action on a panel card with a hairline
/// that takes the accent line while hovered.
private struct QuietSpawnLineRow: View {
    let item: SpawnLineItem
    let status: SubagentOutcome?
    let onOpen: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 8) {
                Text("⑂")
                    .foregroundStyle(QuietInstrumentPalette.accent)
                    .fontWeight(.semibold)
                Text(item.name)
                    .fontWeight(.semibold)
                    .foregroundStyle(QuietInstrumentPalette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                statusPill
                Text("Open ›")
                    .foregroundStyle(QuietInstrumentPalette.accent)
                    .fontWeight(.semibold)
            }
            .font(.system(size: 12.5))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(QuietInstrumentPalette.panel)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isHovered
                            ? QuietInstrumentPalette.accentLine
                            : QuietInstrumentPalette.line,
                        lineWidth: 1
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Show \(item.name) in the subagent panel")
    }

    @ViewBuilder
    private var statusPill: some View {
        switch status {
        case .running: QuietPill(text: "running", tone: .accent)
        case .done: QuietPill(text: "done")
        case .error: QuietPill(text: "error", tone: .red)
        case .idle: QuietPill(text: "idle")
        case .cancelled: QuietPill(text: "cancelled")
        case nil: EmptyView()
        }
    }
}

/// The voice clip bubble (issues #127, #149): the accent bubble with the
/// white play circle, the seekable 24-bar waveform and the duration stack —
/// transcription time stated as a fact, never a spinner.
private struct QuietVoiceClipBubble: View {
    let clip: VoiceClipItem
    let player: VoiceClipPlayer
    let onRetryVoiceClip: (VoiceClipItem) -> Void
    let onUndoDiscardVoiceClip: ((VoiceClipItem) -> Void)?
    let isUndoFocused: Bool
    let bubbleMaxWidth: CGFloat

    private static let barWidth: CGFloat = 3
    private static let barSpacing: CGFloat = 2
    private static let barAreaHeight: CGFloat = 26

    private var isDiscarded: Bool { clip.deliveryState == .discarded }
    private var hasUnsentAppearance: Bool { clip.isUnsent || isDiscarded }
    private var isClipLoaded: Bool { player.playingClipID == clip.id }
    private var isThisClipPlaying: Bool { isClipLoaded && player.isPlaying }

    private var playbackFraction: Double {
        guard isClipLoaded, player.duration > 0 else { return 0 }
        return min(1, max(0, player.currentTime / player.duration))
    }

    private var bubbleShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: 18,
            bottomLeadingRadius: 18,
            bottomTrailingRadius: 5,
            topTrailingRadius: 18
        )
    }

    var body: some View {
        HStack {
            Spacer(minLength: 60)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Button {
                        player.toggle(clip: clip)
                    } label: {
                        Image(systemName: isThisClipPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(hasUnsentAppearance ? Color.white : QuietInstrumentPalette.accent)
                            .frame(width: 30, height: 30)
                            .background(
                                Circle().fill(
                                    hasUnsentAppearance
                                        ? QuietInstrumentPalette.accent
                                        : Color.white.opacity(0.95)
                                )
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(isThisClipPlaying ? "Pause the clip" : "Play the clip")

                    waveform

                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 5) {
                            Text(durationLabel)
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundStyle(hasUnsentAppearance ? QuietInstrumentPalette.ink : .white)
                                .lineLimit(1)
                            if clip.isUnsent {
                                Text("Unsent")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(QuietInstrumentPalette.amber)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(QuietInstrumentPalette.amberSoft))
                                    .lineLimit(1)
                            }
                        }
                        if clip.isTranscribing || clip.canRetryTranscription {
                            VoiceClipTranscriptionStatus(
                                clip: clip,
                                retryColor: hasUnsentAppearance ? QuietInstrumentPalette.accent : Color.white,
                                onRetry: onRetryVoiceClip
                            )
                            .font(.system(size: 10))
                            .foregroundStyle(
                                hasUnsentAppearance ? QuietInstrumentPalette.ink2 : Color.white.opacity(0.7)
                            )
                        } else if let transcription = clip.transcriptionDuration {
                            Text("transcribed \(VoiceClipDurationFormat.format(transcription))")
                                .font(.system(size: 10))
                                .foregroundStyle(
                                    hasUnsentAppearance ? QuietInstrumentPalette.ink2 : Color.white.opacity(0.7)
                                )
                                .lineLimit(1)
                        }
                    }
                }

                if isDiscarded {
                    HStack(spacing: 6) {
                        QuietPill(text: "Not sent")
                        if let onUndoDiscardVoiceClip {
                            Button("Undo") { onUndoDiscardVoiceClip(clip) }
                                .buttonStyle(.borderless)
                                .foregroundStyle(QuietInstrumentPalette.accent)
                                .overlay {
                                    if isUndoFocused { VoiceClipActionFocusRing() }
                                }
                                .accessibilityLabel("Undo voice clip discard")
                                .help("Restore to Unsent without sending")
                        }
                    }
                    .font(.system(size: 11))
                    .padding(.leading, 4)
                }

                if hasUnsentAppearance,
                    let transcript = clip.transcript?.trimmingCharacters(in: .whitespacesAndNewlines),
                    !transcript.isEmpty
                {
                    Text(transcript)
                        .font(.system(size: 12.5))
                        .foregroundStyle(QuietInstrumentPalette.ink)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 4)
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 14)
            .padding(.vertical, 8)
            .background(
                bubbleShape.fill(
                    hasUnsentAppearance ? QuietInstrumentPalette.accentSoft : QuietInstrumentPalette.accent
                )
            )
            .overlay(
                bubbleShape.strokeBorder(
                    hasUnsentAppearance ? QuietInstrumentPalette.accentLine : Color.clear,
                    lineWidth: 1
                )
            )
            .frame(minWidth: 280)
            .frame(maxWidth: bubbleMaxWidth, alignment: .trailing)
        }
    }

    /// The 24-bar waveform: played bars solid, the rest dimmed;
    /// a click or short drag seeks to that fraction of the clip.
    private var waveform: some View {
        let width = CGFloat(clip.waveform.count)
            * (Self.barWidth + Self.barSpacing) - Self.barSpacing
        return HStack(alignment: .center, spacing: Self.barSpacing) {
            ForEach(clip.waveform.indices, id: \.self) { index in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(barColor(at: index))
                    .frame(width: Self.barWidth, height: 4 + 18 * CGFloat(clip.waveform[index]))
            }
        }
        .frame(width: max(width, 1), height: Self.barAreaHeight)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onEnded { value in
                    guard width > 0 else { return }
                    player.seek(clip: clip, fraction: value.location.x / width)
                }
        )
    }

    private func barColor(at index: Int) -> Color {
        let played = hasUnsentAppearance ? QuietInstrumentPalette.accent : Color.white
        let unplayed = hasUnsentAppearance ? QuietInstrumentPalette.accent.opacity(0.35) : Color.white.opacity(0.4)
        guard !clip.waveform.isEmpty else { return unplayed }
        let progress = playbackFraction * Double(clip.waveform.count)
        return Double(index) < progress ? played : unplayed
    }

    private var durationLabel: String {
        if isClipLoaded {
            return "\(VoiceClipDurationFormat.format(player.currentTime))"
                + " / \(VoiceClipDurationFormat.format(clip.duration))"
        }
        return VoiceClipDurationFormat.format(clip.duration)
    }
}

/// The working indicator row (issue #149): the spinner and the live "what
/// is running" caption between the last item and the pending bubbles.
private struct QuietWorkingIndicatorRow: View {
    let items: [ConversationItem]

    var body: some View {
        HStack(spacing: 8) {
            QuietSpinner()
            Text(label)
                .font(.system(size: 13))
                .foregroundStyle(QuietInstrumentPalette.ink2)
        }
        .padding(.top, 6)
    }

    private var label: String {
        if case let .activityGroup(group) = items.last, group.toolCount > 0 {
            return "working · \(group.summary)…"
        }
        return "working…"
    }
}

/// The collapsible activity group (issues #116, #149, #242): two independent
/// disclosure levels — the group header toggles the timed compact rows behind
/// a left hairline, and each eligible row independently toggles its own detail
/// card. Thinking rows render italic; errors render red; a running group keeps
/// its spinner in the summary.
private struct QuietActivityGroupView: View {
    let group: ActivityGroup
    var entryDimmed: [Bool] = []
    @Binding var disclosure: ActivityTraceDisclosureState
    var focusedControl: FocusState<ActivityTraceControlID?>.Binding
    let activeControl: ActivityTraceControlID?

    @State private var isHovered = false

    private var controlID: ActivityTraceControlID { .group(group.id) }
    private var isOpen: Bool { disclosure.isGroupOpen(group.id) }
    private var isFocused: Bool { activeControl == controlID }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) {
                    disclosure.toggleGroup(group.id)
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9))
                        .foregroundStyle(
                            (isHovered || isFocused)
                                ? QuietInstrumentPalette.ink2
                                : QuietInstrumentPalette.ink3
                        )
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                    summaryText
                        .font(.system(size: 12.5))
                        .foregroundStyle(QuietInstrumentPalette.ink2)
                    if group.entries.contains(where: \.isRunning) {
                        QuietSpinner()
                    }
                    if group.entries.contains(where: \.isError) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(QuietInstrumentPalette.red)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .id(controlID)
            .focusable(true)
            .focused(focusedControl, equals: controlID)
            .focusEffectDisabled()
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill((isHovered || isFocused) ? QuietInstrumentPalette.hover : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(isFocused ? QuietInstrumentPalette.accentLine : Color.clear, lineWidth: 1.5)
            )
            .onHover { isHovered = $0 }
            .accessibilityLabel(ActivityTraceAccessibility.groupLabel(for: group))
            .accessibilityValue(ActivityTraceAccessibility.disclosureValue(isExpanded: isOpen))

            if isOpen {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(group.entries.enumerated()), id: \.element.id) { index, entry in
                        QuietActivityEntryRow(
                            groupID: group.id,
                            entry: entry,
                            dimmed: index < entryDimmed.count ? entryDimmed[index] : false,
                            isExpanded: disclosure.isEntryExpanded(entry, inGroup: group.id),
                            focusedControl: focusedControl,
                            activeControl: activeControl,
                            onToggle: {
                                withAnimation(.easeOut(duration: 0.15)) {
                                    disclosure.toggleEntry(entry, inGroup: group.id)
                                }
                            }
                        )
                    }
                }
                .padding(.leading, 10)
                .padding(.vertical, 2)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(QuietInstrumentPalette.line)
                        .frame(width: 1.5)
                }
            }
        }
    }

    /// The split-cost summary (issue #116's data, the design's phrasing):
    /// `thought 4.2s · ran 3 tools (6.8s)`, with the numbers emphasized in
    /// ink on the ink-2 label.
    private var summaryText: Text {
        var parts: [Text] = []

        let thinkingCount = group.entries.filter { entry in
            if case .thinking = entry.kind { return true }
            return false
        }.count
        if thinkingCount > 0 {
            var part = Text("thought ")
            if let thinkingDuration = group.thinkingDuration {
                part = part + Text(DurationFormat.format(thinkingDuration))
                    .fontWeight(.medium)
                    .foregroundStyle(QuietInstrumentPalette.ink)
            }
            parts.append(part)
        }

        if group.toolCount > 0 {
            var part = Text("ran ") +
                Text(group.toolCount == 1 ? "1 tool" : "\(group.toolCount) tools")
                .fontWeight(.medium)
                .foregroundStyle(QuietInstrumentPalette.ink)
            if let toolDuration = group.completeToolDuration {
                part = part + Text(" (\(DurationFormat.format(toolDuration)))")
            }
            parts.append(part)
        }

        var subagentReplies = 0
        var agentMessages = 0
        var heartbeats = 0
        var other = 0
        for entry in group.entries {
            switch entry.kind {
            case .toolCall, .thinking: break
            case .subagentReply: subagentReplies += 1
            case .agentMessage: agentMessages += 1
            case .heartbeat: heartbeats += 1
            case .other: other += 1
            }
        }
        if subagentReplies > 0 {
            parts.append(Text(subagentReplies == 1 ? "1 subagent reply" : "\(subagentReplies) subagent replies"))
        }
        if agentMessages > 0 {
            parts.append(Text(agentMessages == 1 ? "1 agent message" : "\(agentMessages) agent messages"))
        }
        if heartbeats > 0 {
            parts.append(Text(heartbeats == 1 ? "1 heartbeat" : "\(heartbeats) heartbeats"))
        }
        if other > 0 {
            parts.append(Text(other == 1 ? "1 event" : "\(other) events"))
        }

        guard !parts.isEmpty else { return Text("ran 0 tools") }
        let separator = Text(" · ").foregroundStyle(QuietInstrumentPalette.ink4)
        var result = parts.removeFirst()
        for part in parts {
            result = result + separator + part
        }
        return result
    }
}

/// One activity row inside an open group (issues #149, #242): the seconds-level
/// gutter time, the leading kind glyph, the single-line summary title, the
/// trailing duration and a fixed-width trailing disclosure chevron. Eligible
/// rows toggle their own sibling detail card below; finished empty rows stay
/// inert while reserving the chevron slot so durations stay aligned.
private struct QuietActivityEntryRow: View {
    /// Aligns the sibling detail card to the title column:
    /// leading padding (4) + gutter (48) + spacing (6) + glyph (18) + spacing (6).
    private static let detailIndent: CGFloat = 82

    let groupID: String
    let entry: ActivityEntry
    let dimmed: Bool
    let isExpanded: Bool
    var focusedControl: FocusState<ActivityTraceControlID?>.Binding
    let activeControl: ActivityTraceControlID?
    let onToggle: () -> Void

    @State private var isHovered = false

    private var canExpand: Bool { ActivityTraceDisclosureState.canExpand(entry) }
    private var controlID: ActivityTraceControlID { .entry(groupID: groupID, entryID: entry.id) }
    private var isFocused: Bool { canExpand && activeControl == controlID }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if canExpand {
                Button(action: onToggle) {
                    rowHeaderContent
                }
                .buttonStyle(.plain)
                .id(controlID)
                .focusable(true)
                .focused(focusedControl, equals: controlID)
                .focusEffectDisabled()
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(rowBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(isFocused ? QuietInstrumentPalette.accentLine : Color.clear, lineWidth: 1.5)
                )
                .onHover { isHovered = $0 }
                .accessibilityLabel(ActivityTraceAccessibility.entryLabel(for: entry))
                .accessibilityValue(ActivityTraceAccessibility.disclosureValue(isExpanded: isExpanded))
            } else {
                rowHeaderContent
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(ActivityTraceAccessibility.entryLabel(for: entry))
            }

            if isExpanded {
                detailCard
                    .padding(.leading, Self.detailIndent)
            }
        }
    }

    private var rowHeaderContent: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            gutter
            Text(Self.glyph(for: entry.kind))
                .font(.system(size: 11))
                .foregroundStyle(QuietInstrumentPalette.ink3)
                .frame(width: 18)
            if entry.isRunning {
                QuietSpinner()
                    .padding(.trailing, 2)
            }
            Text(entry.title)
                .font(.system(size: 12.5))
                .italic(isThinking)
                .foregroundStyle(
                    entry.isError ? QuietInstrumentPalette.red : QuietInstrumentPalette.ink2
                )
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            durationText
            trailingChevron
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var rowBackground: Color {
        if isExpanded {
            return isHovered ? QuietInstrumentPalette.chip : QuietInstrumentPalette.hover
        }
        if isHovered || isFocused {
            return QuietInstrumentPalette.hover
        }
        return .clear
    }

    @ViewBuilder
    private var trailingChevron: some View {
        if canExpand {
            Image(systemName: "chevron.right")
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(
                    (isHovered || isExpanded || isFocused)
                        ? QuietInstrumentPalette.ink2
                        : QuietInstrumentPalette.ink3
                )
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                .frame(width: 14, alignment: .center)
        } else {
            Color.clear
                .frame(width: 14, height: 12)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var gutter: some View {
        if let timestamp = entry.timestamp {
            Text(timestamp.formatted(.dateTime.hour().minute().second()))
                .font(.system(size: 10.5))
                .monospacedDigit()
                .foregroundStyle(dimmed ? QuietInstrumentPalette.ink4 : QuietInstrumentPalette.ink3)
                .lineLimit(1)
                .frame(width: 48, alignment: .trailing)
                .help(Text(TimestampText.tooltip(timestamp)))
        } else {
            Text("").fixedSize().frame(width: 48)
        }
    }

    @ViewBuilder
    private var durationText: some View {
        if entry.isRunning {
            Text("…")
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(QuietInstrumentPalette.ink3)
        } else if let duration = entry.duration {
            Text(DurationFormat.format(duration))
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(QuietInstrumentPalette.ink3)
        }
    }

    private var isThinking: Bool {
        if case .thinking = entry.kind { return true }
        return false
    }

    /// The selectable detail card rendered as a sibling outside the row button,
    /// so clicking or dragging to select text never toggles the row.
    private var detailCard: some View {
        Group {
            if !ActivityTraceDisclosureState.hasDetail(entry) {
                if entry.isRunning {
                    HStack(spacing: 6) {
                        QuietSpinner(size: 10)
                        Text("Running…")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(QuietInstrumentPalette.ink3)
                    }
                } else {
                    Text("(no detail)")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(QuietInstrumentPalette.ink3)
                }
            } else {
                Text(entry.detail)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(QuietInstrumentPalette.ink2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(QuietInstrumentPalette.code)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(QuietInstrumentPalette.line2, lineWidth: 1)
        )
    }

    /// The kind glyph on the row's icon column: thinking ✦, tools ⌘,
    /// subagent replies ⑂, agent messages ✉, heartbeats ♥, other •.
    private static func glyph(for kind: ActivityEntry.Kind) -> String {
        switch kind {
        case .thinking: return "✦"
        case .toolCall: return "⌘"
        case .subagentReply: return "⑂"
        case .agentMessage: return "✉"
        case .heartbeat: return "♥"
        case .other: return "•"
        }
    }
}

/// A dismissible notice above the current conversation.
struct ChildFallbackNoticeView: View {
    let notice: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(QuietInstrumentPalette.amber)
                .font(.caption)
            Text(notice)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer()
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
            }
            .accessibilityLabel("Dismiss")
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(QuietInstrumentPalette.amber.opacity(0.08))
    }
}
