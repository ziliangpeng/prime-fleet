import FleetCore
import SwiftUI

/// The Ember & Graphite transcript (issue #150): the design's single
/// timeline — every message and activity shares the left monospaced time
/// gutter, day-change heads center the flow, user turns are right-aligned
/// ember bubbles, assistant turns are editorial Markdown on the paper, and
/// non-chat activity collapses into the bordered two-stage disclosure card
/// with the split think/tools durations. The follow-at-bottom, render-window
/// and revision machinery mirrors the shared transcript list (issues #35,
/// #71, #73, #90, #113), so streaming behaves identically.
struct EmberGraphiteTranscriptList: View {
    /// The pane's live width, for the user bubble's 70% cap.
    let paneWidth: CGFloat
    /// Identifies the session the list renders; switching it resets the
    /// window and jumps to the bottom.
    let sessionId: String
    let items: [ConversationItem]
    /// Monotonic revision of `items` (issue #71): observed instead of the
    /// whole array.
    var itemsRevision: UInt64 = 0
    let pendingMessages: [PendingMessage]
    let isWorking: Bool
    let isWaking: Bool
    /// Whether the selected row is an offline row dwelling toward its wake.
    var isDwelling: Bool = false
    /// The dwell's remaining seconds while dwelling.
    var dwellRemaining: Int? = nil
    /// The app-level shared single-clip voice player.
    var voiceClipPlayer: VoiceClipPlayer
    var onRetryVoiceClip: (VoiceClipItem) -> Void = { _ in }
    var spawnLineStatus: (SpawnLineItem) -> SubagentOutcome? = { _ in nil }
    var onOpenSpawnLine: (SpawnLineItem) -> Void = { _ in }

    /// Pure follow/at-bottom state (issue #35).
    @State private var follow = ConversationFollowState()
    /// Handle for scrolling to the measured bottom (issue #90).
    @State private var bottomScroller = TranscriptBottomScroller()
    /// The bottom-anchored render window (issues #71, #73).
    @State private var window = TranscriptWindowState()
    /// Tail snapshot of the previously observed revision (issue #71).
    @State private var previousTailItem: ConversationItem?
    @State private var previousItemCount = 0

    private let bottomID = "ember-graphite-bottom-anchor"

    /// The design's 12 pt gap between the 46 pt time gutter and the content.
    private static let gutterSpacing: CGFloat = 12

    private var windowedItems: ArraySlice<ConversationItem> {
        window.windowedItems(items)
    }

    /// The user bubble's cap: 70% of the message column (the design's rule,
    /// measured inside the transcript's padding and gutter).
    private var maxBubbleWidth: CGFloat {
        max(180, (paneWidth - 44 - 58) * 0.7)
    }

    private func recordTailBaseline() {
        previousTailItem = items.last
        previousItemCount = items.count
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if items.isEmpty && pendingMessages.isEmpty && !isWorking && !isWaking {
                        Text("No messages in this session yet.")
                            .font(.system(size: 12.5))
                            .foregroundStyle(EmberGraphitePalette.faint)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 24)
                    }

                    if window.hiddenCount(itemCount: items.count) > 0 {
                        showEarlierButton(
                            hiddenCount: window.hiddenCount(itemCount: items.count)
                        ) {
                            window.revealEarlier(itemCount: items.count)
                        }
                        .padding(.bottom, 6)
                    }

                    let mounted = Array(windowedItems)
                    let timestampLayout = TranscriptTimestamps.layout(for: windowedItems)
                    ForEach(timelineRows(mounted: mounted)) { row in
                        timelineRow(row, layout: timestampLayout)
                    }

                    if isWorking {
                        workingIndicatorRow
                    }

                    ForEach(pendingMessages) { pending in
                        EmberGraphitePendingBubble(
                            pending: pending,
                            isWorking: isWorking,
                            isWaking: isWaking,
                            maxWidth: maxBubbleWidth
                        )
                    }

                    Color.clear
                        .frame(height: 16)
                        .id(bottomID)
                }
                .padding(.horizontal, 22)
                .padding(.top, 18)
                .padding(.bottom, 10)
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
                        bottomScroller: bottomScroller
                    )
                )
            }
            .overlay(alignment: .top) {
                wakeBanner
            }
            .overlay(alignment: .bottom) {
                newMessagesButton(proxy: proxy)
            }
            .animation(.easeOut(duration: 0.2), value: follow.hasNewMessages)
            .onAppear {
                follow.resume()
                scrollToBottom(proxy)
                recordTailBaseline()
            }
            .onChange(of: sessionId) { _, _ in
                window.reset()
                follow.resume()
                scrollToBottom(proxy)
                recordTailBaseline()
            }
            .onChange(of: itemsRevision) { _, _ in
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

    // MARK: - Timeline rows

    /// One rendered row of the flat timeline: a centered day-change head or
    /// one conversation item.
    private enum TimelineRow: Identifiable {
        case dateHead(String)
        case item(ConversationItem)

        var id: String {
            switch self {
            case let .dateHead(text): return "date:\(text)"
            case let .item(item): return item.id
            }
        }
    }

    /// Flattens the mounted items into timeline rows, inserting a day head
    /// wherever the calendar day changes between items.
    private func timelineRows(mounted: [ConversationItem]) -> [TimelineRow] {
        var rows: [TimelineRow] = []
        var previousDay: Date?
        for item in mounted {
            if let date = item.timestamp {
                let day = Calendar.current.startOfDay(for: date)
                if day != previousDay {
                    rows.append(.dateHead(Self.dateHeadText(date)))
                }
                previousDay = day
            }
            rows.append(.item(item))
        }
        return rows
    }

    /// `Today · Dec 4` for today, `Dec 1` for another day this year, with
    /// the year when it differs.
    private static func dateHeadText(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) {
            return "Today · " + date.formatted(.dateTime.month(.abbreviated).day())
        }
        if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
            return date.formatted(.dateTime.month(.abbreviated).day())
        }
        return date.formatted(.dateTime.month(.abbreviated).day().year())
    }

    @ViewBuilder
    private func timelineRow(_ row: TimelineRow, layout: TranscriptTimestampLayout) -> some View {
        switch row {
        case let .dateHead(text):
            Text(text)
                .font(.system(size: 11, weight: .semibold))
                .tracking(0.3)
                .foregroundStyle(EmberGraphitePalette.faint)
                .frame(maxWidth: .infinity)
                .padding(.top, 4)
                .padding(.bottom, 2)
        case let .item(item):
            let index = windowedItems.firstIndex { $0.id == item.id }
            let dimmed = index.map { layout.itemDimmed.indices.contains($0) ? layout.itemDimmed[$0] : false }
                ?? false
            let entryDimmed: [Bool] = index.map {
                layout.entryDimmed.indices.contains($0) ? layout.entryDimmed[$0] : []
            } ?? []
            let spawnOutcome: SubagentOutcome? = {
                if case let .spawnLine(spawn) = item {
                    return spawnLineStatus(spawn)
                }
                return nil
            }()
            EmberGraphiteTimelineItemRow(
                item: item,
                gutterDimmed: dimmed,
                entryDimmed: entryDimmed,
                spawnLineOutcome: spawnOutcome,
                voiceClipPlayer: voiceClipPlayer,
                onRetryVoiceClip: onRetryVoiceClip,
                onOpenSpawnLine: onOpenSpawnLine,
                maxBubbleWidth: maxBubbleWidth
            )
            .equatable()
        }
    }

    // MARK: - Working indicator

    /// The inline working row: the ember spinner plus the live summary.
    private var workingIndicatorRow: some View {
        HStack(alignment: .top, spacing: Self.gutterSpacing) {
            EmberGraphiteGutterTime(date: nil, dimmed: false)
            HStack(spacing: 7) {
                EmberGraphiteSpinner()
                Text(workingLabel)
                    .font(EmberGraphitePalette.mono(11.5))
                    .foregroundStyle(EmberGraphitePalette.dim)
            }
            .padding(.top, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var workingLabel: String {
        if case let .activityGroup(group) = items.last, group.toolCount > 0 {
            return "working · \(group.summary)…"
        }
        return "working…"
    }

    // MARK: - Wake banner

    /// The sticky wake pill at the transcript's top while an offline row is
    /// waking (or dwelling toward its wake).
    @ViewBuilder
    private var wakeBanner: some View {
        if isWaking || isDwelling {
            let text = isWaking
                ? "Waking…"
                : "Waking in \(dwellRemaining ?? Int(WakeCoordinator.dwellDuration)) s…"
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(EmberGraphitePalette.dim)
                .padding(.horizontal, 14)
                .padding(.vertical, 3)
                .background(Capsule().fill(EmberGraphitePalette.menuBackground))
                .overlay(Capsule().strokeBorder(EmberGraphitePalette.menuBorder, lineWidth: 1))
                .shadow(color: .black.opacity(0.15), radius: 5, y: 2)
                .padding(.top, 6)
                .transition(.opacity)
        }
    }

    // MARK: - Buttons

    private func showEarlierButton(hiddenCount: Int, onShow: @escaping () -> Void) -> some View {
        Button(action: onShow) {
            Text("Show earlier messages · \(hiddenCount) hidden")
                .font(EmberGraphitePalette.mono(10.5))
                .foregroundStyle(EmberGraphitePalette.faint)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(EmberGraphitePalette.hairline)
                )
        }
        .buttonStyle(.plain)
        .help("Load older messages into the transcript")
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
                    .font(.system(size: 12))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(EmberGraphitePalette.menuBackground))
                    .overlay(Capsule().strokeBorder(EmberGraphitePalette.menuBorder, lineWidth: 1))
                    .shadow(color: .black.opacity(0.18), radius: 4, y: 2)
            }
            .buttonStyle(.plain)
            .padding(.bottom, 12)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        proxy.scrollTo(bottomID, anchor: .bottom)
    }
}

/// The timeline's left gutter: the item's `HH:MM` in 10.5 pt mono, right-
/// aligned in the fixed 46 pt column, dimmed when the minute repeats.
struct EmberGraphiteGutterTime: View {
    let date: Date?
    let dimmed: Bool

    var body: some View {
        Group {
            if let date {
                Text(TimestampText.clock(date))
                    .help(Text(TimestampText.tooltip(date)))
            } else {
                Text("")
            }
        }
        .font(EmberGraphitePalette.mono(10.5))
        .foregroundStyle(EmberGraphitePalette.faint)
        .opacity(dimmed ? 0.4 : 1)
        .lineLimit(1)
        .minimumScaleFactor(0.5)
        .frame(width: 46, alignment: .trailing)
        .padding(.top, 3)
    }
}

/// One timeline item row (issue #76's gutter layout in the Ember & Graphite
/// geometry). `Equatable` so a streaming delta re-bodies only the changed
/// row, never the mounted window.
private struct EmberGraphiteTimelineItemRow: View, Equatable {
    let item: ConversationItem
    let gutterDimmed: Bool
    let entryDimmed: [Bool]
    let spawnLineOutcome: SubagentOutcome?
    let voiceClipPlayer: VoiceClipPlayer
    var onRetryVoiceClip: (VoiceClipItem) -> Void
    let onOpenSpawnLine: (SpawnLineItem) -> Void
    let maxBubbleWidth: CGFloat

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.item == rhs.item
            && lhs.gutterDimmed == rhs.gutterDimmed
            && lhs.entryDimmed == rhs.entryDimmed
            && lhs.spawnLineOutcome == rhs.spawnLineOutcome
            && lhs.maxBubbleWidth == rhs.maxBubbleWidth
    }

    var body: some View {
        switch item {
        case let .startPrompt(prompt):
            EmberGraphiteStartPromptRow(item: prompt)
        case let .user(message):
            EmberGraphiteUserBubble(
                item: message,
                maxWidth: maxBubbleWidth
            )
        case let .assistant(message):
            EmberGraphiteAssistantMessage(item: message)
        case let .activityGroup(group):
            EmberGraphiteActivityGroupCard(group: group, entryDimmed: entryDimmed)
        case let .compaction(compaction):
            EmberGraphiteCompactionDivider(item: compaction)
        case let .error(error):
            EmberGraphiteErrorLine(item: error)
        case let .spawnLine(spawnLine):
            EmberGraphiteSpawnLine(
                item: spawnLine,
                status: spawnLineOutcome,
                onOpen: onOpenSpawnLine
            )
        case let .voiceClip(clip):
            EmberGraphiteVoiceClipBubble(
                clip: clip,
                player: voiceClipPlayer,
                onRetryVoiceClip: onRetryVoiceClip
            )
        }
    }
}

/// The collapsed session start prompt: a light disclosure row in the
/// timeline's rhythm.
private struct EmberGraphiteStartPromptRow: View {
    let item: UserMessageItem
    @State private var isExpanded = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            EmberGraphiteGutterTime(date: nil, dimmed: false)
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    isExpanded.toggle()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9))
                            .foregroundStyle(EmberGraphitePalette.accent)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        Text("session start prompt")
                            .font(EmberGraphitePalette.mono(11.5))
                            .foregroundStyle(EmberGraphitePalette.dim)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if isExpanded {
                    Text(item.text)
                        .font(.system(size: 12))
                        .foregroundStyle(EmberGraphitePalette.dim)
                        .textSelection(.enabled)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(EmberGraphitePalette.hairline)
                        )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// One user turn: the right-aligned ember bubble with its 1 pt tinted border
/// and 14 pt corners, capped at 70% of the pane.
private struct EmberGraphiteUserBubble: View {
    let item: UserMessageItem
    let maxWidth: CGFloat

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            EmberGraphiteGutterTime(date: item.timestamp, dimmed: false)
            Text(item.text)
                .font(.system(size: 13))
                .foregroundStyle(EmberGraphitePalette.text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .frame(maxWidth: maxWidth, alignment: .trailing)
                .background(
                    RoundedRectangle(cornerRadius: 14)
                        .fill(EmberGraphitePalette.userBubble)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(EmberGraphitePalette.userBubbleBorder, lineWidth: 1)
                )
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}

/// One pending (not yet delivered) user turn: the dimmed bubble with its
/// mode pill and the animated ellipsis.
private struct EmberGraphitePendingBubble: View {
    let pending: PendingMessage
    let isWorking: Bool
    let isWaking: Bool
    let maxWidth: CGFloat

    private var statusCaption: String {
        if isWaking { return "waking" }
        if isWorking { return "queued" }
        return "sending"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            EmberGraphiteGutterTime(date: pending.sentAt, dimmed: false)
            VStack(alignment: .trailing, spacing: 3) {
                HStack(spacing: 6) {
                    Text("\(pending.mode.label) · \(statusCaption)")
                        .font(EmberGraphitePalette.mono(10))
                        .foregroundStyle(pillText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(
                            RoundedRectangle(cornerRadius: 5)
                                .fill(pillFill)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 5)
                                .strokeBorder(pillBorder, lineWidth: 1)
                        )
                    Text(pending.text)
                        .font(.system(size: 13))
                        .foregroundStyle(EmberGraphitePalette.text)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    EmberGraphiteEllipsis()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .frame(maxWidth: maxWidth, alignment: .trailing)
                .opacity(0.75)
                .background(
                    RoundedRectangle(cornerRadius: 14)
                        .fill(EmberGraphitePalette.userBubble)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(EmberGraphitePalette.userBubbleBorder, lineWidth: 1)
                )
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var pillFill: Color {
        pending.mode == .steer
            ? EmberGraphitePalette.blue.opacity(0.14)
            : EmberGraphitePalette.green.opacity(0.12)
    }

    private var pillBorder: Color {
        pending.mode == .steer
            ? EmberGraphitePalette.blue.opacity(0.35)
            : EmberGraphitePalette.green.opacity(0.3)
    }

    private var pillText: Color {
        pending.mode == .steer ? EmberGraphitePalette.blue : EmberGraphitePalette.green
    }
}

/// The `···` animated ellipsis of a pending turn.
private struct EmberGraphiteEllipsis: View {
    @State private var isAnimating = false

    var body: some View {
        Text("···")
            .font(.system(size: 13))
            .foregroundStyle(EmberGraphitePalette.dim)
            .opacity(isAnimating ? 0.35 : 1)
            .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: isAnimating)
            .onAppear { isAnimating = true }
    }
}

/// One assistant turn: editorial prose with a 720 pt reading measure and full-width tables.
private struct EmberGraphiteAssistantMessage: View {
    @Environment(\.transcriptWorkingDirectory) private var transcriptWorkingDirectory
    let item: AssistantMessageItem

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            EmberGraphiteGutterTime(date: item.timestamp, dimmed: false)
            MarkdownBlocksView(blocks: item.blocks, proseMaxWidth: 720, baseDirectory: transcriptWorkingDirectory)
        }
    }
}

/// The activity disclosure card (issue #150's two-stage expand): the mono
/// summary header with the split think/tools durations on its trailing
/// edge; one click reveals the per-entry summaries, a second the full
/// detail of every entry.
struct EmberGraphiteActivityGroupCard: View {
    let group: ActivityGroup
    /// One same-minute dimmed flag per entry.
    var entryDimmed: [Bool] = []
    /// 0 collapsed, 1 summaries, 2 summaries + full detail.
    @State private var stage = 0
    @State private var isHeaderHovered = false

    private var chevronRotation: Double { stage > 0 ? 90 : 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                stage = (stage + 1) % 3
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9))
                        .foregroundStyle(EmberGraphitePalette.accent)
                        .rotationEffect(.degrees(chevronRotation))
                    Text(group.summaryWithDurations)
                        .font(EmberGraphitePalette.mono(11.5))
                        .foregroundStyle(EmberGraphitePalette.dim)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if group.entries.contains(where: \.isRunning) {
                        EmberGraphiteSpinner()
                    }
                    Spacer(minLength: 5)
                    durationSplit
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    Rectangle()
                        .fill(
                            isHeaderHovered
                                ? EmberGraphitePalette.pinnedWash
                                : EmberGraphitePalette.hairline
                        )
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHeaderHovered = $0 }

            if stage >= 1 {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(group.entries.enumerated()), id: \.element.id) { index, entry in
                        EmberGraphiteActivityEntryRow(
                            entry: entry,
                            dimmed: index < entryDimmed.count ? entryDimmed[index] : false,
                            showsFullDetail: stage == 2
                        )
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(EmberGraphitePalette.hairline, lineWidth: 1)
        )
    }

    /// The trailing `think 4.2s · tools 6.8s` split, tinted blue / amber.
    @ViewBuilder
    private var durationSplit: some View {
        if group.thinkingDuration != nil || group.toolDuration != nil {
            HStack(spacing: 5) {
                if let thinking = group.thinkingDuration {
                    Text("think \(DurationFormat.format(thinking))")
                        .foregroundStyle(EmberGraphitePalette.thinkTint)
                }
                if let tools = group.toolDuration {
                    Text("tools \(DurationFormat.format(tools))")
                        .foregroundStyle(EmberGraphitePalette.toolTint)
                }
            }
            .font(EmberGraphitePalette.mono(10))
        }
    }
}

/// One entry inside the expanded activity card: the time gutter, the kind's
/// glyph, the one-line summary, the trailing duration, and — at stage 2 —
/// the full mono detail on the code surface.
private struct EmberGraphiteActivityEntryRow: View {
    let entry: ActivityEntry
    let dimmed: Bool
    let showsFullDetail: Bool

    private var icon: String {
        switch entry.kind {
        case .toolCall: return "⌨"
        case .thinking: return "💭"
        case .subagentReply: return "⑂"
        case .heartbeat: return "⏰"
        case .agentMessage: return "✉"
        case .other: return "✦"
        }
    }

    private var durationText: String? {
        guard let duration = entry.duration else { return nil }
        switch entry.kind {
        case .toolCall: return "tools \(DurationFormat.format(duration))"
        case .thinking: return "think \(DurationFormat.format(duration))"
        default: return DurationFormat.format(duration)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                EmberGraphiteGutterTime(date: entry.timestamp, dimmed: dimmed)
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(icon)
                        .font(.system(size: 11))
                        .frame(width: 16)
                        .foregroundStyle(entry.isError ? EmberGraphitePalette.red : EmberGraphitePalette.dim)
                    if entry.isRunning {
                        EmberGraphiteSpinner()
                    } else if entry.isError {
                        Text("✗")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(EmberGraphitePalette.red)
                    }
                    Text(entry.title)
                        .font(.system(size: 12))
                        .foregroundStyle(entry.isError ? EmberGraphitePalette.red : EmberGraphitePalette.dim)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 10)
                    if let durationText {
                        Text(durationText)
                            .font(EmberGraphitePalette.mono(10))
                            .foregroundStyle(EmberGraphitePalette.faint)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)

            if showsFullDetail {
                Group {
                    if entry.detail.isEmpty {
                        Text("(no detail)")
                            .foregroundStyle(EmberGraphitePalette.faint)
                    } else {
                        Text(entry.detail)
                            .textSelection(.enabled)
                    }
                }
                .font(EmberGraphitePalette.mono(10.8))
                .foregroundStyle(EmberGraphitePalette.faint)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(EmberGraphitePalette.codeBackground)
                .overlay(alignment: .top) {
                    Rectangle()
                        .strokeBorder(
                            EmberGraphitePalette.hairlineStrong,
                            style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                        )
                        .frame(height: 1)
                }
            }
        }
        .overlay(alignment: .top) {
            Rectangle()
                .fill(EmberGraphitePalette.hairline)
                .frame(height: 1)
                .padding(.horizontal, 0)
        }
    }
}

/// The `context compacted` divider: italic faint copy between two rules.
private struct EmberGraphiteCompactionDivider: View {
    let item: CompactionItem

    private var label: String {
        if let tokens = item.tokensBefore {
            return "\(item.label) (\(TokenCountFormat.format(tokens)))"
        }
        return item.label
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            EmberGraphiteGutterTime(date: item.timestamp, dimmed: false)
            HStack(spacing: 10) {
                Rectangle()
                    .fill(EmberGraphitePalette.hairlineStrong)
                    .frame(height: 1)
                Text(label)
                    .font(.system(size: 11))
                    .italic()
                    .foregroundStyle(EmberGraphitePalette.faint)
                    .fixedSize()
                Rectangle()
                    .fill(EmberGraphitePalette.hairlineStrong)
                    .frame(height: 1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
    }
}

/// One failed-turn error line in the timeline.
private struct EmberGraphiteErrorLine: View {
    let item: ErrorItem

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            EmberGraphiteGutterTime(date: item.timestamp, dimmed: false)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("✗")
                    .font(.system(size: 11, weight: .bold))
                Text(item.message)
                    .font(.system(size: 12))
                    .textSelection(.enabled)
            }
            .foregroundStyle(EmberGraphitePalette.red)
            .padding(.top, 2)
        }
    }
}

/// One subagent spawn line: `⑂ name · status · Open ›`, opening the child's
/// read-only view.
private struct EmberGraphiteSpawnLine: View {
    let item: SpawnLineItem
    let status: SubagentOutcome?
    let onOpen: (SpawnLineItem) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            EmberGraphiteGutterTime(date: item.timestamp, dimmed: false)
            Button {
                onOpen(item)
            } label: {
                HStack(spacing: 8) {
                    Text("⑂")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(EmberGraphitePalette.accent)
                    Text(item.name)
                        .font(.system(size: 12))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(EmberGraphitePalette.dim)
                    if let status {
                        Text(EmberGraphiteSpawnLine.statusLabel(status))
                            .font(EmberGraphitePalette.mono(10.5))
                            .foregroundStyle(
                                status == .running
                                    ? EmberGraphitePalette.green
                                    : (status == .error ? EmberGraphitePalette.red : EmberGraphitePalette.faint)
                            )
                    }
                    Spacer(minLength: 8)
                    Text("Open ›")
                        .font(.system(size: 11))
                        .foregroundStyle(
                            status == nil
                                ? EmberGraphitePalette.faint.opacity(0.7)
                                : EmberGraphitePalette.blue
                        )
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(status == nil)
            .help(status == nil ? "Subagent not listed in the roster yet" : "Open \(item.name)")
        }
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

/// One playable voice clip (issue #127) in the design's geometry: the
/// right-aligned ember-tinted card with the accent play button, the seekable
/// waveform and the mono duration; the transcription caption rides below.
private struct EmberGraphiteVoiceClipBubble: View {
    let clip: VoiceClipItem
    let player: VoiceClipPlayer
    let onRetryVoiceClip: (VoiceClipItem) -> Void

    private static let barWidth: CGFloat = 3
    private static let barSpacing: CGFloat = 2
    private static let barAreaHeight: CGFloat = 26

    private var isClipLoaded: Bool { player.playingClipID == clip.id }
    private var isThisClipPlaying: Bool { isClipLoaded && player.isPlaying }

    private var playbackFraction: Double {
        guard isClipLoaded, player.duration > 0 else { return 0 }
        return min(1, max(0, player.currentTime / player.duration))
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            EmberGraphiteGutterTime(date: clip.timestamp, dimmed: false)
            VStack(alignment: .trailing, spacing: 5) {
                HStack(spacing: 10) {
                    Button {
                        player.toggle(clip: clip)
                    } label: {
                        Image(systemName: isThisClipPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(EmberGraphitePalette.accentInk)
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(EmberGraphitePalette.accent))
                            .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                    }
                    .buttonStyle(.plain)
                    .help(isThisClipPlaying ? "Pause the clip" : "Play the clip")
                    waveform
                    Text(durationLabel)
                        .font(EmberGraphitePalette.mono(10.5))
                        .foregroundStyle(EmberGraphitePalette.dim)
                        .monospacedDigit()
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(minWidth: 250, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 14)
                        .fill(EmberGraphitePalette.userBubble)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(EmberGraphitePalette.userBubbleBorder, lineWidth: 1)
                )

                HStack(spacing: 6) {
                    Text(metaLine)
                    if clip.isTranscribing || clip.canRetryTranscription {
                        VoiceClipTranscriptionStatus(
                            clip: clip, retryColor: EmberGraphitePalette.accent, onRetry: onRetryVoiceClip
                        )
                    }
                }
                .font(EmberGraphitePalette.mono(10))
                .foregroundStyle(EmberGraphitePalette.faint)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var metaLine: String {
        var parts = ["voice clip · \(VoiceClipDurationFormat.format(clip.duration))"]
        if !clip.isTranscribing, !clip.canRetryTranscription, let transcription = clip.transcriptionDuration {
            parts.append("transcribed \(VoiceClipDurationFormat.format(transcription))")
        }
        return parts.joined(separator: " · ")
    }

    /// The waveform with the playback fill; a click seeks to that fraction.
    private var waveform: some View {
        let width = CGFloat(clip.waveform.count)
            * (Self.barWidth + Self.barSpacing) - Self.barSpacing
        return HStack(alignment: .center, spacing: Self.barSpacing) {
            ForEach(clip.waveform.indices, id: \.self) { index in
                RoundedRectangle(cornerRadius: 2)
                    .fill(barColor(at: index))
                    .frame(width: Self.barWidth, height: 5 + 21 * CGFloat(clip.waveform[index]))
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
        guard !clip.waveform.isEmpty else { return EmberGraphitePalette.hairlineStrong }
        let progress = playbackFraction * Double(clip.waveform.count)
        return Double(index) < progress
            ? EmberGraphitePalette.accent
            : EmberGraphitePalette.hairlineStrong
    }

    private var durationLabel: String {
        if isClipLoaded {
            return "\(VoiceClipDurationFormat.format(player.currentTime))"
                + " / \(VoiceClipDurationFormat.format(clip.duration))"
        }
        return VoiceClipDurationFormat.format(clip.duration)
    }
}
