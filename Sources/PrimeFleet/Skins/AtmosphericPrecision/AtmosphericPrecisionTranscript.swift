import FleetCore
import SwiftUI

/// The Atmospheric Precision transcript (issue #148): the bespoke feed —
/// a fixed 74 pt monospaced timestamp gutter (dimmed when the minute
/// repeats), right-aligned cobalt user bubbles with asymmetric corners,
/// playable voice-clip bubbles, two-tier telemetry groups (a summary pill
/// that expands to per-row entries, then raw payloads), clickable spawn
/// lines, the disclosure-pill session start prompt and the compaction
/// divider. The follow-at-bottom, render-window and streaming machinery is
/// the shared one (`ConversationFollowState`, `TranscriptScrollObserver`,
/// `TranscriptWindowState`), so every live behavior of the Classic
/// transcript keeps working unchanged.
struct AtmosphericPrecisionTranscript: View {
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
    var spawnLineStatus: (SpawnLineItem) -> SubagentOutcome?
    var onOpenSpawnLine: (SpawnLineItem) -> Void

    @State private var follow = ConversationFollowState()
    @State private var bottomScroller = TranscriptBottomScroller()
    @State private var window = TranscriptWindowState()
    @State private var previousTailItem: ConversationItem?
    @State private var previousItemCount = 0
    private let bottomID = "atmospheric-precision-bottom-anchor"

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
                VStack(alignment: .leading, spacing: 10) {
                    if items.isEmpty && pendingMessages.isEmpty && !isWorking && !isWaking {
                        Text("No messages in this session yet.")
                            .font(.callout)
                            .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
                            .padding(.top, 24)
                    }

                    if window.hiddenCount(itemCount: items.count) > 0 {
                        AtmosphericPrecisionShowEarlierButton(
                            hiddenCount: window.hiddenCount(itemCount: items.count)
                        ) {
                            window.revealEarlier(itemCount: items.count)
                        }
                        .padding(.bottom, 6)
                    }

                    let timestampLayout = TranscriptTimestamps.layout(for: windowedItems)
                    ForEach(Array(windowedItems.enumerated()), id: \.element.id) { index, item in
                        let spawnLineOutcome: SubagentOutcome?
                        if case let .spawnLine(spawn) = item {
                            spawnLineOutcome = spawnLineStatus(spawn)
                        } else {
                            spawnLineOutcome = nil
                        }
                        return AtmosphericPrecisionFeedRow(
                            item: item,
                            gutterDimmed: timestampLayout.itemDimmed[index],
                            entryDimmed: timestampLayout.entryDimmed[index],
                            spawnLineOutcome: spawnLineOutcome,
                            voiceClipPlayer: voiceClipPlayer,
                            onRetryVoiceClip: onRetryVoiceClip,
                            onOpenSpawnLine: onOpenSpawnLine
                        )
                        .equatable()
                    }

                    if isWorking {
                        AtmosphericPrecisionWorkingRow(items: items)
                    }

                    ForEach(pendingMessages) { pending in
                        AtmosphericPrecisionPendingBubble(
                            pending: pending,
                            isWorking: isWorking,
                            isWaking: isWaking
                        )
                    }

                    Color.clear
                        .frame(height: 16)
                        .id(bottomID)
                }
                .padding(.horizontal, 18)
                .padding(.top, 18)
                .padding(.bottom, 16)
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
                    .font(.callout)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(AtmosphericPrecisionPalette.surfaceElevated, in: Capsule())
                    .overlay(Capsule().strokeBorder(AtmosphericPrecisionPalette.hairline))
                    .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
            }
            .buttonStyle(.plain)
            .padding(.bottom, 12)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// Grows the transcript's render window while earlier items exist above it.
private struct AtmosphericPrecisionShowEarlierButton: View {
    let hiddenCount: Int
    let onShow: () -> Void

    var body: some View {
        Button(action: onShow) {
            Label(
                "Show earlier messages (\(hiddenCount) hidden)",
                systemImage: "chevron.up.2"
            )
                .font(.system(size: 12))
                .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(
                    AtmosphericPrecisionPalette.surfaceSubtle,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(AtmosphericPrecisionPalette.hairline, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .help("Load older messages into the transcript")
    }
}

/// One feed row (issue #148): the fixed timestamp gutter plus the item's
/// bespoke content. `Equatable` so a streaming delta to the tail re-bodies
/// only the changed row.
struct AtmosphericPrecisionFeedRow: View, Equatable {
    let item: ConversationItem
    let gutterDimmed: Bool
    let entryDimmed: [Bool]
    let spawnLineOutcome: SubagentOutcome?
    let voiceClipPlayer: VoiceClipPlayer
    var onRetryVoiceClip: (VoiceClipItem) -> Void
    let onOpenSpawnLine: (SpawnLineItem) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.item == rhs.item
            && lhs.gutterDimmed == rhs.gutterDimmed
            && lhs.entryDimmed == rhs.entryDimmed
            && lhs.spawnLineOutcome == rhs.spawnLineOutcome
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            AtmosphericPrecisionGutterTime(date: item.timestamp, dimmed: gutterDimmed)
            content
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch item {
        case let .startPrompt(prompt):
            AtmosphericPrecisionStartPromptRow(item: prompt)
        case let .user(message):
            AtmosphericPrecisionUserBubble(item: message)
        case let .assistant(message):
            MarkdownBlocksView(blocks: message.blocks)
        case let .activityGroup(group):
            AtmosphericPrecisionActivityGroup(group: group, entryDimmed: entryDimmed)
        case let .compaction(compaction):
            AtmosphericPrecisionCompactionDivider(item: compaction)
        case let .error(error):
            AtmosphericPrecisionErrorLine(item: error)
        case let .spawnLine(spawnLine):
            AtmosphericPrecisionSpawnLine(
                item: spawnLine,
                status: spawnLineOutcome,
                onOpen: onOpenSpawnLine
            )
        case let .voiceClip(clip):
            AtmosphericPrecisionVoiceBubble(
                clip: clip,
                player: voiceClipPlayer,
                onRetryVoiceClip: onRetryVoiceClip
            )
        }
    }
}

/// The tabular left-gutter timestamp (issue #148): 10.5 pt monospaced,
/// right-aligned in the fixed 74 pt column, dimmed to the quaternary tier
/// when the minute repeats the previous row's, with the full tooltip.
struct AtmosphericPrecisionGutterTime: View {
    let date: Date?
    var dimmed: Bool = false

    var body: some View {
        Group {
            if let date {
                Text(TimestampText.clock(date))
                    .help(Text(TimestampText.tooltip(date)))
            } else {
                Text("")
            }
        }
        .font(.system(size: 10.5, design: .monospaced))
        .monospacedDigit()
        .foregroundStyle(
            dimmed
                ? AtmosphericPrecisionPalette.textQuaternary.opacity(0.55)
                : AtmosphericPrecisionPalette.textTertiary
        )
        .lineLimit(1)
        .minimumScaleFactor(0.5)
        .frame(width: 74, alignment: .trailing)
        .padding(.top, 4)
    }
}

/// The collapsed session start prompt (issue #148): a quiet disclosure pill
/// that expands to the full monospaced prompt body.
private struct AtmosphericPrecisionStartPromptRow: View {
    let item: UserMessageItem
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
                    Text("session start prompt")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    AtmosphericPrecisionPalette.surfaceSubtle,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(AtmosphericPrecisionPalette.hairline, lineWidth: 1)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                Text(item.text)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        AtmosphericPrecisionPalette.surfaceSubtle,
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(AtmosphericPrecisionPalette.hairline, lineWidth: 1)
                    )
            }
        }
    }
}

/// The right-aligned user message bubble (issue #148): solid cobalt with
/// white text, the asymmetric 14 / 14 / 4 / 14 corners where the turn meets
/// the canvas, and the soft cobalt lift.
struct AtmosphericPrecisionUserBubble: View {
    let item: UserMessageItem

    static let bubbleShape = UnevenRoundedRectangle(
        topLeadingRadius: 14,
        bottomLeadingRadius: 14,
        bottomTrailingRadius: 4,
        topTrailingRadius: 14,
        style: .continuous
    )

    var body: some View {
        HStack {
            Spacer(minLength: 60)
            Text(item.text)
                .font(.system(size: 13.5))
                .foregroundStyle(AtmosphericPrecisionPalette.userBubbleText)
                .textSelection(.enabled)
                .padding(.horizontal, 13)
                .padding(.vertical, 9)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 620, alignment: .trailing)
                .background(Self.bubbleShape.fill(AtmosphericPrecisionPalette.userBubbleFill))
                .shadow(
                    color: AtmosphericPrecisionPalette.bubbleShadow,
                    radius: 8,
                    y: 2
                )
        }
    }
}

/// The pending user message (issues #43, #148): the same cobalt bubble at a
/// slight transparency, tagged with the delivery-mode pill (steer in the
/// accent, follow-up in amber) until the daemon delivers it.
private struct AtmosphericPrecisionPendingBubble: View {
    @Environment(\.fleetSkin) private var skin
    let pending: PendingMessage
    let isWorking: Bool
    let isWaking: Bool

    var body: some View {
        HStack {
            Spacer(minLength: 60)
            VStack(alignment: .trailing, spacing: 4) {
                Text(pending.text)
                    .font(.system(size: 13.5))
                    .foregroundStyle(AtmosphericPrecisionPalette.userBubbleText)
                    .textSelection(.enabled)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 9)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 620, alignment: .trailing)
                    .background(
                        AtmosphericPrecisionUserBubble.bubbleShape
                            .fill(AtmosphericPrecisionPalette.userBubbleFill)
                    )
                    .shadow(color: AtmosphericPrecisionPalette.bubbleShadow, radius: 8, y: 2)
                    .opacity(0.88)

                HStack(spacing: 5) {
                    AtmosphericPrecisionSpinner()
                    Text(pending.mode.label)
                        .font(.system(size: 10.5, weight: .semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 1.5)
                        .background(
                            Capsule().fill(
                                pending.mode == .followUp
                                    ? AtmosphericPrecisionPalette.amberSoft
                                    : skin.accent.opacity(0.11)
                            )
                        )
                        .foregroundStyle(
                            pending.mode == .followUp
                                ? AtmosphericPrecisionPalette.amber
                                : skin.accent
                        )
                    Text(statusCaption)
                        .font(.system(size: 10.5))
                        .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
                }
            }
        }
    }

    private var statusCaption: String {
        if isWaking { return "waking…" }
        if isWorking { return "queued" }
        return "sending…"
    }
}

/// One playable voice clip bubble (issues #127, #148): right-aligned solid
/// cobalt with the asymmetric corners, a round translucent Play/Pause
/// button, the interactive waveform (idle bars translucent white, played
/// bars solid white; a click or drag seeks), and the duration /
/// transcription meta line.
struct AtmosphericPrecisionVoiceBubble: View {
    let clip: VoiceClipItem
    let player: VoiceClipPlayer
    let onRetryVoiceClip: (VoiceClipItem) -> Void

    private static let barWidth: CGFloat = 4
    private static let barSpacing: CGFloat = 2.5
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
            VStack(alignment: .trailing, spacing: 6) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Button {
                            player.toggle(clip: clip)
                        } label: {
                            Image(systemName: isThisClipPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 10, weight: .bold))
                                .frame(width: 30, height: 30)
                                .background(
                                    Circle().fill(
                                        isHoveringPlay
                                            ? AtmosphericPrecisionPalette.voicePlayHover
                                            : AtmosphericPrecisionPalette.voicePlayTint
                                    )
                                )
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .onHover { hovering in isHoveringPlay = hovering }
                        .help(isThisClipPlaying ? "Pause the clip" : "Play the clip")

                        waveform

                        Text(durationLabel)
                            .font(.system(size: 10.5, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(AtmosphericPrecisionPalette.voiceMetaText)
                            .lineLimit(1)
                    }
                    if clip.isTranscribing || clip.canRetryTranscription {
                        VoiceClipTranscriptionStatus(clip: clip, retryColor: Color.white, onRetry: onRetryVoiceClip)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(AtmosphericPrecisionPalette.voiceMetaText)
                            .padding(.leading, 40)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else if let transcription = clip.transcriptionDuration {
                        Text("transcribed \(VoiceClipDurationFormat.format(transcription))")
                            .font(.system(size: 10.5, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(AtmosphericPrecisionPalette.voiceMetaText)
                            .padding(.leading, 40)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 9)
                .frame(maxWidth: 340, alignment: .leading)
                .background(
                    UnevenRoundedRectangle(
                        topLeadingRadius: 15,
                        bottomLeadingRadius: 15,
                        bottomTrailingRadius: 4,
                        topTrailingRadius: 15,
                        style: .continuous
                    )
                    .fill(AtmosphericPrecisionPalette.userBubbleFill)
                )
                .shadow(color: AtmosphericPrecisionPalette.voiceShadow, radius: 10, y: 3)
            }
        }
    }

    @State private var isHoveringPlay = false

    /// The 24-bar waveform with the playback fill; clicking (or a short
    /// drag) seeks to that fraction of the clip.
    private var waveform: some View {
        let width = CGFloat(clip.waveform.count)
            * (Self.barWidth + Self.barSpacing) - Self.barSpacing
        return HStack(alignment: .center, spacing: Self.barSpacing) {
            ForEach(clip.waveform.indices, id: \.self) { index in
                Capsule()
                    .fill(barColor(at: index))
                    .frame(
                        width: Self.barWidth,
                        height: 4 + 18 * CGFloat(clip.waveform[index])
                    )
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
        guard !clip.waveform.isEmpty else {
            return AtmosphericPrecisionPalette.voiceWaveIdle
        }
        let progress = playbackFraction * Double(clip.waveform.count)
        return Double(index) < progress
            ? AtmosphericPrecisionPalette.voiceWavePlayed
            : AtmosphericPrecisionPalette.voiceWaveIdle
    }

    private var durationLabel: String {
        if isClipLoaded {
            return "\(VoiceClipDurationFormat.format(player.currentTime))"
                + " / \(VoiceClipDurationFormat.format(clip.duration))"
        }
        return VoiceClipDurationFormat.format(clip.duration)
    }
}

/// The two-tier telemetry group (issue #148): a summary pill — `thought
/// 4.2s` in violet, `ran 3 tools (6.8s)` in teal — expanding to the
/// per-entry timeline (kind badge, monospaced label, duration), each entry
/// expanding again to its raw payload.
private struct AtmosphericPrecisionActivityGroup: View {
    @Environment(\.fleetSkin) private var skin
    let group: ActivityGroup
    var entryDimmed: [Bool] = []
    @State private var isExpanded = false
    @State private var expandedEntryIDs: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    if group.entries.contains(where: \.isRunning) {
                        AtmosphericPrecisionSpinner()
                    }
                    if group.entries.contains(where: \.isError) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(skin.statusError)
                    }
                    summaryText
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    AtmosphericPrecisionPalette.surfaceSubtle,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(AtmosphericPrecisionPalette.hairline, lineWidth: 1)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Click to expand per-row activity; click any row for full detail")

            if isExpanded {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(group.entries.enumerated()), id: \.element.id) { index, entry in
                        AtmosphericPrecisionActivityEntryRow(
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
                .padding(.leading, 10)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(AtmosphericPrecisionPalette.hairlineStrong)
                        .frame(width: 1.5)
                }
                .padding(.top, 4)
            }
        }
    }

    /// The summary chips: the thinking duration in violet, the tool run in
    /// teal, falling back to the group's plain summary when a part is
    /// unknown.
    private var summaryText: Text {
        var parts: [Text] = []
        if let thinking = group.thinkingDuration {
            parts.append(
                Text("thought \(DurationFormat.format(thinking))")
                    .foregroundStyle(AtmosphericPrecisionPalette.violet)
                    .fontWeight(.medium)
            )
        }
        if group.toolCount > 0 {
            let toolText = "ran \(group.toolCount) tool\(group.toolCount == 1 ? "" : "s")"
                + (group.toolDuration.map { " (\(DurationFormat.format($0)))" } ?? "")
            if !parts.isEmpty {
                parts.append(Text(" · ").foregroundStyle(AtmosphericPrecisionPalette.textTertiary))
            }
            parts.append(
                Text(toolText)
                    .foregroundStyle(AtmosphericPrecisionPalette.teal)
                    .fontWeight(.medium)
            )
        }
        if parts.isEmpty {
            return Text(group.summary)
                .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
        }
        return parts.reduce(Text(""), +)
    }
}

/// The kind badge's tint pair: THINK violet, TOOL teal, MSG cobalt, HB
/// amber (issue #148's semantic signal reservation).
private struct AtmosphericPrecisionActivityBadge: View {
    let kind: ActivityEntry.Kind

    /// The badge's fill, tint and word per entry kind: THINK violet, TOOL
    /// teal, MSG cobalt, HB amber (the design's reserved signals).
    private var style: (fill: Color, tint: Color, word: String) {
        switch kind {
        case .thinking:
            return (AtmosphericPrecisionPalette.violetSoft, AtmosphericPrecisionPalette.violet, "think")
        case .toolCall:
            return (AtmosphericPrecisionPalette.tealSoft, AtmosphericPrecisionPalette.teal, "tool")
        case .agentMessage, .subagentReply:
            return (AtmosphericPrecisionPalette.accentSoft, AtmosphericPrecisionPalette.accent, "msg")
        case .heartbeat:
            return (AtmosphericPrecisionPalette.amberSoft, AtmosphericPrecisionPalette.amber, "hb")
        case .other:
            return (
                AtmosphericPrecisionPalette.surfaceHover,
                AtmosphericPrecisionPalette.textSecondary,
                "msg"
            )
        }
    }

    var body: some View {
        Text(style.word.uppercased())
            .font(.system(size: 10, weight: .semibold))
            .tracking(0.3)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(style.fill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .foregroundStyle(style.tint)
    }
}

/// One entry of the expanded telemetry timeline (issue #148): the entry's
/// own gutter time, the kind badge, the monospaced one-line label and the
/// duration; a click expands the raw payload in the code-surface card.
private struct AtmosphericPrecisionActivityEntryRow: View {
    @Environment(\.fleetSkin) private var skin
    let entry: ActivityEntry
    let dimmed: Bool
    let isExpanded: Bool
    let onToggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(action: onToggle) {
                HStack(spacing: 8) {
                    if let timestamp = entry.timestamp {
                        Text(TimestampText.clock(timestamp))
                            .font(.system(size: 10, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(
                                dimmed
                                    ? AtmosphericPrecisionPalette.textQuaternary.opacity(0.55)
                                    : AtmosphericPrecisionPalette.textQuaternary
                            )
                            .frame(width: 34, alignment: .leading)
                    } else {
                        Color.clear.frame(width: 34)
                    }
                    AtmosphericPrecisionActivityBadge(kind: entry.kind)
                    if entry.isRunning {
                        AtmosphericPrecisionSpinner()
                    } else if entry.isError {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(skin.statusError)
                    }
                    Text(entry.title)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(
                            entry.isError
                                ? skin.statusError
                                : AtmosphericPrecisionPalette.textSecondary
                        )
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    if let duration = entry.duration {
                        Text(DurationFormat.format(duration))
                            .font(.system(size: 11, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Click to inspect full detail")

            if isExpanded {
                Group {
                    if entry.detail.isEmpty {
                        Text("(no detail)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
                    } else {
                        ScrollView(.horizontal, showsIndicators: true) {
                            Text(entry.detail)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    AtmosphericPrecisionPalette.codeBackground,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(AtmosphericPrecisionPalette.hairline, lineWidth: 1)
                )
                .padding(.leading, 42)
            }
        }
    }
}

/// The compaction divider (issue #148): flanking hairlines around the
/// pill-tagged label with the compacted token count.
private struct AtmosphericPrecisionCompactionDivider: View {
    let item: CompactionItem

    private var label: String {
        if let tokens = item.tokensBefore {
            return "\(item.label) · \(TokenCountFormat.format(tokens))"
        }
        return item.label
    }

    var body: some View {
        HStack(spacing: 12) {
            Rectangle()
                .fill(AtmosphericPrecisionPalette.hairline)
                .frame(height: 1)
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
                .padding(.horizontal, 9)
                .padding(.vertical, 2)
                .background(
                    Capsule().fill(AtmosphericPrecisionPalette.surfaceSubtle)
                )
                .overlay(Capsule().strokeBorder(AtmosphericPrecisionPalette.hairline, lineWidth: 1))
                .fixedSize()
            Rectangle()
                .fill(AtmosphericPrecisionPalette.hairline)
                .frame(height: 1)
        }
        .padding(.vertical, 6)
    }
}

/// The failed-turn error line (issue #148): crimson icon and text.
private struct AtmosphericPrecisionErrorLine: View {
    @Environment(\.fleetSkin) private var skin
    let item: ErrorItem

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 12))
            Text(item.message)
                .font(.system(size: 13))
                .textSelection(.enabled)
        }
        .foregroundStyle(skin.statusError)
        .padding(.vertical, 2)
    }
}

/// The clickable subagent spawn line (issues #52, #148): the mono cobalt
/// branch glyph, the worker's name, its live outcome pill, and the Open
/// affordance; the error state turns the whole line crimson.
private struct AtmosphericPrecisionSpawnLine: View {
    @Environment(\.fleetSkin) private var skin
    let item: SpawnLineItem
    let status: SubagentOutcome?
    let onOpen: (SpawnLineItem) -> Void

    var body: some View {
        Button {
            onOpen(item)
        } label: {
            HStack(spacing: 8) {
                Text("⑂")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                Text(item.name)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("·")
                AtmosphericPrecisionOutcomePill(outcome: status)
                Spacer(minLength: 2)
                Text("Open ›")
                    .font(.system(size: 12, weight: .medium))
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(
                AtmosphericPrecisionPalette.surfaceSubtle,
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(
                        status == .error
                            ? AtmosphericPrecisionPalette.red.opacity(0.28)
                            : AtmosphericPrecisionPalette.hairline,
                        lineWidth: 1
                    )
            )
            .contentShape(Rectangle())
            .modifier(AtmosphericPrecisionHoverFill(
                fill: status == .error
                    ? AtmosphericPrecisionPalette.redSoft
                    : AtmosphericPrecisionPalette.accentSoft,
                resting: AtmosphericPrecisionPalette.textPrimary,
                hovered: AtmosphericPrecisionPalette.textPrimary,
                cornerRadius: 9
            ))
        }
        .buttonStyle(.plain)
        .disabled(status == nil)
        .opacity(status == nil ? 0.55 : 1)
        .help(status == nil ? "Subagent not listed in the roster yet" : "Open \(item.name)")
    }
}

/// The outcome pill (issue #148): running in cobalt (with the spinner),
/// idle in slate, done in emerald, error in crimson — the design's
/// reserved semantic signals. `nil` (unknown) renders nothing.
struct AtmosphericPrecisionOutcomePill: View {
    @Environment(\.fleetSkin) private var skin
    let outcome: SubagentOutcome?

    var body: some View {
        if let outcome {
            HStack(spacing: 4) {
                if outcome == .running {
                    AtmosphericPrecisionSpinner()
                }
                Text(label)
                    .font(.system(size: 10, weight: .semibold))
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(fill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .foregroundStyle(tint)
        }
    }

    private var label: String {
        switch outcome {
        case .running: return "running"
        case .idle: return "idle"
        case .done: return "done"
        case .cancelled: return "cancelled"
        case .error: return "error"
        case nil: return ""
        }
    }

    private var fill: Color {
        switch outcome {
        case .running: return skin.accent.opacity(0.11)
        case .idle: return AtmosphericPrecisionPalette.surfaceSubtle
        case .done: return AtmosphericPrecisionPalette.greenSoft
        case .cancelled: return AtmosphericPrecisionPalette.surfaceSubtle
        case .error: return AtmosphericPrecisionPalette.redSoft
        case nil: return .clear
        }
    }

    private var tint: Color {
        switch outcome {
        case .running: return skin.accent
        case .idle: return AtmosphericPrecisionPalette.textSecondary
        case .done: return AtmosphericPrecisionPalette.green
        case .cancelled: return AtmosphericPrecisionPalette.textSecondary
        case .error: return skin.statusError
        case nil: return .clear
        }
    }
}

/// The working indicator row (issue #148): the cobalt spinner with the
/// live activity summary of the last telemetry group.
private struct AtmosphericPrecisionWorkingRow: View {
    let items: [ConversationItem]

    var body: some View {
        HStack(spacing: 8) {
            AtmosphericPrecisionSpinner()
            Text(label)
                .font(.system(size: 13))
                .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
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
