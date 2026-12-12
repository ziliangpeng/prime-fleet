import FleetCore
import SwiftUI

/// The Field Index transcript (issue #147): the study's `.scroller` + `.log`
/// — a right-aligned 61 pt minute gutter beside each event, quiet mono
/// minute marks dimmed on repeat, the moss user bubble, the bordered voice
/// clip, the plain disclose activity lines, the ledger task chip and the
/// editorial assistant turns. The follow-at-bottom, tail-window and
/// new-messages machinery mirrors `ConversationTranscriptList` (issues #35,
/// #71, #73, #90, #105, #113) so live streaming stays pinned and cheap.
struct FieldIndexTranscript: View {
    @Environment(\.fleetSkin) private var skin
    let entryName: String
    let sessionId: String
    let items: [ConversationItem]
    var itemsRevision: UInt64 = 0
    let pendingMessages: [PendingMessage]
    let isWorking: Bool
    let isWaking: Bool
    var voiceClipPlayer: VoiceClipPlayer
    var onRetryVoiceClip: (VoiceClipItem) -> Void = { _ in }
    var spawnLineStatus: (SpawnLineItem) -> SubagentOutcome? = { _ in nil }
    var onOpenSpawnLine: (SpawnLineItem) -> Void = { _ in }

    @State private var follow = ConversationFollowState()
    @State private var bottomScroller = TranscriptBottomScroller()
    @State private var window = TranscriptWindowState()
    @State private var previousTailItem: ConversationItem?
    @State private var previousItemCount = 0
    private let bottomID = "field-index-bottom-anchor"

    private var windowedItems: ArraySlice<ConversationItem> {
        window.windowedItems(items)
    }

    private func recordTailBaseline() {
        previousTailItem = items.last
        previousItemCount = items.count
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: FieldIndexMetrics.eventSpacing) {
                    headSection
                    itemSection
                    tailSection
                }
                .padding(FieldIndexMetrics.logInset)
                .background(scrollObserver)
            }
            .overlay(alignment: .bottom) {
                newMessagesButton(proxy: proxy)
            }
            .animation(.easeOut(duration: 0.2), value: follow.hasNewMessages)
            .background(skin.conversationBackground)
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

    /// The empty-state word and the render-window grower (issues #71, #73).
    @ViewBuilder
    private var headSection: some View {
        if items.isEmpty && pendingMessages.isEmpty && !isWorking && !isWaking {
            Text("No messages in this session yet.")
                .font(.system(size: 13))
                .foregroundStyle(FieldIndexPalette.mutedSage)
                .padding(.top, 14)
        }
        if window.hiddenCount(itemCount: items.count) > 0 {
            FieldIndexShowEarlierButton(
                hiddenCount: window.hiddenCount(itemCount: items.count)
            ) {
                window.revealEarlier(itemCount: items.count)
            }
            .padding(.bottom, -9)
        }
    }

    /// The mounted window of events, each with its precomputed timestamp
    /// layout and spawn-line outcome (issues #71, #113).
    private var itemSection: some View {
        let timestampLayout = TranscriptTimestamps.layout(for: windowedItems)
        return ForEach(Array(windowedItems.enumerated()), id: \.element.id) { index, item in
            FieldIndexEventRow(
                item: item,
                gutterDimmed: timestampLayout.itemDimmed[index],
                entryDimmed: timestampLayout.entryDimmed[index],
                spawnLineOutcome: spawnOutcome(for: item),
                voiceClipPlayer: voiceClipPlayer,
                onRetryVoiceClip: onRetryVoiceClip,
                onOpenSpawnLine: onOpenSpawnLine
            )
        }
    }

    private func spawnOutcome(for item: ConversationItem) -> SubagentOutcome? {
        if case let .spawnLine(spawn) = item {
            return spawnLineStatus(spawn)
        }
        return nil
    }

    /// The working indicator, the pending bubbles and the bottom anchor.
    @ViewBuilder
    private var tailSection: some View {
        if isWorking {
            FieldIndexWorkingIndicator(items: items)
        }
        ForEach(pendingMessages) { pending in
            FieldIndexPendingBubble(
                pending: pending,
                isWorking: isWorking,
                isWaking: isWaking
            )
        }
        Color.clear
            .frame(height: 16)
            .id(bottomID)
    }

    /// The scroll-geometry observer (issues #35, #90, #105): follows the
    /// bottom while the user does, pins the window while they read history.
    private var scrollObserver: TranscriptScrollObserver {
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
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        proxy.scrollTo(bottomID, anchor: .bottom)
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
                    .foregroundStyle(FieldIndexInk.ink)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(skin.windowBackground, in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(skin.hairlineColor, lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
            }
            .buttonStyle(.plain)
            .padding(.bottom, 10)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// Grows the transcript's render window (issue #71) in the study's quiet
/// mono voice.
private struct FieldIndexShowEarlierButton: View {
    @Environment(\.fleetSkin) private var skin
    let hiddenCount: Int
    let onShow: () -> Void

    var body: some View {
        Button(action: onShow) {
            Text("Show earlier messages (\(hiddenCount) hidden)")
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(FieldIndexInk.hint)
        }
        .buttonStyle(.plain)
        .help("Load older messages into the transcript")
    }
}

/// One transcript event (issue #147): the study's `.event` grid — the
/// right-aligned mono minute mark in its 61 pt gutter (dimmed when the
/// minute repeats), the content beside it.
struct FieldIndexEventRow: View {
    let item: ConversationItem
    let gutterDimmed: Bool
    let entryDimmed: [Bool]
    let spawnLineOutcome: SubagentOutcome?
    var voiceClipPlayer: VoiceClipPlayer
    var onRetryVoiceClip: (VoiceClipItem) -> Void
    var onOpenSpawnLine: (SpawnLineItem) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: FieldIndexMetrics.eventGap) {
            FieldIndexMinuteMark(date: item.timestamp, dimmed: gutterDimmed)
            content
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch item {
        case let .startPrompt(prompt):
            FieldIndexStartPrompt(item: prompt)
        case let .user(message):
            FieldIndexUserBubble(item: message)
        case let .assistant(message):
            FieldIndexAssistantMessage(item: message)
        case let .activityGroup(group):
            FieldIndexActivityGroup(group: group, entryDimmed: entryDimmed)
        case let .compaction(compaction):
            FieldIndexCompactionDivider(item: compaction)
        case let .error(error):
            FieldIndexErrorLine(item: error)
        case let .spawnLine(spawnLine):
            FieldIndexSpawnTask(
                item: spawnLine,
                status: spawnLineOutcome,
                onOpen: onOpenSpawnLine
            )
        case let .voiceClip(clip):
            FieldIndexVoiceClipBubble(
                clip: clip,
                player: voiceClipPlayer,
                onRetryVoiceClip: onRetryVoiceClip
            )
        }
    }
}

/// The minute gutter's mark (`.event > time`): mono 9 pt in the weak tone,
/// right-aligned, 55% opacity when the minute repeats the previous row's.
struct FieldIndexMinuteMark: View {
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
        .font(.system(size: 9, design: .monospaced))
        .foregroundStyle(FieldIndexPalette.mutedSage)
        .opacity(dimmed ? 0.55 : 1)
        .lineLimit(1)
        .frame(width: FieldIndexMetrics.minuteGutter, alignment: .trailing)
        .padding(.top, 4)
    }
}

/// The study's disclose affordance (`.disclose`): a quiet 11 pt button with
/// the ▸/▾ caret.
private struct FieldIndexDiscloseButton: View {
    @Environment(\.fleetSkin) private var skin
    let title: String
    let isExpanded: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(isExpanded ? "▾" : "▸")
                    .font(.system(size: 9))
                Text(title)
                    .font(.system(size: 11))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .foregroundStyle(FieldIndexPalette.mutedSage)
            .padding(.horizontal, 5)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// The study's note card (`.note`): mono 11 pt on a hairline-bordered card,
/// whitespace preserved.
private struct FieldIndexNote: View {
    @Environment(\.fleetSkin) private var skin
    let text: String

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            Text(text)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(FieldIndexPalette.mutedSage)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(skin.hairlineColor, lineWidth: 1)
        )
    }
}

/// The session start prompt (issue #147): the study's collapsed
/// "session start prompt" disclose with the task text in a note card.
private struct FieldIndexStartPrompt: View {
    let item: UserMessageItem
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            FieldIndexDiscloseButton(
                title: "session start prompt",
                isExpanded: isExpanded
            ) {
                isExpanded.toggle()
            }
            if isExpanded {
                FieldIndexNote(text: item.text)
            }
        }
    }
}

/// The study's user bubble (`.user`): right-aligned, at most 90% of the
/// column, on the moss wash with the asymmetric 11/11/3/11 corners and a
/// 1 pt moss border; the mode tag rides inside when the message carries one.
private struct FieldIndexUserBubble: View {
    @Environment(\.fleetSkin) private var skin
    let item: UserMessageItem
    var tag: String?

    private static let bubbleShape = UnevenRoundedRectangle(
        topLeadingRadius: 11,
        bottomLeadingRadius: 11,
        bottomTrailingRadius: 3,
        topTrailingRadius: 11,
        style: .continuous
    )

    var body: some View {
        HStack {
            Spacer(minLength: 60)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let tag {
                    Text(tag)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(FieldIndexPalette.mutedSage)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(skin.sidebarBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
                Text(item.text)
                    .font(.system(size: 13))
                    .foregroundStyle(FieldIndexInk.ink)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(skin.userBubbleFill, in: Self.bubbleShape)
            .overlay(Self.bubbleShape.strokeBorder(FieldIndexPalette.userBubbleBorder, lineWidth: 1))
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A just-sent message the daemon has not echoed yet (issue #43): the study
/// has no pending state of its own, so it keeps the ledger bubble's shape
/// on a translucent wash with a dashed moss border and a quiet mono caption.
private struct FieldIndexPendingBubble: View {
    @Environment(\.fleetSkin) private var skin
    let pending: PendingMessage
    let isWorking: Bool
    let isWaking: Bool

    private static let bubbleShape = UnevenRoundedRectangle(
        topLeadingRadius: 11,
        bottomLeadingRadius: 11,
        bottomTrailingRadius: 3,
        topTrailingRadius: 11,
        style: .continuous
    )

    var body: some View {
        HStack {
            Spacer(minLength: 60)
            VStack(alignment: .trailing, spacing: 3) {
                Text(pending.text)
                    .font(.system(size: 13))
                    .foregroundStyle(FieldIndexInk.ink)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        skin.userBubbleFill.opacity(0.55),
                        in: Self.bubbleShape
                    )
                    .overlay(
                        Self.bubbleShape.strokeBorder(
                            skin.accent.opacity(0.45),
                            style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                        )
                    )
                HStack(spacing: 4) {
                    Text(pending.mode.label)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(FieldIndexPalette.mutedSage)
                    FieldIndexSpin()
                    Text(caption)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(FieldIndexPalette.mutedSage)
                }
            }
        }
    }

    private var caption: String {
        if isWaking { return "waking…" }
        if isWorking { return "queued" }
        return "sending…"
    }
}

/// The study's voice clip (`.clip`): right-aligned, moss wash on a hairline
/// border with the asymmetric 10/10/3/10 corners, the acid play circle, the
/// 24-bar waveform with its acid progress fill, the mono duration, and the
/// quiet "transcribed" caption once transcription lands.
private struct FieldIndexVoiceClipBubble: View {
    @Environment(\.fleetSkin) private var skin
    let clip: VoiceClipItem
    let player: VoiceClipPlayer
    let onRetryVoiceClip: (VoiceClipItem) -> Void

    private static let barWidth: CGFloat = 3
    private static let barSpacing: CGFloat = 2
    private static let barAreaHeight: CGFloat = 26
    private static let clipShape = UnevenRoundedRectangle(
        topLeadingRadius: 10,
        bottomLeadingRadius: 10,
        bottomTrailingRadius: 3,
        topTrailingRadius: 10,
        style: .continuous
    )

    private var isClipLoaded: Bool { player.playingClipID == clip.id }
    private var isPlaying: Bool { isClipLoaded && player.isPlaying }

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
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(skin.windowBackground)
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(skin.accent))
                    }
                    .buttonStyle(.plain)
                    .help(isPlaying ? "Pause the clip" : "Play the clip")
                    waveform
                    Text(durationLabel)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(FieldIndexPalette.mutedSage)
                        .monospacedDigit()
                        .lineLimit(1)
                        .frame(minWidth: 60, alignment: .trailing)
                }
                if clip.isTranscribing || clip.canRetryTranscription {
                    VoiceClipTranscriptionStatus(clip: clip, retryColor: skin.accent, onRetry: onRetryVoiceClip)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(FieldIndexPalette.mutedSage)
                } else if let transcription = clip.transcriptionDuration {
                    Text("transcribed \(VoiceClipDurationFormat.format(transcription))")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(FieldIndexPalette.mutedSage)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(skin.voiceClipFill, in: Self.clipShape)
            .overlay(Self.clipShape.strokeBorder(skin.hairlineColor, lineWidth: 1))
        }
    }

    private var waveform: some View {
        let width = CGFloat(clip.waveform.count)
            * (Self.barWidth + Self.barSpacing) - Self.barSpacing
        return HStack(alignment: .center, spacing: Self.barSpacing) {
            ForEach(clip.waveform.indices, id: \.self) { index in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(barColor(at: index))
                    .frame(width: Self.barWidth, height: 4 + 20 * CGFloat(clip.waveform[index]))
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
        .accessibilityElement()
        .accessibilityLabel("Voice clip waveform")
        .accessibilityValue(durationLabel)
    }

    /// The study's bar fill: played bars in the acid, the rest a 42% wash.
    private func barColor(at index: Int) -> Color {
        guard !clip.waveform.isEmpty else { return FieldIndexInk.hint.opacity(0.5) }
        let progress = playbackFraction * Double(clip.waveform.count)
        return Double(index) < progress
            ? skin.accent
            : skin.accent.opacity(0.42)
    }

    private var durationLabel: String {
        if isClipLoaded {
            return "\(VoiceClipDurationFormat.format(player.currentTime))"
                + " / \(VoiceClipDurationFormat.format(clip.duration))"
        }
        return VoiceClipDurationFormat.format(clip.duration)
    }
}

/// The study's activity block (issue #147): a single quiet disclose line —
/// "▸ ran 3 tools 2.1s · thinking 16.4s" — expanding into the ruled `.inner`
/// column where each entry is its own minute-marked event with a nested
/// disclose and note card.
private struct FieldIndexActivityGroup: View {
    @Environment(\.fleetSkin) private var skin
    let group: ActivityGroup
    let entryDimmed: [Bool]
    @State private var isExpanded = false
    @State private var expandedEntryIDs: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                FieldIndexDiscloseButton(
                    title: group.summaryWithDurations,
                    isExpanded: isExpanded
                ) {
                    isExpanded.toggle()
                }
                if group.entries.contains(where: \.isRunning) {
                    FieldIndexSpin()
                }
            }
            if isExpanded {
                // The ruled inner column (`.inner`): a left hairline with the
                // entries' own minute marks kept in the same gutter rhythm.
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(Array(group.entries.enumerated()), id: \.element.id) { index, entry in
                        HStack(alignment: .top, spacing: 8) {
                            FieldIndexMinuteMark(
                                date: entry.timestamp,
                                dimmed: index < entryDimmed.count ? entryDimmed[index] : false
                            )
                            .padding(.top, 3)
                            FieldIndexActivityEntry(
                                entry: entry,
                                isExpanded: expandedEntryIDs.contains(entry.id),
                                onToggle: {
                                    if expandedEntryIDs.contains(entry.id) {
                                        expandedEntryIDs.remove(entry.id)
                                    } else {
                                        expandedEntryIDs.insert(entry.id)
                                    }
                                }
                            )
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.leading, 8)
                        .overlay(alignment: .leading) {
                            Rectangle()
                                .fill(skin.hairlineColor)
                                .frame(width: 1)
                        }
                    }
                }
            }
        }
    }
}

/// One activity entry inside the expanded group: "▸ Tool · read manifest ·
/// 1.8s" with its note card; errors read in the red tone, running entries
/// carry the dotted spinner.
private struct FieldIndexActivityEntry: View {
    @Environment(\.fleetSkin) private var skin
    let entry: ActivityEntry
    let isExpanded: Bool
    let onToggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Button(action: onToggle) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(isExpanded ? "▾" : "▸")
                            .font(.system(size: 9))
                        if entry.isRunning {
                            FieldIndexSpin()
                        }
                        Text(title)
                            .font(.system(size: 11))
                            .foregroundStyle(
                                entry.isError ? skin.statusError : FieldIndexPalette.mutedSage
                            )
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Spacer(minLength: 4)
                if let duration = entry.duration {
                    Text(DurationFormat.format(duration))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(FieldIndexInk.hint)
                        .monospacedDigit()
                }
            }
            if isExpanded {
                if entry.detail.isEmpty {
                    FieldIndexNote(text: "(no detail)")
                } else {
                    FieldIndexNote(text: entry.detail)
                }
            }
        }
    }

    /// The entry's disclose title: the summary with its duration appended
    /// when it carries one (`Tool · read manifest · 1.8s`).
    private var title: String {
        if let duration = entry.duration {
            return "\(entry.title) · \(DurationFormat.format(duration))"
        }
        return entry.title
    }
}

/// The study's divider (`.divider`): the mono caption with a hairline
/// running off to the right (`context compacted`).
private struct FieldIndexCompactionDivider: View {
    @Environment(\.fleetSkin) private var skin
    let item: CompactionItem

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(FieldIndexInk.hint)
                .fixedSize()
            Rectangle()
                .fill(skin.hairlineColor)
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

/// A failed or aborted turn: the red line with its mark.
private struct FieldIndexErrorLine: View {
    @Environment(\.fleetSkin) private var skin
    let item: ErrorItem

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 11))
            Text(item.message)
                .font(.system(size: 13))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(skin.statusError)
        .padding(.vertical, 2)
    }
}

/// The study's task chip (`.task`): the mono "⑂ name · status" line on the
/// sage ground with the hairline border and the acid `Open ›` action — the
/// subagent spawn line, wired to the tree model's status.
private struct FieldIndexSpawnTask: View {
    @Environment(\.fleetSkin) private var skin
    let item: SpawnLineItem
    let status: SubagentOutcome?
    let onOpen: (SpawnLineItem) -> Void

    var body: some View {
        Button {
            onOpen(item)
        } label: {
            HStack(spacing: 6) {
                Text("⑂ \(item.name)")
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let status {
                    Text("· \(Self.statusLabel(status))")
                        .foregroundStyle(status == .error ? skin.statusError : FieldIndexPalette.mutedSage)
                }
                Spacer(minLength: 8)
                Text("Open ›")
                    .foregroundStyle(
                        status == nil
                            ? FieldIndexInk.ink.opacity(0.35)
                            : skin.accent
                    )
            }
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(FieldIndexPalette.mutedSage)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(skin.sidebarBackground)
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(skin.hairlineColor, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(status == nil)
        .help(helpText)
    }

    private var helpText: String {
        status == nil
            ? "Subagent not listed in the roster yet"
            : "Open \(item.name)"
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

/// The study's editorial assistant turn (`.rich`): the flat AGENT eyebrow
/// above block-level Markdown laid directly on the paper — headings in the
/// display cut, the archival code plate, mono table heads and acid links.
private struct FieldIndexAssistantMessage: View {
    @Environment(\.transcriptWorkingDirectory) private var transcriptWorkingDirectory
    let item: AssistantMessageItem

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            FieldIndexEyebrow(text: "Agent")
            FieldIndexMarkdown(blocks: item.blocks, baseDirectory: transcriptWorkingDirectory)
        }
    }
}

/// The quiet working indicator between turns (issue #35): the dotted
/// spinner with the live summary.
private struct FieldIndexWorkingIndicator: View {
    let items: [ConversationItem]

    var body: some View {
        HStack(spacing: 6) {
            FieldIndexSpin()
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(FieldIndexPalette.mutedSage)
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
