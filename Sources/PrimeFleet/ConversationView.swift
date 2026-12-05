import FleetCore
import SwiftUI

/// Right pane: live conversation view and multi-line input bar for the selected
/// sidebar row (bot or session; product.md P1, P5, P6).
struct ConversationView: View {
    let viewModel: FleetViewModel
    /// The app-level shared single-clip voice player (issue #131, hoisted
    /// from the transcript list's `@State` per issue #127), passed to the
    /// transcript and the subagent child view so playback survives view-tree
    /// refreshes.
    let voiceClipPlayer: VoiceClipPlayer
    /// The window's shared keyboard-focus binding (issue #94), forwarded to
    /// the input bar so `Esc` can hand focus back to the sidebar.
    var composerFocus: FocusState<AppFocusTarget?>.Binding
    /// Whether the composer's inline popover is open, forwarded from the
    /// input bar to the window's Tab-cycle key monitor (issue #119).
    var composerPopoverOpen: Binding<Bool>
    /// Whether the mic/stop button owns the window's Tab-cycle focus
    /// (issue #123), forwarded to the input bar so the accent focus ring is
    /// driven by the same live `WindowFocusState` the Space/Return handler
    /// reads — the ring and the key handling can never disagree.
    var isVoiceButtonFocused: Bool
    /// The active skin's tokens (issue #133): status colors and surfaces.
    @Environment(\.fleetSkin) private var skin

    var body: some View {
        if viewModel.isViewingSubagentChild {
            // Issue #51: the main pane follows the tree selection; a child
            // replaces the root conversation until the user goes back
            // (breadcrumb click, Cmd+[, or selecting the root in the panel).
            SubagentChildView(viewModel: viewModel, voiceClipPlayer: voiceClipPlayer)
        } else if let entry = viewModel.selectedEntry {
            VStack(spacing: 0) {
                if let notice = viewModel.childViewNotice {
                    ChildFallbackNoticeView(notice: notice) {
                        viewModel.clearChildViewNotice()
                    }
                    SkinHairline()
                }
                ConversationHeaderSlot(
                    entry: entry,
                    isWorking: viewModel.isSelectedEntryWorking,
                    isWaking: viewModel.isWaking(entry.key),
                    connectionState: viewModel.connectionState,
                    isDemoMode: viewModel.isDemoMode,
                    modelName: entry.status?.modelName
                )
                contentBody(for: entry)
                // Issue #143: Atmospheric Precision's composer is a floating
                // card over the canvas, so it takes no flush top rule; the
                // other skins keep the divider above the input bar.
                if skin.id != .atmosphericPrecision {
                    SkinHairline()
                }
                InputBarView(
                    viewModel: viewModel,
                    entry: entry,
                    composerFocus: composerFocus,
                    composerPopoverOpen: composerPopoverOpen,
                    isVoiceButtonFocused: isVoiceButtonFocused
                )
            }
            // The conversation pane's canvas (issue #136): Classic keeps it
            // transparent over the window chrome; a skin paints the whole
            // pane, so the header, banners and input-bar margins share the
            // transcript's surface.
            .background(skin.conversationBackground)
        } else {
            ContentUnavailableView("Nothing selected", systemImage: "message")
        }
    }

    @ViewBuilder
    private func contentBody(for entry: SidebarEntry) -> some View {
        // The merged transcript (issue #127): the conversation projection
        // with this row's voice clips interleaved chronologically.
        let items = viewModel.conversationItems
        let pending = viewModel.pendingMessages(for: entry.key)
        let isWaking = viewModel.isWaking(entry.key)
        let isDwelling = viewModel.isDwellingWake(entry.key)

        switch viewModel.connectionState {
        case .none:
            ContentUnavailableView("Nothing selected", systemImage: "message")

        case .offline where items.isEmpty && pending.isEmpty && isWaking:
            // The dwell elapsed (or a send woke the row): the wake is running.
            VStack(spacing: 10) {
                ProgressView()
                Text("Waking \(entry.displayName)…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .offline where items.isEmpty && pending.isEmpty && isDwelling:
            // The user is staying on this offline row: it wakes itself after
            // the dwell (issue #83), and the remaining seconds count down
            // live: "Waking in 3 s…" → "Waking in 2 s…" → "Waking in 1 s…",
            // then the wake state's "Waking…" takes over (issue #97).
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
                // The dwell's wake failed (issue #83): the error stays until
                // the user retries or reselects the row; no auto-retry.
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
                ProgressView()
                Text("Attaching to \(entry.displayName)…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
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
                ConversationTranscriptList(
                    entryName: entry.displayName,
                    sessionId: entry.sessionId,
                    items: items,
                    itemsRevision: viewModel.conversationItemsRevision,
                    pendingMessages: pending,
                    isWorking: viewModel.isSelectedEntryWorking,
                    isWaking: isWaking,
                    voiceClipPlayer: voiceClipPlayer,
                    spawnLineStatus: viewModel.subagentOutcome(forSpawnLine:),
                    onOpenSpawnLine: viewModel.openSpawnLine
                )
            }
        }
    }

    @ViewBuilder
    private var statusBanner: some View {
        switch viewModel.connectionState {
        case let .reconnecting(message):
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.mini)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(skin.statusWarning.opacity(0.1))
            SkinHairline()

        case let .error(reason):
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(skin.statusWarning)
                    .font(.caption)
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button("Retry") {
                    viewModel.retryAttach()
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(skin.statusWarning.opacity(0.1))
            SkinHairline()

        default:
            EmptyView()
        }
    }
}

/// Transcript list with follow-at-bottom behaviour (issue #35): new output
/// auto-scrolls only while the user is following. Only an explicit user scroll
/// away from the bottom stops following; geometry changes from programmatic
/// scrolls or lazy layout never do. Scrolled up to read history, the position
/// stays, a "New messages" button appears, and following resumes on click, on
/// scrolling back to the bottom, on send, or when another row/session is
/// selected. Internal (not private): the subagent child view reuses it for
/// the read-only child transcript (issue #51).
struct ConversationTranscriptList: View {
    @Environment(\.fleetSkin) private var skin
    let entryName: String
    let sessionId: String
    let items: [ConversationItem]
    /// Monotonic revision of `items` (issue #71): observed instead of the
    /// whole array, so a change costs one integer compare, not a full
    /// item-by-item diff of a multi-thousand-item transcript.
    var itemsRevision: UInt64 = 0
    let pendingMessages: [PendingMessage]
    let isWorking: Bool
    let isWaking: Bool
    /// The shared single-clip player of this transcript's voice clip
    /// bubbles (issue #127), owned at app level since issue #131 so
    /// playback survives view-tree refreshes and future skin switches.
    var voiceClipPlayer: VoiceClipPlayer
    /// Issue #52: a spawn line's status from the tree model (one source) and
    /// its Open action. Defaults render the line without status and without
    /// a working Open (kept for any call site that has no tree at hand).
    var spawnLineStatus: (SpawnLineItem) -> SubagentOutcome? = { _ in nil }
    var onOpenSpawnLine: (SpawnLineItem) -> Void = { _ in }

    /// Pure follow/at-bottom state (see `ConversationFollowState`).
    @State private var follow = ConversationFollowState()

    /// Issue #90: handle for scrolling the attached scroll view to its
    /// measured bottom; `ScrollViewProxy.scrollTo` alone lands on estimated
    /// lazy-row heights and stops short of the true bottom.
    @State private var bottomScroller = TranscriptBottomScroller()

    /// Issue #71: only a tail window of the transcript is mounted in the lazy
    /// stack; a multi-thousand-item session otherwise keeps SwiftUI's lazy
    /// layout working over the whole transcript on every change. Ids stay
    /// stable, so growing the window prepends rows without moving anything
    /// already on screen. Issue #73: while the user is not following, the
    /// window start is pinned, so newly committed items never unmount the
    /// row being read; switching sessions resets the window.
    @State private var window = TranscriptWindowState()

    /// Tail snapshot of the previously observed revision (issue #71): whether
    /// the last change touched the tail is decided from this O(1) snapshot
    /// instead of diffing whole item arrays (#62 semantics preserved).
    @State private var previousTailItem: ConversationItem?
    @State private var previousItemCount = 0
    private let bottomID = "conversation-bottom-anchor"

    private var windowedItems: ArraySlice<ConversationItem> {
        window.windowedItems(items)
    }

    /// Snapshot the current tail as the baseline for the next revision.
    private func recordTailBaseline() {
        previousTailItem = items.last
        previousItemCount = items.count
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Issue #113: eager `VStack`, not `LazyVStack` — on macOS 26
                // the lazy prefetch machinery over dynamic-height rows with
                // frequent streaming updates can enter a non-converging
                // layout loop (100% CPU, runaway memory). The tail window
                // keeps the mounted row count small enough to lay out eagerly.
                VStack(alignment: .leading, spacing: 14) {
                    if items.isEmpty && pendingMessages.isEmpty && !isWorking && !isWaking {
                        Text("No messages in this session yet.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.top, 24)
                    }

                    // Issue #71: the head of a very long transcript stays in
                    // the model but is not mounted; the button grows the
                    // window (ids stay stable, so nothing on screen moves).
                    if window.hiddenCount(itemCount: items.count) > 0 {
                        ShowEarlierMessagesButton(
                            hiddenCount: window.hiddenCount(itemCount: items.count)
                        ) {
                            window.revealEarlier(itemCount: items.count)
                        }
                        .padding(.bottom, 6)
                    }

                    // Issue #76: same-minute dimming comes from one O(n)
                    // pass over the mounted window — never the whole session
                    // (#71/#72).
                    let timestampLayout = TranscriptTimestamps.layout(for: windowedItems)
                    // Issue #113: the row takes a precomputed spawn-line
                    // outcome (not the status closure) and is `Equatable`,
                    // so a streaming delta to the tail re-bodies only the
                    // changed row, never the whole mounted window.
                    ForEach(Array(windowedItems.enumerated()), id: \.element.id) { index, item in
                        let spawnLineOutcome: SubagentOutcome?
                        if case let .spawnLine(spawn) = item {
                            spawnLineOutcome = spawnLineStatus(spawn)
                        } else {
                            spawnLineOutcome = nil
                        }
                        return ConversationItemRow(
                            item: item,
                            gutterDimmed: timestampLayout.itemDimmed[index],
                            entryDimmed: timestampLayout.entryDimmed[index],
                            spawnLineOutcome: spawnLineOutcome,
                            voiceClipPlayer: voiceClipPlayer,
                            onOpenSpawnLine: onOpenSpawnLine
                        )
                        .equatable()
                    }

                    if isWorking {
                        WorkingIndicatorRow(items: items)
                    }

                    ForEach(pendingMessages) { pending in
                        PendingMessageBubble(
                            pending: pending,
                            isWorking: isWorking,
                            isWaking: isWaking
                        )
                    }

                    // Bottom anchor and bottom inset: keeping the inset inside
                    // the anchor lets `scrollTo(bottomID, anchor: .bottom)`
                    // land at the true bottom of the scroll view's document
                    // bounds (`bottomDistance == 0`).
                    Color.clear
                        .frame(height: 16)
                        .id(bottomID)
                }
                // Issue #143: the studio reading columns — Atmospheric
                // Precision centers a 740 pt column and Quiet Instrument a
                // 680 pt column inside the full-width scroll document, so
                // the scroll bar keeps its place at the window edge while
                // the transcript reads like a centered page.
                .modifier(TranscriptReadingColumn())
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .background(
                    TranscriptScrollObserver(
                        onUserScroll: { distance, movedUp in
                            let wasFollowing = follow.isFollowing
                            follow.handleUserScroll(bottomDistance: distance, movedUp: movedUp)
                            // Issue #73: leaving the bottom pins the window
                            // start where it is, so items committed later
                            // extend the transcript below the window instead
                            // of sliding it forward under the reading
                            // position. Back at the bottom, the window
                            // re-anchors itself to the tail.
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
                            // Issue #90: while following, layout drift (lazy
                            // rows measuring their real heights after a
                            // programmatic scrollTo, content growth, window
                            // resize) must re-anchor to the true bottom; the
                            // first scrollTo alone lands on estimated row
                            // heights and stops short, and repeating it lands
                            // on the same estimate again. The measured bottom
                            // of the document view's real bounds converges.
                            // Never while the user's own scroll gesture is in
                            // flight. Issue #105: the request is bounded (at
                            // most `maxConsecutiveReAnchors` drifts in a row)
                            // and the scheduled scroll is coalesced and
                            // re-entrancy-guarded, so a scroll target that
                            // cannot converge never loops at 100% CPU.
                            if follow.requestReAnchorAfterLayoutChange(
                                bottomDistance: distance,
                                userScrollActive: userScrollActive
                            ) {
                                bottomScroller.scheduleScrollToMeasuredBottom()
                            }
                        },
                        bottomScroller: bottomScroller
                    )
                )
            }
            .overlay(alignment: .bottom) {
                newMessagesButton(proxy: proxy)
            }
            .animation(.easeOut(duration: 0.2), value: follow.hasNewMessages)
            // The conversation pane's surface (issue #133): Classic keeps it
            // transparent over the window chrome; a skin paints it here.
            .background(skin.conversationBackground)
            .onAppear {
                follow.resume()
                scrollToBottom(proxy)
                recordTailBaseline()
            }
            .onChange(of: sessionId) { _, _ in
                // Selecting another bot/session jumps to the bottom as
                // before, and the render window starts over: a window grown
                // in the previous long session must not mount every item of
                // the next one (issue #73).
                window.reset()
                follow.resume()
                scrollToBottom(proxy)
                recordTailBaseline()
            }
            .onChange(of: itemsRevision) { _, _ in
                // Issue #71: the revision replaces the whole-array `items`
                // compare (a full item-by-item diff per change). While
                // following, any change keeps the view pinned to the bottom.
                // While the user reads history, only content that changed the
                // tail (a new item, or new output in the last one) raises the
                // "New messages" button — a mid-history item edit does not
                // (#62); that decision uses the O(1) tail snapshot.
                let tailChanged = items.count != previousItemCount || items.last != previousTailItem
                recordTailBaseline()
                if tailChanged || follow.isFollowing {
                    if follow.contentArrived() {
                        scrollToBottom(proxy)
                    }
                }
            }
            .onChange(of: pendingMessages.count) { oldCount, newCount in
                if newCount > oldCount {
                    // The user just sent a message: jump to the bottom and
                    // follow the tail again (the window re-anchors).
                    follow.resume()
                    window.unpin()
                    scrollToBottom(proxy)
                }
            }
            .onChange(of: isWorking) { _, nowWorking in
                // The working/waking indicator is not a message: it keeps a
                // following view pinned, but never raises the "New messages"
                // button while the user reads history (#62).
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

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        // Unanimated: animated scrollTo can land short under rapid bursts and
        // leave the bottom anchor offscreen.
        proxy.scrollTo(bottomID, anchor: .bottom)
    }

    /// Small floating button shown when content arrived while the user was
    /// scrolled up (issue #35); clicking it jumps to the bottom and resumes
    /// following.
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
                    .background(.regularMaterial, in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(Color.primary.opacity(0.15))
                    )
                    .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
            }
            .buttonStyle(.plain)
            .padding(.bottom, 12)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// The transcript's reading column (issue #143): Atmospheric Precision and
/// Quiet Instrument center their transcript stacks in a fixed reading
/// column (740 pt / 680 pt) inside the full-width scroll document — the
/// column centers, the scroll bar stays at the window edge. Classic, Field
/// Index and Ember & Graphite keep the full pane width.
private struct TranscriptReadingColumn: ViewModifier {
    @Environment(\.fleetSkin) private var skin

    func body(content: Content) -> some View {
        switch skin.id {
        case .atmosphericPrecision:
            content
                .frame(maxWidth: 740)
                .frame(maxWidth: .infinity, alignment: .center)
        case .quietInstrument:
            content
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity, alignment: .center)
        case .classic, .fieldIndex, .emberGraphite:
            content
        }
    }
}

/// Issue #71: grows the transcript's render window. Shown while earlier
/// items exist above the window.
private struct ShowEarlierMessagesButton: View {
    let hiddenCount: Int
    let onShow: () -> Void

    var body: some View {
        Button(action: onShow) {
            Label(
                "Show earlier messages (\(hiddenCount) hidden)",
                systemImage: "chevron.up.2"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .help("Load older messages into the transcript")
    }
}

private struct PendingMessageBubble: View {
    @Environment(\.fleetSkin) private var skin
    let pending: PendingMessage
    let isWorking: Bool
    let isWaking: Bool

    var body: some View {
        HStack {
            Spacer(minLength: 60)
            VStack(alignment: .trailing, spacing: 3) {
                Text(pending.text)
                    .textSelection(.enabled)
                    // Pending drafts render on a light translucent surface
                    // with a dashed border (not the skin's solid user-bubble
                    // fill), so the text stays primary: a skin whose
                    // userBubbleText is white (Atmospheric Precision light)
                    // would be invisible here.
                    .foregroundStyle(.primary)
                    .padding(.horizontal, skin.bubbleHorizontalPadding)
                    .padding(.vertical, skin.bubbleVerticalPadding)
                    .background(
                        skin.accent.opacity(0.09),
                        in: RoundedRectangle(cornerRadius: skin.messageCornerRadius)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: skin.messageCornerRadius)
                            .strokeBorder(
                                skin.accent.opacity(0.35),
                                style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                            )
                    )
                    .fixedSize(horizontal: false, vertical: true)

                // Small tag naming the mode this message was sent with, shown
                // until the daemon delivers it (#43).
                HStack(spacing: 4) {
                    Text(pending.mode.label)
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                    ProgressView()
                        .controlSize(.mini)
                    Text(statusCaption)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var statusCaption: String {
        if isWaking {
            return "waking…"
        }
        if isWorking {
            return "queued"
        }
        return "sending…"
    }
}

private struct ConversationItemRow: View, Equatable {
    /// The active skin (issue #141): read here (and in the subviews) from
    /// the environment, never stored — the environment is not part of the
    /// `Equatable` fast path, so a skin switch re-bodies the row while a
    /// streaming delta still only re-bodies the changed row.
    @Environment(\.fleetSkin) private var skin
    let item: ConversationItem
    /// Issue #76: whether the item's gutter time repeats the previous row's
    /// minute (rendered dimmer).
    let gutterDimmed: Bool
    /// Issue #76: one dimmed flag per activity entry of this item.
    let entryDimmed: [Bool]
    /// Issue #113: precomputed at the `ForEach` call site (the status
    /// closure itself is not equatable, so it must not live here).
    let spawnLineOutcome: SubagentOutcome?
    /// The transcript's shared single-clip player (issue #127). Not
    /// compared in `==`: it is the same reference for every row and the
    /// bubble observes it directly, so a playback tick re-renders only the
    /// playing bubble, never the whole window.
    let voiceClipPlayer: VoiceClipPlayer
    /// Not compared in `==`: an action closure changes nothing the row
    /// renders.
    let onOpenSpawnLine: (SpawnLineItem) -> Void

    /// `Equatable`'s requirement is nonisolated; every compared property is
    /// an immutable `Sendable` value, so it can be read from any isolation
    /// domain (the `View` conformance makes the struct main-actor isolated).
    nonisolated static func == (lhs: ConversationItemRow, rhs: ConversationItemRow) -> Bool {
        lhs.item == rhs.item
            && lhs.gutterDimmed == rhs.gutterDimmed
            && lhs.entryDimmed == rhs.entryDimmed
            && lhs.spawnLineOutcome == rhs.spawnLineOutcome
    }

    var body: some View {
        // Design A (issue #76): a narrow left gutter with the item's own
        // time, aligned to its first line; the gutter carries the hover
        // tooltip. Field Index (issue #141) rules the ledger off with a
        // subtle vertical hairline between the timestamp column and the
        // transcript body.
        HStack(alignment: .top, spacing: 8) {
            GutterTimeView(date: item.timestamp, dimmed: gutterDimmed)
            if skin.id == .fieldIndex {
                Rectangle()
                    .fill(skin.hairlineColor.opacity(0.55))
                    .frame(width: skin.hairlineWidth)
            }
            rowContent
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var rowContent: some View {
        switch item {
        case let .startPrompt(prompt):
            StartPromptRow(item: prompt)
        case let .user(message):
            UserMessageBubble(item: message)
        case let .assistant(message):
            AssistantMessageView(item: message)
        case let .activityGroup(group):
            ActivityGroupView(
                group: group,
                entryDimmed: entryDimmed
            )
        case let .compaction(compaction):
            CompactionDividerView(item: compaction)
        case let .error(error):
            ErrorLineView(item: error)
        case let .spawnLine(spawnLine):
            SpawnLineRow(
                item: spawnLine,
                status: spawnLineOutcome,
                onOpen: onOpenSpawnLine,
                timeTooltip: spawnLine.timestamp.map(TimestampText.tooltip)
            )
        case let .voiceClip(clip):
            VoiceClipBubbleView(clip: clip, player: voiceClipPlayer)
        }
    }
}

/// The narrow left gutter's `HH:MM` (design A, issue #76): ~10 pt, tertiary
/// label color, dimmed further (quaternary) when the minute repeats the
/// previous row's; right-aligned in a fixed-width column so every row's
/// time lines up, with the hover tooltip. A timestamp on a different day
/// also shows its date (issue #93): the label stays on one line, scaling
/// down to fit the fixed column instead of clipping or wrapping.
private struct GutterTimeView: View {
    @Environment(\.fleetSkin) private var skin
    let date: Date?
    let dimmed: Bool

    var body: some View {
        Group {
            if let date {
                Text(TimestampText.clock(date))
                    .help(Text(TimestampText.tooltip(date)))
            } else {
                // Keep the column width for items without a timestamp.
                Text("")
            }
        }
        .font(.system(size: skin.timestampFontSize))
        .monospacedDigit()
        .foregroundStyle(dimmed ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.tertiary))
        .lineLimit(1)
        .minimumScaleFactor(0.5)
        .frame(width: skin.timestampGutterWidth, alignment: .trailing)
        .padding(.top, 5)
    }
}

/// One subagent spawn line (issue #52): `⑂ name · status · Open ›`. The
/// status comes from the tree model (`nil` while the roster does not list
/// the child yet); `Open ›` selects the child in the tree — the same action
/// as clicking its tree row — and is disabled while there is no node to
/// select. No live duration.
private struct SpawnLineRow: View {
    @Environment(\.fleetSkin) private var skin
    let item: SpawnLineItem
    let status: SubagentOutcome?
    let onOpen: (SpawnLineItem) -> Void
    /// Issue #76: the line's exact time, appended to the Open tooltip when
    /// the anchoring event carried a timestamp.
    var timeTooltip: String?

    var body: some View {
        Button {
            onOpen(item)
        } label: {
            HStack(spacing: 6) {
                Text("⑂ \(item.name)")
                    .lineLimit(1)
                    // Long worker names keep head and tail, like the tree.
                    .truncationMode(.middle)
                if let status {
                    Text("·")
                    Text(Self.statusLabel(status))
                        .foregroundStyle(status == .error ? skin.statusError : Color.secondary)
                }
                Spacer(minLength: 8)
                Text("Open ›")
                    .foregroundStyle(
                        status == nil
                            ? AnyShapeStyle(Color.primary.opacity(0.35))
                            : AnyShapeStyle(skin.accent)
                    )
            }
            .font(.callout)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(status == nil)
        .help(helpText)
    }

    private var helpText: String {
        var text = status == nil
            ? "Subagent not listed in the roster yet"
            : "Open \(item.name)"
        if let timeTooltip {
            text += " · \(timeTooltip)"
        }
        return text
    }

    static func statusLabel(_ status: SubagentOutcome) -> String {
        switch status {
        case .running: return "running"
        case .idle: return "idle"
        case .done: return "done"
        case .cancelled: return "cancelled"
        case .error: return "error"
        }
    }
}

private struct StartPromptRow: View {
    let item: UserMessageItem
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("session start prompt")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)

            if isExpanded {
                Text(item.text)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }
}

private struct UserMessageBubble: View {
    @Environment(\.fleetSkin) private var skin
    let item: UserMessageItem

    var body: some View {
        // Issue #143: the studio user turns. Classic and Field Index keep
        // the shared right-aligned bubble (Field Index with its ledger
        // chrome); Atmospheric Precision takes the solid cobalt pill, Quiet
        // Instrument the bubble-free editorial quote block, and Ember &
        // Graphite the terminal-prompt box.
        switch skin.id {
        case .classic, .fieldIndex:
            classicBody
        case .atmosphericPrecision:
            atmosphericBody
        case .quietInstrument:
            quietQuoteBody
        case .emberGraphite:
            emberPromptBody
        }
    }

    /// The shared right-aligned bubble (unchanged): Field Index renders its
    /// monospaced `YOU` eyebrow and asymmetric sage ledger corners on top
    /// of it (issue #141).
    private var classicBody: some View {
        HStack {
            Spacer(minLength: 60)
            VStack(alignment: .trailing, spacing: 3) {
                if skin.id == .fieldIndex {
                    Text("YOU")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .tracking(1.0)
                        .foregroundStyle(FieldIndexPalette.mutedSage)
                }
                Text(item.text)
                    .textSelection(.enabled)
                    .foregroundStyle(skin.userBubbleText)
                    .padding(.horizontal, skin.bubbleHorizontalPadding)
                    .padding(.vertical, skin.bubbleVerticalPadding)
                    .background(bubbleShape)
                    .overlay(bubbleBorder)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// The solid vivid cobalt pill (issue #143): right-aligned, generous
    /// 18 pt corners, crisp white text and a subtle cobalt shadow.
    private var atmosphericBody: some View {
        HStack {
            Spacer(minLength: 60)
            Text(item.text)
                .textSelection(.enabled)
                .foregroundStyle(skin.userBubbleText)
                .padding(.horizontal, skin.bubbleHorizontalPadding + 2)
                .padding(.vertical, skin.bubbleVerticalPadding + 2)
                .background(
                    skin.userBubbleFill,
                    in: RoundedRectangle(cornerRadius: skin.messageCornerRadius, style: .continuous)
                )
                .shadow(color: skin.accent.opacity(0.28), radius: 6, y: 2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The bubble-free editorial quote block (issue #143): left-aligned and
    /// full-width on the quiet stone wash (`#F3F3F7` / `#22232C`) with a
    /// crisp 2.5 pt left iris-indigo vertical rule — not a chat bubble.
    private var quietQuoteBody: some View {
        Text(item.text)
            .textSelection(.enabled)
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                skin.userBubbleFill,
                in: RoundedRectangle(cornerRadius: skin.messageCornerRadius, style: .continuous)
            )
            .overlay(alignment: .leading) {
                RoundedRectangle(cornerRadius: 1.25, style: .continuous)
                    .fill(skin.accent)
                    .frame(width: 2.5)
                    .padding(.vertical, 6)
            }
    }

    /// The terminal-prompt box (issue #143): left-aligned and full-width, a
    /// sharp 4 pt warm ember-tinted surface with a 3 pt left ember accent
    /// bar and a monospaced `> USER` prefix header.
    private var emberPromptBody: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("> USER")
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .tracking(1.0)
                .foregroundStyle(skin.accent)
            Text(item.text)
                .textSelection(.enabled)
                .foregroundStyle(.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    skin.userBubbleFill,
                    in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                )
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(skin.accent)
                        .frame(width: 3)
                }
        }
    }

    /// The bubble's fill shape: the skin's symmetric rounded rectangle, or
    /// Field Index's asymmetric ledger corners (issue #141) — a flat
    /// bottom-right corner where the turn meets the paper. `AnyShape`
    /// because the two skins' shapes are different concrete types.
    private var bubbleShape: AnyShape {
        if skin.id == .fieldIndex {
            AnyShape(
                UnevenRoundedRectangle(
                    topLeadingRadius: 11,
                    bottomLeadingRadius: 11,
                    bottomTrailingRadius: 3,
                    topTrailingRadius: 11,
                    style: .continuous
                )
            )
        } else {
            AnyShape(RoundedRectangle(cornerRadius: skin.messageCornerRadius))
        }
    }

    /// Field Index's subtle 1 pt moss bubble border (issue #141); the other
    /// skins keep their borderless fill.
    @ViewBuilder
    private var bubbleBorder: some View {
        if skin.id == .fieldIndex {
            UnevenRoundedRectangle(
                topLeadingRadius: 11,
                bottomLeadingRadius: 11,
                bottomTrailingRadius: 3,
                topTrailingRadius: 11,
                style: .continuous
            )
            .strokeBorder(FieldIndexPalette.userBubbleBorder, lineWidth: 1)
        }
    }
}

/// One playable voice clip bubble (issue #127): right-aligned like a user
/// message, with a Play/Pause button, an interactive waveform (clicking a
/// position seeks there), the clip duration (`0:03 / 0:08` while a position
/// is loaded), and — once transcription finished — a compact muted
/// `transcribed 1.4s` caption. Transcription itself is silent background
/// work: the bubble never shows any "Transcribing…" text.
private struct VoiceClipBubbleView: View {
    @Environment(\.fleetSkin) private var skin
    let clip: VoiceClipItem
    let player: VoiceClipPlayer

    private static let barWidth: CGFloat = 3
    private static let barSpacing: CGFloat = 2
    private static let barAreaHeight: CGFloat = 26

    private var isClipLoaded: Bool {
        player.playingClipID == clip.id
    }

    private var isThisClipPlaying: Bool {
        isClipLoaded && player.isPlaying
    }

    private var playbackFraction: Double {
        guard isClipLoaded, player.duration > 0 else { return 0 }
        return min(1, max(0, player.currentTime / player.duration))
    }

    var body: some View {
        HStack {
            Spacer(minLength: 60)
            VStack(alignment: .trailing, spacing: 3) {
                HStack(spacing: 10) {
                    Button {
                        player.toggle(clip: clip)
                    } label: {
                        Image(systemName: isThisClipPlaying ? "pause.fill" : "play.fill")
                            .frame(width: 18)
                    }
                    .buttonStyle(.borderless)
                    .help(isThisClipPlaying ? "Pause the clip" : "Play the clip")
                    waveform
                    Text(durationLabel)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .frame(minWidth: 78, alignment: .trailing)
                }
                .padding(.horizontal, skin.bubbleHorizontalPadding)
                .padding(.vertical, skin.bubbleVerticalPadding)
                .background(
                    skin.voiceClipFill,
                    in: RoundedRectangle(cornerRadius: skin.voiceClipCornerRadius)
                )

                if let transcription = clip.transcriptionDuration {
                    Text("transcribed \(Self.formatDuration(transcription))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// The 24-bar waveform with the playback progress fill: bars up to the
    /// playhead render in accent color, the rest dimmed; a click (or short
    /// drag) seeks to that fraction of the clip.
    private var waveform: some View {
        let width = CGFloat(clip.waveform.count)
            * (Self.barWidth + Self.barSpacing) - Self.barSpacing
        return HStack(alignment: .center, spacing: Self.barSpacing) {
            ForEach(clip.waveform.indices, id: \.self) { index in
                RoundedRectangle(cornerRadius: 1)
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
        guard !clip.waveform.isEmpty else { return Color.secondary.opacity(0.5) }
        let progress = playbackFraction * Double(clip.waveform.count)
        return Double(index) < progress ? skin.accent : Color.secondary.opacity(0.55)
    }

    private var durationLabel: String {
        if isClipLoaded {
            return "\(Self.formatDuration(player.currentTime)) / \(Self.formatDuration(clip.duration))"
        }
        return Self.formatDuration(clip.duration)
    }

    /// Compact duration label shared by the clip bubble and its
    /// transcription caption (issue #129): one decimal under a minute
    /// (`8.4s`), whole minutes and seconds above (`1m 12s`).
    static func formatDuration(_ seconds: TimeInterval) -> String {
        let clamped = max(0, seconds)
        if clamped < 60 {
            return String(format: "%.1fs", clamped)
        }
        let total = Int(clamped.rounded())
        return "\(total / 60)m \(total % 60)s"
    }
}

private struct AssistantMessageView: View {
    @Environment(\.fleetSkin) private var skin
    let item: AssistantMessageItem

    var body: some View {
        switch skin.id {
        case .fieldIndex:
            // Field Index (issue #141): the flat editorial assistant turn —
            // a crisp monospaced `AGENT` eyebrow above the text, laid
            // directly on the warm paper canvas with no bubble.
            VStack(alignment: .leading, spacing: 4) {
                Text("AGENT")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .tracking(1.0)
                    .foregroundStyle(FieldIndexPalette.mutedSage)
                MarkdownBlocksView(blocks: item.blocks)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .quietInstrument:
            // Quiet Instrument (issue #143): the calm editorial read — the
            // skin's relaxed 14.5 pt body with generous line spacing.
            MarkdownBlocksView(blocks: item.blocks)
                .lineSpacing(4)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .classic, .atmosphericPrecision, .emberGraphite:
            MarkdownBlocksView(blocks: item.blocks)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct ActivityGroupView: View {
    @Environment(\.fleetSkin) private var skin
    let group: ActivityGroup
    /// Issue #76: one same-minute dimmed flag per entry.
    var entryDimmed: [Bool] = []
    @State private var isExpanded = false
    @State private var expandedEntryIDs: Set<String> = []

    var body: some View {
        // Field Index (issue #141): the collapsed activity renders as an
        // editorial ledger card — a 4 pt sage card with a 2.5 pt left moss
        // accent bar, a monospaced uppercase header (`TOOL` / `THINKING` /
        // `ACTIVITY` + duration) and the same expand/collapse behavior.
        // Issue #143: the studio activities — Atmospheric Precision's clean
        // floating card, Quiet Instrument's whisper-quiet timeline rail,
        // and Ember & Graphite's recessed console well.
        switch skin.id {
        case .fieldIndex:
            fieldIndexBody
        case .atmosphericPrecision:
            atmosphericCardBody
        case .quietInstrument:
            quietRailBody
        case .emberGraphite:
            emberWellBody
        case .classic:
            defaultBody
        }
    }

    /// The clean floating card (issue #143): a 10 pt rounded card on the
    /// soft studio ground with a subtle 1 pt slate border, the default
    /// header and expand machinery.
    private var atmosphericCardBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(groupHeaderLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if group.entries.contains(where: \.isRunning) {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    if group.entries.contains(where: \.isError) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(skin.statusError)
                    }
                }
            }
            .buttonStyle(.plain)

            if isExpanded {
                expandedEntries
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(AtmosphericPrecisionPalette.activityCard)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(AtmosphericPrecisionPalette.activityBorder, lineWidth: 1)
        )
    }

    /// The whisper-quiet timeline rail (issue #143): no card fill or border
    /// — a thin 1.5 pt vertical hairline on the left with the muted
    /// monospaced caption beside it.
    private var quietRailBody: some View {
        HStack(alignment: .top, spacing: 10) {
            Rectangle()
                .fill(QuietInstrumentPalette.timelineRail)
                .frame(width: 1.5)
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    isExpanded.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        Text(groupHeaderLabel)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if group.entries.contains(where: \.isRunning) {
                            ProgressView()
                                .controlSize(.mini)
                        }
                        if group.entries.contains(where: \.isError) {
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(skin.statusError)
                        }
                    }
                }
                .buttonStyle(.plain)

                if isExpanded {
                    expandedEntries
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 4)
    }

    /// The recessed console well (issue #143): the dark-well ground
    /// (`#E8E8EC` / `#131317`) at sharp 4 pt corners with a crisp 1 pt
    /// border, the monospaced `▸ TOOL` / `▸ THINK` / `▸ ACTIVITY` header
    /// with the ember chevron and trailing duration.
    private var emberWellBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(skin.accent)
                    Text("\u{25B8} \(cockpitHeaderWord)")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .tracking(1.0)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if group.entries.contains(where: \.isRunning) {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    if group.entries.contains(where: \.isError) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(skin.statusError)
                    }
                    Spacer(minLength: 4)
                    if let duration = group.duration {
                        Text(DurationFormat.format(duration))
                            .font(.system(.caption2, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(skin.accent)
                    }
                }
            }
            .buttonStyle(.plain)

            if isExpanded {
                expandedEntries
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(EmberGraphitePalette.consoleWell)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(skin.composerBorder, lineWidth: 1)
        )
    }

    /// The cockpit well's header word (issue #143): `TOOL` when the run
    /// executed tools, `THINK` for a thinking-only run, `ACTIVITY`
    /// otherwise.
    private var cockpitHeaderWord: String {
        if group.toolCount > 0 { return "TOOL" }
        if group.entries.contains(where: { entry in
            if case .thinking = entry.kind { return true }
            return false
        }) { return "THINK" }
        return "ACTIVITY"
    }

    private var defaultBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(groupHeaderLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if group.entries.contains(where: \.isRunning) {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    if group.entries.contains(where: \.isError) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(skin.statusError)
                    }
                }
            }
            .buttonStyle(.plain)

            if isExpanded {
                expandedEntries
            }
        }
    }

    /// The Field Index ledger card (issue #141): the sage card ground with
    /// its left moss accent bar and hairline border, the monospaced
    /// uppercase header with the group's total duration, the same
    /// expand/collapse machinery as the default body.
    private var fieldIndexBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(FieldIndexPalette.mutedSage)
                    Text(ledgerHeaderLabel)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .tracking(1.0)
                        .foregroundStyle(FieldIndexPalette.mutedSage)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if group.entries.contains(where: \.isRunning) {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    if group.entries.contains(where: \.isError) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(skin.statusError)
                    }
                    Spacer(minLength: 4)
                    if let duration = group.duration {
                        Text(DurationFormat.format(duration))
                            .font(.system(.caption2, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(FieldIndexPalette.mutedSage)
                    }
                }
            }
            .buttonStyle(.plain)

            if isExpanded {
                expandedEntries
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(FieldIndexPalette.activityCard)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(skin.hairlineColor, lineWidth: skin.hairlineWidth)
        )
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1.25, style: .continuous)
                .fill(skin.accent)
                .frame(width: 2.5)
                .padding(.vertical, 6)
        }
    }

    /// The expanded entries, shared by both bodies (issue #76: the entries'
    /// own gutter column provides the indent, so all gutter times line up in
    /// one column with the items above).
    private var expandedEntries: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(group.entries.enumerated()), id: \.element.id) { index, entry in
                ActivityEntryRow(
                    entry: entry,
                    dimmed: index < entryDimmed.count ? entryDimmed[index] : false,
                    isExpanded: expandedEntryIDs.contains(entry.id),
                    onToggle: {
                        if expandedEntryIDs.contains(entry.id) {
                            expandedEntryIDs.remove(entry.id)
                        } else {
                            expandedEntryIDs.insert(entry.id)
                        }
                    }
                )
            }
        }
    }

    private var groupHeaderLabel: String {
        // Issue #116: thinking and tool durations are split inside the
        // summary (`ran 3 tools 2.1s · thinking 16.4s`); no trailing total is
        // appended on top of the split.
        group.summaryWithDurations
    }

    /// The Field Index card's header word (issue #141): `TOOL` when the run
    /// executed tools, `THINKING` for a thinking-only run, `ACTIVITY`
    /// otherwise; the group's total duration rides on the trailing edge.
    private var ledgerHeaderLabel: String {
        if group.toolCount > 0 { return "TOOL" }
        if group.entries.contains(where: { entry in
            if case .thinking = entry.kind { return true }
            return false
        }) { return "THINKING" }
        return "ACTIVITY"
    }
}

private struct ActivityEntryRow: View {
    @Environment(\.fleetSkin) private var skin
    let entry: ActivityEntry
    /// Issue #76: whether this row's gutter time repeats the previous row's
    /// minute (rendered dimmer).
    var dimmed: Bool = false
    let isExpanded: Bool
    let onToggle: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            GutterTimeView(date: entry.timestamp, dimmed: dimmed)
            entryContent
        }
    }

    private var entryContent: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(action: onToggle) {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    if entry.isRunning {
                        ProgressView()
                            .controlSize(.mini)
                    } else if entry.isError {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(skin.statusError)
                    }
                    Text(entry.title)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(entry.isError ? .red : .secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    if let duration = entry.duration {
                        Text(DurationFormat.format(duration))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .monospacedDigit()
                    }
                }
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 4) {
                    if entry.detail.isEmpty {
                        Text("(no detail)")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    } else {
                        ScrollView(.horizontal, showsIndicators: true) {
                            Text(entry.detail)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                .padding(.leading, 14)
            }
        }
    }
}

private struct CompactionDividerView: View {
    @Environment(\.fleetSkin) private var skin
    let item: CompactionItem

    var body: some View {
        HStack(spacing: 10) {
            Rectangle()
                .fill(Color.secondary.opacity(0.25))
                .frame(height: 1)
            Text(label)
                .font(skin.metaFont)
                .foregroundStyle(.secondary)
                .fixedSize()
            Rectangle()
                .fill(Color.secondary.opacity(0.25))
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

private struct ErrorLineView: View {
    @Environment(\.fleetSkin) private var skin
    let item: ErrorItem

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.caption)
            Text(item.message)
                .font(.callout)
                .textSelection(.enabled)
        }
        .foregroundStyle(skin.statusError)
        .padding(.vertical, 2)
    }
}

private struct WorkingIndicatorRow: View {
    let items: [ConversationItem]

    var body: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(label)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 4)
    }

    private var label: String {
        if case let .activityGroup(group) = items.last, group.toolCount > 0 {
            return "working · \(group.summary)…"
        }
        return "working…"
    }
}
