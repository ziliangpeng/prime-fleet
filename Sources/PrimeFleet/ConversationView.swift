import FleetCore
import SwiftUI

/// Right pane: live conversation view and multi-line input bar for the selected
/// sidebar row (bot or session; product.md P1, P5, P6, P7).
/// (requirements/product.md P1, P5, P6, P7).
struct ConversationView: View {
    let viewModel: FleetViewModel

    var body: some View {
        if let entry = viewModel.selectedEntry {
            VStack(spacing: 0) {
                ConversationHeaderView(
                    entry: entry,
                    isWorking: viewModel.isSelectedEntryWorking,
                    isWaking: viewModel.isWaking(entry.key),
                    connectionState: viewModel.connectionState,
                    isDemoMode: viewModel.isDemoMode,
                    onOpenInTerminal: {
                        Task { await viewModel.openInTerminal(entry.key) }
                    }
                )
                Divider()
                if let terminalError = viewModel.terminalError {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(.caption)
                        Text(terminalError)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .lineLimit(2)
                        Spacer()
                        Button {
                            viewModel.clearTerminalError()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(Color.red.opacity(0.08))
                    Divider()
                }
                contentBody(for: entry)
                Divider()
                InputBarView(viewModel: viewModel, entry: entry)
            }
        } else {
            ContentUnavailableView("Nothing selected", systemImage: "message")
        }
    }

    @ViewBuilder
    private func contentBody(for entry: SidebarEntry) -> some View {
        let items = viewModel.conversation.items
        let pending = viewModel.pendingMessages(for: entry.key)
        let isWaking = viewModel.isWaking(entry.key)

        switch viewModel.connectionState {
        case .none:
            ContentUnavailableView("Nothing selected", systemImage: "message")

        case .offline where items.isEmpty && pending.isEmpty && !isWaking:
            ContentUnavailableView(
                "\(entry.displayName) is offline",
                systemImage: "moon.zzz",
                description: Text("No live session in the daemon. Send a message to wake it automatically.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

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
                    pendingMessages: pending,
                    isWorking: viewModel.isSelectedEntryWorking,
                    isWaking: isWaking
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
            .background(Color.orange.opacity(0.1))
            Divider()

        case let .error(reason):
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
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
            .background(Color.orange.opacity(0.1))
            Divider()

        default:
            EmptyView()
        }
    }
}

private struct ConversationHeaderView: View {
    let entry: SidebarEntry
    let isWorking: Bool
    let isWaking: Bool
    let connectionState: ConversationConnectionState
    let isDemoMode: Bool
    let onOpenInTerminal: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            StatusDotView(isOnline: entry.isOnline)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.displayName)
                    .font(.headline)
                    .italic(entry.isDisplayNameDerived)
                Text(statusLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if isDemoMode {
                Text("Fixtures Demo")
                    .font(.caption2)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                    .foregroundStyle(Color.accentColor)
            }
            Button(action: onOpenInTerminal) {
                Image(systemName: "terminal")
            }
            .buttonStyle(.borderless)
            .help("Open in Terminal")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var statusLabel: String {
        if isWaking {
            return "waking…"
        }
        if !entry.isOnline {
            return "offline"
        }
        switch connectionState {
        case .attaching: return "attaching…"
        case .reconnecting: return "reconnecting…"
        case .error: return "connection error"
        case .offline: return "offline"
        case .attached, .none:
            return isWorking ? "online · working" : "online"
        }
    }
}

/// Transcript list with follow-at-bottom behaviour (issue #35): new output
/// auto-scrolls only while the user is at the bottom. Scrolled up to read
/// history, the position stays, a "New messages" button appears, and following
/// resumes on click, on send, or when another row/session is selected.
private struct ConversationTranscriptList: View {
    let entryName: String
    let sessionId: String
    let items: [ConversationItem]
    let pendingMessages: [PendingMessage]
    let isWorking: Bool
    let isWaking: Bool

    /// Pure follow/at-bottom state (see `ConversationFollowState`).
    @State private var follow = ConversationFollowState()
    @State private var viewportHeight: CGFloat = 0
    @State private var anchorBottomY: CGFloat?

    private let bottomID = "conversation-bottom-anchor"
    private let coordinateSpaceName = "conversation-transcript"

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if items.isEmpty && pendingMessages.isEmpty && !isWorking && !isWaking {
                        Text("No messages in this session yet.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.top, 24)
                    }

                    ForEach(items) { item in
                        ConversationItemRow(item: item)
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

                    // Bottom anchor: scroll target and geometry probe for the
                    // at-bottom measurement (issue #35).
                    Color.clear
                        .frame(height: 1)
                        .id(bottomID)
                        .background(
                            GeometryReader { geo in
                                Color.clear.preference(
                                    key: TranscriptBottomAnchorPreferenceKey.self,
                                    value: geo.frame(in: .named(coordinateSpaceName)).maxY
                                )
                            }
                        )
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
            .coordinateSpace(name: coordinateSpaceName)
            .background(
                GeometryReader { geo in
                    Color.clear.preference(
                        key: TranscriptViewportHeightPreferenceKey.self,
                        value: geo.size.height
                    )
                }
            )
            .overlay(alignment: .bottom) {
                newMessagesButton(proxy: proxy)
            }
            .animation(.easeOut(duration: 0.2), value: follow.hasNewMessages)
            .onAppear {
                follow.resumeFollowing()
                scrollToBottom(proxy)
            }
            .onChange(of: sessionId) { _, _ in
                // Selecting another bot/session jumps to the bottom as before.
                follow.resumeFollowing()
                scrollToBottom(proxy)
            }
            .onChange(of: items) { _, _ in
                if follow.contentArrived() {
                    scrollToBottom(proxy)
                }
            }
            .onChange(of: pendingMessages.count) { oldCount, newCount in
                if newCount > oldCount {
                    // The user just sent a message: jump to the bottom.
                    follow.resumeFollowing()
                    scrollToBottom(proxy)
                }
            }
            .onChange(of: isWorking) { _, nowWorking in
                if nowWorking, follow.contentArrived() {
                    scrollToBottom(proxy)
                }
            }
            .onChange(of: isWaking) { _, nowWaking in
                if nowWaking, follow.contentArrived() {
                    scrollToBottom(proxy)
                }
            }
            .onPreferenceChange(TranscriptBottomAnchorPreferenceKey.self) { bottomY in
                anchorBottomY = bottomY
                observeGeometry()
            }
            .onPreferenceChange(TranscriptViewportHeightPreferenceKey.self) { height in
                viewportHeight = height
                observeGeometry()
            }
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        withAnimation(.easeOut(duration: 0.15)) {
            proxy.scrollTo(bottomID, anchor: .bottom)
        }
        scheduleSettleReobservation()
    }

    /// Re-observe the geometry once a programmatic scroll has had time to
    /// settle. The follow state clears its settling latch only from a geometry
    /// reading; when the scroll is a no-op (content shorter than the viewport,
    /// already at the bottom) no reading ever arrives and the latch would stick
    /// set forever. Feeding the current stored readings again is idempotent:
    /// an at-bottom reading clears the latch, a mid-flight reading just
    /// updates the settling baseline.
    private func scheduleSettleReobservation() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            observeGeometry()
        }
    }

    /// Feed the measured distance from the bottom of the visible area to the
    /// bottom of the content into the follow state. The sign convention lives
    /// in `ConversationFollowState.bottomDistance` (positive = scrolled up);
    /// a missing anchor reading (`nil`, the lazy list dropped the bottom anchor
    /// while scrolled far up) is passed through so the follow state can stop
    /// following on it.
    private func observeGeometry() {
        guard viewportHeight > 0 else { return }
        follow.observeBottomDistance(
            anchorBottomY.map {
                ConversationFollowState.bottomDistance(anchorMaxY: $0, viewportHeight: viewportHeight)
            }
        )
    }

    /// Small floating button shown when content arrived while the user was
    /// scrolled up (issue #35); clicking it jumps to the bottom and resumes
    /// following.
    @ViewBuilder
    private func newMessagesButton(proxy: ScrollViewProxy) -> some View {
        if follow.hasNewMessages {
            Button {
                follow.resumeFollowing()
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

/// Bottom edge of the transcript content in the scroll view's coordinate space;
/// `nil` while the anchor is not measured (a lazy list keeps it offscreen).
private struct TranscriptBottomAnchorPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat? = nil
    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        value = nextValue() ?? value
    }
}

/// Height of the transcript scroll view's visible area.
private struct TranscriptViewportHeightPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct PendingMessageBubble: View {
    let pending: PendingMessage
    let isWorking: Bool
    let isWaking: Bool

    var body: some View {
        HStack {
            Spacer(minLength: 60)
            VStack(alignment: .trailing, spacing: 3) {
                Text(pending.text)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(
                                Color.accentColor.opacity(0.35),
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

private struct ConversationItemRow: View {
    let item: ConversationItem

    var body: some View {
        switch item {
        case let .startPrompt(prompt):
            StartPromptRow(item: prompt)
        case let .user(message):
            UserMessageBubble(item: message)
        case let .assistant(message):
            AssistantMessageView(item: message)
        case let .activityGroup(group):
            ActivityGroupView(group: group)
        case let .compaction(compaction):
            CompactionDividerView(item: compaction)
        case let .error(error):
            ErrorLineView(item: error)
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
    let item: UserMessageItem

    var body: some View {
        HStack {
            Spacer(minLength: 60)
            Text(item.text)
                .textSelection(.enabled)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 12))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct AssistantMessageView: View {
    let item: AssistantMessageItem

    var body: some View {
        MarkdownBlocksView(blocks: item.blocks)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ActivityGroupView: View {
    let group: ActivityGroup
    @State private var isExpanded = false
    @State private var expandedEntryIDs: Set<String> = []

    var body: some View {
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
                            .foregroundStyle(.red)
                    }
                }
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(group.entries) { entry in
                        ActivityEntryRow(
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
                    }
                }
                .padding(.leading, 14)
            }
        }
    }

    private var groupHeaderLabel: String {
        if let duration = group.duration {
            return "\(group.summary) (\(DurationFormat.format(duration)))"
        }
        return group.summary
    }
}

private struct ActivityEntryRow: View {
    let entry: ActivityEntry
    let isExpanded: Bool
    let onToggle: () -> Void

    var body: some View {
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
                            .foregroundStyle(.red)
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
    let item: CompactionItem

    var body: some View {
        HStack(spacing: 10) {
            Rectangle()
                .fill(Color.secondary.opacity(0.25))
                .frame(height: 1)
            Text(label)
                .font(.caption)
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
    let item: ErrorItem

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.caption)
            Text(item.message)
                .font(.callout)
                .textSelection(.enabled)
        }
        .foregroundStyle(.red)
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
