import FleetCore
import SwiftUI

/// Right pane: read-only live conversation view for the selected bot
/// (requirements/product.md P1, P5).
struct ConversationView: View {
    let viewModel: FleetViewModel

    var body: some View {
        if let bot = viewModel.selectedBot {
            VStack(spacing: 0) {
                ConversationHeaderView(
                    bot: bot,
                    isWorking: viewModel.isSelectedBotWorking,
                    connectionState: viewModel.connectionState,
                    isDemoMode: viewModel.isDemoMode
                )
                Divider()
                contentBody(for: bot)
            }
        } else {
            ContentUnavailableView("No bot selected", systemImage: "message")
        }
    }

    @ViewBuilder
    private func contentBody(for bot: Bot) -> some View {
        let items = viewModel.conversation.items
        switch viewModel.connectionState {
        case .none:
            ContentUnavailableView("No bot selected", systemImage: "message")

        case .offline where items.isEmpty:
            ContentUnavailableView(
                "\(bot.name) is offline",
                systemImage: "moon.zzz",
                description: Text("No live session in the daemon. History appears automatically once the bot is online.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .attaching where items.isEmpty:
            VStack(spacing: 10) {
                ProgressView()
                Text("Attaching to \(bot.name)…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case let .error(reason) where items.isEmpty:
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
                    botName: bot.name,
                    sessionId: bot.sessionId,
                    items: items,
                    isWorking: viewModel.isSelectedBotWorking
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
    let bot: Bot
    let isWorking: Bool
    let connectionState: ConversationConnectionState
    let isDemoMode: Bool

    var body: some View {
        HStack(spacing: 10) {
            StatusDotView(isOnline: bot.isOnline)
            VStack(alignment: .leading, spacing: 1) {
                Text(bot.name)
                    .font(.headline)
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
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var statusLabel: String {
        if !bot.isOnline {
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

private struct ConversationTranscriptList: View {
    let botName: String
    let sessionId: String
    let items: [ConversationItem]
    let isWorking: Bool

    private let bottomID = "conversation-bottom-anchor"

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if items.isEmpty && !isWorking {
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

                    Color.clear
                        .frame(height: 1)
                        .id(bottomID)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
            .onAppear {
                proxy.scrollTo(bottomID, anchor: .bottom)
            }
            .onChange(of: sessionId) { _, _ in
                proxy.scrollTo(bottomID, anchor: .bottom)
            }
            .onChange(of: items.last?.id) { _, _ in
                withAnimation(.easeOut(duration: 0.15)) {
                    proxy.scrollTo(bottomID, anchor: .bottom)
                }
            }
            .onChange(of: isWorking) { _, nowWorking in
                if nowWorking {
                    proxy.scrollTo(bottomID, anchor: .bottom)
                }
            }
        }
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
