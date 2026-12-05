import FleetCore
import SwiftUI

/// The status caption under the conversation header's name (issue #136):
/// extracted from the Classic header so the Field Index ledger strip shows
/// the exact same words and the two skins can never disagree.
enum ConversationStatusCaption {
    static func label(
        isWorking: Bool,
        isWaking: Bool,
        isOnline: Bool,
        connectionState: ConversationConnectionState
    ) -> String {
        if isWaking {
            return "waking…"
        }
        if !isOnline {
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

/// The conversation pane's header, as a structural slot keyed by the active
/// skin (issue #136). The switch is exhaustive with no `default:` — adding a
/// skin without deciding its header is a compile error. `.classic` keeps the
/// existing compact header and its system divider byte-for-byte; `.fieldIndex`
/// renders the archival ledger strip (which draws its own bottom hairline).
struct ConversationHeaderSlot: View {
    @Environment(\.fleetSkin) private var skin
    let entry: SidebarEntry
    let isWorking: Bool
    let isWaking: Bool
    let connectionState: ConversationConnectionState
    let isDemoMode: Bool
    /// The current model label for the ledger strip (`entry.status?.modelName`).
    let modelName: String?

    var body: some View {
        switch skin.id {
        case .classic:
            ConversationHeaderView(
                entry: entry,
                isWorking: isWorking,
                isWaking: isWaking,
                connectionState: connectionState,
                isDemoMode: isDemoMode
            )
            Divider()
        case .fieldIndex:
            FieldIndexLedgerHeaderView(
                entry: entry,
                isWorking: isWorking,
                isWaking: isWaking,
                connectionState: connectionState,
                isDemoMode: isDemoMode,
                modelName: modelName
            )
        }
    }
}

/// The Classic skin's compact header (issue #133 wiring, unchanged look):
/// status dot, name, status caption, and the fixtures-demo pill.
struct ConversationHeaderView: View {
    @Environment(\.fleetSkin) private var skin
    let entry: SidebarEntry
    let isWorking: Bool
    let isWaking: Bool
    let connectionState: ConversationConnectionState
    let isDemoMode: Bool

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
                    .background(skin.accent.opacity(0.14), in: Capsule())
                    .foregroundStyle(skin.accent)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var statusLabel: String {
        ConversationStatusCaption.label(
            isWorking: isWorking,
            isWaking: isWaking,
            isOnline: entry.isOnline,
            connectionState: connectionState
        )
    }
}

/// The Field Index ledger header strip (issue #136): a moss-tinted archival
/// strip over the conversation pane carrying the ledger's running head —
/// status dot and caption, the list-kind badge (`BOT` / `SESSION`), and the
/// current model — closed by its own bottom hairline.
private struct FieldIndexLedgerHeaderView: View {
    @Environment(\.fleetSkin) private var skin
    let entry: SidebarEntry
    let isWorking: Bool
    let isWaking: Bool
    let connectionState: ConversationConnectionState
    let isDemoMode: Bool
    let modelName: String?

    private var statusLabel: String {
        ConversationStatusCaption.label(
            isWorking: isWorking,
            isWaking: isWaking,
            isOnline: entry.isOnline,
            connectionState: connectionState
        )
    }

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
            Text(entry.kind == .bots ? "BOT" : "SESSION")
                .font(.caption2)
                .monospaced()
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(skin.accent.opacity(0.14), in: Capsule())
                .foregroundStyle(skin.accent)
            Spacer(minLength: 12)
            if let modelName {
                Text(modelName)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
            }
            if isDemoMode {
                Text("Fixtures Demo")
                    .font(.caption2)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(skin.accent.opacity(0.14), in: Capsule())
                    .foregroundStyle(skin.accent)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(skin.pinnedRowTint)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(skin.hairlineColor)
                .frame(height: skin.hairlineWidth)
        }
    }
}
