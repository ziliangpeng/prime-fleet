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

/// The Field Index bookplate header banner (issues #136, #141): the
/// signature deep forest archival banner over the conversation pane — dark
/// `#263329` in BOTH light and dark mode on purpose, an intentionally dark
/// archival bookplate. A monospaced uppercase eyebrow carries the live
/// status (`BOT · ONLINE · WORKING`), the display title takes the ledger's
/// 22 pt running head, and a monospaced deck line reads the model and
/// state, closed by the banner's own bottom hairline. The trailing skin
/// picker is restyled light so it stays crisp on the dark banner.
private struct FieldIndexLedgerHeaderView: View {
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

    /// The eyebrow's running head: the list kind and the live status, both
    /// uppercase (`BOT · ONLINE · WORKING`, `SESSION · OFFLINE`).
    private var eyebrowText: String {
        "\(entry.kind == .bots ? "BOT" : "SESSION") · \(statusLabel.uppercased())"
    }

    /// The banner's tone for the status dot: online green while attached,
    /// archival amber while waking / attaching / reconnecting, terracotta
    /// red on connection errors, a hollow deck-colored ring while offline.
    private var statusTone: FieldIndexStatusTone {
        if isWaking { return .warning }
        if !entry.isOnline { return .offline }
        switch connectionState {
        case .attaching, .reconnecting: return .warning
        case .error: return .error
        case .offline: return .offline
        case .attached, .none: return .online
        }
    }

    /// The deck line: the model name and the status caption when known.
    private var deckLine: String {
        if let modelName, !modelName.isEmpty {
            return "\(modelName) · \(statusLabel)"
        }
        return statusLabel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                FieldIndexStatusDotView(tone: statusTone)
                Text(eyebrowText)
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .tracking(1.2)
                    .foregroundStyle(FieldIndexPalette.headerEyebrow)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(entry.displayName)
                        .font(.system(size: 22, weight: .semibold))
                        .tracking(-0.5)
                        .foregroundStyle(FieldIndexPalette.headerTitle)
                        .italic(entry.isDisplayNameDerived)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(deckLine)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(FieldIndexPalette.headerDeck)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 12)
                if isDemoMode {
                    Text("FIXTURES DEMO")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .tracking(1.2)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.white.opacity(0.08)))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.16)))
                        .foregroundStyle(FieldIndexPalette.headerTitle)
                }
                SkinPickerMenu(isOnDarkBanner: true)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(FieldIndexPalette.headerBackground)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(FieldIndexPalette.headerHairline)
                .frame(height: 1)
        }
    }
}

/// The tone the Field Index banner's status dot paints (issue #141): one
/// enum instead of scattering the tone decision over the dot's fill.
private enum FieldIndexStatusTone {
    case online
    case warning
    case error
    case offline
}

/// The Field Index banner's status dot (issue #141): a compact colored dot
/// on the dark bookplate — green while attached, amber while in flight,
/// terracotta on errors, and a hollow deck-colored ring while offline.
private struct FieldIndexStatusDotView: View {
    @Environment(\.fleetSkin) private var skin
    let tone: FieldIndexStatusTone

    var body: some View {
        switch tone {
        case .online:
            Circle()
                .fill(skin.statusOnline)
                .frame(width: 7, height: 7)
                .accessibilityLabel("Online")
        case .warning:
            Circle()
                .fill(skin.statusWarning)
                .frame(width: 7, height: 7)
                .accessibilityLabel("Busy")
        case .error:
            Circle()
                .fill(skin.statusError)
                .frame(width: 7, height: 7)
                .accessibilityLabel("Connection error")
        case .offline:
            Circle()
                .stroke(FieldIndexPalette.headerDeck, lineWidth: 1.5)
                .frame(width: 7, height: 7)
                .accessibilityLabel("Offline")
        }
    }
}

/// The Atmospheric Precision header (issues #139, #143): a crisp elevated
/// studio bar — a bold cobalt live dot, the name and status caption, a
/// rounded cobalt-tinted status pill (`ONLINE` / `WORKING`), a capsule model
/// chip, closed by a subtle bottom hairline.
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

    /// The status pill's word (issue #143).
    private var statusPillText: String {
        if isWorking || isWaking { return "WORKING" }
        return entry.isOnline ? "ONLINE" : "OFFLINE"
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
            // The rounded cobalt-tinted status pill (issue #143).
            Text(statusPillText)
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .tracking(1.0)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(skin.accent.opacity(0.12), in: Capsule())
                .foregroundStyle(skin.accent)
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
        .background(AtmosphericPrecisionPalette.headerBackground)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(skin.hairlineColor)
                .frame(height: skin.hairlineWidth)
        }
    }
}

/// The Quiet Instrument header (issues #139, #143): an understated editorial
/// strip — a small quiet iris status dot, the serif display title, and the
/// status caption with the model as calm tertiary metadata, closed by a
/// hairline.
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
            // The small quiet iris dot: soft accent when online, a fainter
            // ring when offline.
            if entry.isOnline {
                Circle()
                    .fill(skin.accent.opacity(0.8))
                    .frame(width: 7, height: 7)
                    .accessibilityLabel("Online")
            } else {
                Circle()
                    .stroke(Color.secondary.opacity(0.6), lineWidth: 1.5)
                    .frame(width: 7, height: 7)
                    .accessibilityLabel("Offline")
            }
            VStack(alignment: .leading, spacing: 2) {
                // The serif display title (issue #143): the instrument's
                // one typographic gesture.
                Text(entry.displayName)
                    .font(.system(size: 19, weight: .regular, design: .serif))
                    .italic(entry.isDisplayNameDerived)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    Text(statusLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let modelName {
                        Text(modelName)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            Spacer(minLength: 12)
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
        .padding(.horizontal, 18)
        .padding(.vertical, 11)
        .background(skin.sidebarBackground)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(skin.hairlineColor)
                .frame(height: skin.hairlineWidth)
        }
    }
}

/// The Ember & Graphite header (issues #139, #143): a graphite cockpit bar
/// topped by a 2.5 pt full-width ember accent stripe — a monospaced
/// uppercase bracketed status tag (`[ONLINE]` / `[WORKING]` / `[OFFLINE]`),
/// the bold title, a monospaced model badge, closed by a hairline.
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

    /// The bracketed status tag's word (issue #143).
    private var statusTagText: String {
        if isWorking || isWaking { return "[WORKING]" }
        return entry.isOnline ? "[ONLINE]" : "[OFFLINE]"
    }

    /// The bracketed status tag's tone: ember while working, warm green
    /// while attached, quiet graphite while offline.
    private var statusTagColor: Color {
        if isWorking || isWaking { return skin.accent }
        return entry.isOnline ? skin.statusOnline : Color.secondary
    }

    var body: some View {
        VStack(spacing: 0) {
            // The 2.5 pt full-width ember accent stripe (issue #143): the
            // cockpit bar's signature top rule.
            Rectangle()
                .fill(EmberGraphitePalette.headerStripe)
                .frame(height: 2.5)
            HStack(spacing: 10) {
                Text(statusTagText)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
                    .foregroundStyle(statusTagColor)
                    .accessibilityLabel(entry.isOnline ? "Online" : "Offline")
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.displayName)
                        .font(.system(size: 15, weight: .bold))
                        .italic(entry.isDisplayNameDerived)
                        .lineLimit(1)
                        .truncationMode(.middle)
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
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            skin.accent.opacity(0.14),
                            in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                        )
                        .foregroundStyle(skin.accent)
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
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(EmberGraphitePalette.headerBar)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(skin.hairlineColor)
                    .frame(height: skin.hairlineWidth)
            }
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
    /// Whether the menu sits on a dark banner (Field Index's forest
    /// bookplate, issue #141): the label turns light `#EDF3E2` on a
    /// translucent white capsule, so it stays crisp on the dark banner.
    var isOnDarkBanner: Bool = false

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
            menuLabel
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Switch interface skin")
    }

    @ViewBuilder
    private var menuLabel: some View {
        if isOnDarkBanner {
            HStack(spacing: 5) {
                Image(systemName: "paintpalette")
                Text(selectedSkinID.displayName)
            }
            .font(.caption)
            .foregroundStyle(FieldIndexPalette.headerTitle)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.white.opacity(0.08)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
        } else {
            HStack(spacing: 5) {
                Image(systemName: "paintpalette")
                Text(selectedSkinID.displayName)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
    }
}
