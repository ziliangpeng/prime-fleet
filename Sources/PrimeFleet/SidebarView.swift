import FleetCore
import SwiftUI

/// Left sidebar: Pinned (user-ordered via drag) and Recent (automatically ordered)
/// sections, plus daemon error status at the bottom (requirements/product.md P2–P4).
struct SidebarView: View {
    let viewModel: FleetViewModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var commandKeyMonitor = CommandKeyMonitor()

    private var selectionBinding: Binding<String?> {
        Binding(
            get: { viewModel.selectedBotName },
            set: { newValue in
                if newValue != viewModel.selectedBotName {
                    viewModel.selectBot(newValue)
                }
            }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            if viewModel.hasLoadedRoster
                && viewModel.pinnedBots.isEmpty
                && viewModel.recentBots.isEmpty
            {
                ContentUnavailableView(
                    "No active bots",
                    systemImage: "tray",
                    description: Text("Active entries from fleet.json appear here automatically.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    List(selection: selectionBinding) {
                        if !viewModel.pinnedBots.isEmpty {
                            Section("Pinned") {
                                ForEach(viewModel.pinnedBots, id: \.name) { bot in
                                    SidebarRowView(
                                        bot: bot,
                                        isWorking: viewModel.isWorking(bot),
                                        isUnread: viewModel.isUnread(bot.name),
                                        now: context.date,
                                        shortcutNumber: commandKeyMonitor.isCommandHeld
                                            ? viewModel.shortcutNumber(for: bot) : nil
                                    )
                                    .tag(bot.name)
                                    .listRowBackground(
                                        pinnedRowBackground(isSelected: viewModel.selectedBotName == bot.name)
                                    )
                                    .contextMenu {
                                        Button("Unpin") {
                                            viewModel.unpin(bot.name)
                                        }
                                        Button("Open in Terminal") {
                                            Task { await viewModel.openInTerminal(bot.name) }
                                        }
                                    }
                                }
                                .onMove { source, destination in
                                    viewModel.movePinned(fromOffsets: source, toOffset: destination)
                                }
                            }
                        }

                        if !viewModel.recentBots.isEmpty {
                            Section("Recent") {
                                ForEach(viewModel.recentBots, id: \.name) { bot in
                                    SidebarRowView(
                                        bot: bot,
                                        isWorking: viewModel.isWorking(bot),
                                        isUnread: viewModel.isUnread(bot.name),
                                        now: context.date,
                                        shortcutNumber: commandKeyMonitor.isCommandHeld
                                            ? viewModel.shortcutNumber(for: bot) : nil
                                    )
                                    .tag(bot.name)
                                    .contextMenu {
                                        Button("Pin") {
                                            viewModel.pin(bot.name)
                                        }
                                        Button("Open in Terminal") {
                                            Task { await viewModel.openInTerminal(bot.name) }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .listStyle(.sidebar)
                }
            }

            if let failure = viewModel.rosterFailure {
                Divider()
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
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
    }

    private var pinnedRowTint: Color {
        Color.blue.opacity(colorScheme == .dark ? 0.18 : 0.12)
    }

    private func pinnedRowBackground(isSelected: Bool) -> some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(isSelected ? Color.clear : pinnedRowTint)
            .padding(.horizontal, 10)
            .padding(.vertical, 1)
    }

    private func failureBannerTitle(_ failure: RosterFailure) -> String {
        switch failure {
        case .daemonUnreachable: return "daemon unreachable"
        case .fleetFileUnreadable: return "fleet.json unreadable"
        }
    }
}

private struct SidebarRowView: View {
    let bot: Bot
    let isWorking: Bool
    let isUnread: Bool
    let now: Date
    /// The Cmd+1…9 shortcut number to badge the row with while Command is held,
    /// or `nil` (not held, or beyond the ninth visible bot) (P4).
    let shortcutNumber: Int?

    var body: some View {
        HStack(spacing: 8) {
            StatusDotView(isOnline: bot.isOnline)

            Text(bot.name)
                .lineLimit(1)
                .truncationMode(.tail)
                .fontWeight(isUnread ? .semibold : .regular)

            Spacer(minLength: 4)

            if isWorking {
                HStack(spacing: 4) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("working")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if let lastActivity = bot.lastActivityAt {
                Text(RelativeTime.format(lastActivity, relativeTo: now))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            if isUnread {
                Circle()
                    .fill(Color.accentColor)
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
        }
        .padding(.vertical, 2)
        .opacity(bot.isOnline ? 1.0 : 0.5)
    }
}

struct StatusDotView: View {
    let isOnline: Bool

    var body: some View {
        if isOnline {
            Circle()
                .fill(Color.green)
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
