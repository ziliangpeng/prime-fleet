import FleetCore
import SwiftUI

/// Left sidebar: the Bots / Sessions segmented control (issue #24), then the
/// visible list's Pinned (user-ordered via drag) and Recent (automatically
/// ordered) sections, plus daemon error status at the bottom (product.md P2–P4).
struct SidebarView: View {
    let viewModel: FleetViewModel
    let newSessionFlow: NewSessionFlow
    @Environment(\.colorScheme) private var colorScheme
    @State private var commandKeyMonitor = CommandKeyMonitor()

    private var listBinding: Binding<SidebarListKind> {
        Binding(
            get: { viewModel.visibleList },
            set: { viewModel.setVisibleList($0) }
        )
    }

    private var selectionBinding: Binding<String?> {
        Binding(
            get: { viewModel.selectedKey },
            set: { newValue in
                if newValue != viewModel.selectedKey {
                    viewModel.select(newValue)
                }
            }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("Sidebar list", selection: listBinding) {
                    Text("Bots").tag(SidebarListKind.bots)
                    Text("Sessions").tag(SidebarListKind.sessions)
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
                .labelsHidden()
                .help("Ctrl+Tab switches between Bots and Sessions")

                // Issue #27: create a new root session through the daemon;
                // only offered where the result is shown.
                if viewModel.visibleList == .sessions {
                    Button {
                        newSessionFlow.present()
                    } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help("New Session (Cmd+N)")
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 6)

            if viewModel.hasLoadedRoster
                && viewModel.pinnedEntries.isEmpty
                && viewModel.recentEntries.isEmpty
            {
                emptyState
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    List(selection: selectionBinding) {
                        if !viewModel.pinnedEntries.isEmpty {
                            Section("Pinned") {
                                ForEach(viewModel.pinnedEntries, id: \.key) { entry in
                                    SidebarRowView(
                                        entry: entry,
                                        isWorking: viewModel.isWorking(entry),
                                        isUnread: viewModel.isUnread(entry.key),
                                        now: context.date,
                                        shortcutNumber: commandKeyMonitor.isCommandHeld
                                            ? viewModel.shortcutNumber(for: entry) : nil
                                    )
                                    .tag(entry.key)
                                    .listRowBackground(
                                        pinnedRowBackground(isSelected: viewModel.selectedKey == entry.key)
                                    )
                                    .contextMenu {
                                        Button("Unpin") {
                                            viewModel.unpin(entry.key)
                                        }
                                        Button("Open in Terminal") {
                                            Task { await viewModel.openInTerminal(entry.key) }
                                        }
                                    }
                                }
                                .onMove { source, destination in
                                    viewModel.movePinned(fromOffsets: source, toOffset: destination)
                                }
                            }
                        }

                        if !viewModel.recentEntries.isEmpty {
                            Section("Recent") {
                                ForEach(viewModel.recentEntries, id: \.key) { entry in
                                    SidebarRowView(
                                        entry: entry,
                                        isWorking: viewModel.isWorking(entry),
                                        isUnread: viewModel.isUnread(entry.key),
                                        now: context.date,
                                        shortcutNumber: commandKeyMonitor.isCommandHeld
                                            ? viewModel.shortcutNumber(for: entry) : nil
                                    )
                                    .tag(entry.key)
                                    .contextMenu {
                                        Button("Pin") {
                                            viewModel.pin(entry.key)
                                        }
                                        Button("Open in Terminal") {
                                            Task { await viewModel.openInTerminal(entry.key) }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .listStyle(.sidebar)
                    // Issue #26: with the sidebar list focused (e.g. after
                    // clicking a row), Left shows Bots and Right shows Sessions;
                    // the composer never sees these, so its caret keys are
                    // untouched. Up/Down row selection is not intercepted.
                    .onKeyPress(.leftArrow) {
                        viewModel.setVisibleList(.bots)
                        return .handled
                    }
                    .onKeyPress(.rightArrow) {
                        viewModel.setVisibleList(.sessions)
                        return .handled
                    }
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

    @ViewBuilder
    private var emptyState: some View {
        switch viewModel.visibleList {
        case .bots:
            ContentUnavailableView(
                "No active bots",
                systemImage: "tray",
                description: Text("Active entries from fleet.json appear here automatically.")
            )
        case .sessions:
            ContentUnavailableView(
                "No other sessions",
                systemImage: "tray",
                description: Text("Root Prime Agent sessions that are not bots appear here.")
            )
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
        case .cliNotFound: return "prime-agent CLI not found — set PRIME_FLEET_CLI"
        }
    }
}

private struct SidebarRowView: View {
    let entry: SidebarEntry
    let isWorking: Bool
    let isUnread: Bool
    let now: Date
    /// The Cmd+1…9 shortcut number to badge the row with while Command is held,
    /// or `nil` (not held, or beyond the ninth visible row) (P4).
    let shortcutNumber: Int?

    var body: some View {
        HStack(spacing: 8) {
            StatusDotView(isOnline: entry.isOnline)

            Text(entry.displayName)
                .lineLimit(1)
                .truncationMode(.tail)
                .italic(entry.isDisplayNameDerived)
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
            } else if let lastActivity = entry.lastActivityAt {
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
        .opacity(entry.isOnline ? 1.0 : 0.5)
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
