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
/// skin (issue #136, #139). The switch is exhaustive with no `default:` —
/// adding a skin without deciding its header is a compile error. `.classic`
/// keeps the existing compact header and its system divider byte-for-byte;
/// `.fieldIndex` renders the archival ledger strip; the studio skins (#139)
/// each get their own treatment. Every variant closes with the in-window
/// `SkinPickerMenu` (issue #139) on its trailing edge.
struct ConversationHeaderSlot: View {
    @Environment(\.fleetSkin) private var skin
    let entry: SidebarEntry
    let isWorking: Bool
    let isWaking: Bool
    let connectionState: ConversationConnectionState
    let isDemoMode: Bool
    /// The current model label for the header strips (`entry.status?.modelName`).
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
        case .atmosphericPrecision:
            AtmosphericPrecisionHeaderView(
                entry: entry,
                isWorking: isWorking,
                isWaking: isWaking,
                connectionState: connectionState,
                isDemoMode: isDemoMode,
                modelName: modelName
            )
        case .quietInstrument:
            QuietInstrumentHeaderView(
                entry: entry,
                isWorking: isWorking,
                isWaking: isWaking,
                connectionState: connectionState,
                isDemoMode: isDemoMode,
                modelName: modelName
            )
        case .emberGraphite:
            EmberGraphiteHeaderView(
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
            SkinPickerMenu()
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
            SkinPickerMenu()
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

/// The Atmospheric Precision header (issue #139): a clean white/slate
/// precision bar — a cobalt live dot, the name and status caption, a crisp
/// capsule model pill in the accent, closed by a subtle bottom hairline.
private struct AtmosphericPrecisionHeaderView: View {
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
            // The cobalt live dot: filled cobalt when online, a hollow ring
            // when offline.
            if entry.isOnline {
                Circle()
                    .fill(skin.accent)
                    .frame(width: 8, height: 8)
                    .accessibilityLabel("Online")
            } else {
                Circle()
                    .stroke(Color.secondary, lineWidth: 1.5)
                    .frame(width: 8, height: 8)
                    .accessibilityLabel("Offline")
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.displayName)
                    .font(.headline)
                    .italic(entry.isDisplayNameDerived)
                Text(statusLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            if let modelName {
                Text(modelName)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(skin.accent.opacity(0.12), in: Capsule())
                    .foregroundStyle(skin.accent)
            }
            if isDemoMode {
                Text("Fixtures Demo")
                    .font(.caption2)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(skin.accent.opacity(0.12), in: Capsule())
                    .foregroundStyle(skin.accent)
            }
            SkinPickerMenu()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(skin.sidebarBackground)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(skin.hairlineColor)
                .frame(height: skin.hairlineWidth)
        }
    }
}

/// The Quiet Instrument header (issue #139): an ultra-quiet monochrome
/// instrument strip — a muted iris dot, the name with an understated
/// secondary status caption and model label, nothing louder.
private struct QuietInstrumentHeaderView: View {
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
            // The muted iris dot: soft accent when online, a fainter ring
            // when offline.
            if entry.isOnline {
                Circle()
                    .fill(skin.accent.opacity(0.8))
                    .frame(width: 8, height: 8)
                    .accessibilityLabel("Online")
            } else {
                Circle()
                    .stroke(Color.secondary.opacity(0.6), lineWidth: 1.5)
                    .frame(width: 8, height: 8)
                    .accessibilityLabel("Offline")
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.displayName)
                    .font(.headline)
                    .italic(entry.isDisplayNameDerived)
                Text(statusLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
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
                    .background(skin.accent.opacity(0.12), in: Capsule())
                    .foregroundStyle(skin.accent)
            }
            SkinPickerMenu()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(skin.sidebarBackground)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(skin.hairlineColor)
                .frame(height: skin.hairlineWidth)
        }
    }
}

/// The Ember & Graphite header (issue #139): a graphite studio cockpit bar —
/// a warm ember accent indicator bar on the leading edge, monospaced
/// uppercase metadata, closed by a hairline.
private struct EmberGraphiteHeaderView: View {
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
            // The warm ember accent indicator: a small vertical ember bar,
            // dimmed to graphite when offline.
            RoundedRectangle(cornerRadius: 2)
                .fill(entry.isOnline ? skin.accent : Color.secondary.opacity(0.5))
                .frame(width: 4, height: 18)
                .accessibilityLabel(entry.isOnline ? "Online" : "Offline")
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.displayName)
                    .font(.headline)
                    .italic(entry.isDisplayNameDerived)
                Text(statusLabel.uppercased())
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            if let modelName {
                Text(modelName.uppercased())
                    .font(.system(.caption2, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
            }
            if isDemoMode {
                Text("FIXTURES DEMO")
                    .font(.system(.caption2, design: .monospaced))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(skin.accent.opacity(0.14), in: Capsule())
                    .foregroundStyle(skin.accent)
            }
            SkinPickerMenu()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(skin.sidebarBackground)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(skin.hairlineColor)
                .frame(height: skin.hairlineWidth)
        }
    }
}

/// The compact in-window interface switcher (issue #139): a small menu on
/// the conversation header's trailing edge — a palette icon and the active
/// skin's name — listing every shipped skin with a checkmark on the active
/// one. It writes the same `UserDefaults` key as the View › Interface menu
/// (`primeFleet.selectedSkinID`), so the two never disagree and a switch
/// repaints live.
private struct SkinPickerMenu: View {
    @AppStorage("primeFleet.selectedSkinID") private var selectedSkinRaw = FleetSkinID.fieldIndex.rawValue

    private var selectedSkinID: FleetSkinID {
        FleetSkinID(rawValue: selectedSkinRaw) ?? .fieldIndex
    }

    var body: some View {
        Menu {
            ForEach(FleetSkinID.allCases) { skinID in
                Button {
                    selectedSkinRaw = skinID.rawValue
                } label: {
                    HStack {
                        Text(skinID.displayName)
                        if skinID == selectedSkinID {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "paintpalette")
                Text(selectedSkinID.displayName)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Switch interface skin")
    }
}
