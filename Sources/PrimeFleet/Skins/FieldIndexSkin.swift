import AppKit
import SwiftUI

/// The Field Index skin (issue #136): an archival paper & moss-green ledger
/// palette — warm sage sidebar and subagent panel over a parchment canvas, a
/// moss accent, crisp 8 pt geometry, a wider 56 pt timestamp gutter and a
/// roomier 244 pt sidebar. Every color is a dynamic light/dark pair declared
/// through `FleetSkin.hexColor` as the palette's exact hex values, so the
/// skin reads as itself and needs no asset catalog. Tokens not listed keep
/// the Classic defaults where they are already skin-neutral (status online
/// green, bubble text, composer inset).
extension FleetSkin {
    static let fieldIndex = FleetSkin(
        id: .fieldIndex,
        // Canvas: the window and the conversation pane share the archival
        // paper (light) / deep pine (dark) surface.
        windowBackground: FleetSkin.hexColor(light: "#FAFBF6", dark: "#171E1B"),
        sidebarBackground: FleetSkin.hexColor(light: "#EDF0E8", dark: "#1D251F"),
        conversationBackground: FleetSkin.hexColor(light: "#FAFBF6", dark: "#171E1B"),
        // Composer: a card slightly lighter than the canvas with a moss
        // border, at the crisp 8 pt radius (the default).
        composerBackground: FleetSkin.hexColor(light: "#FFFFFF", dark: "#202922"),
        composerBorder: FleetSkin.hexColor(light: "#C8D0C2", dark: "#3F4D3F"),
        subagentPanelBackground: FleetSkin.hexColor(light: "#EDF0E8", dark: "#1D251F"),
        hairlineColor: FleetSkin.hexColor(light: "#D3D9CE", dark: "#374137"),
        // Accent: deep moss ink in light mode, luminous spring moss in dark.
        accent: FleetSkin.hexColor(light: "#52692A", dark: "#B9D379"),
        // The moss tint of pinned rows, user bubbles and voice clips.
        pinnedRowTint: FleetSkin.hexColor(light: "#E2EAD4", dark: "#34422F"),
        userBubbleFill: FleetSkin.hexColor(light: "#E2EAD4", dark: "#34422F"),
        voiceClipFill: FleetSkin.hexColor(light: "#E2EAD4", dark: "#34422F"),
        codeBlockBackground: FleetSkin.hexColor(light: "#EEF2E7", dark: "#1F2821"),
        // Semantic colors: archival amber for warnings, terracotta red for
        // errors — readable on paper in light mode, glowing in dark.
        statusWarning: FleetSkin.hexColor(light: "#91600E", dark: "#E4B568"),
        statusError: FleetSkin.hexColor(light: "#AF442D", dark: "#FF9C81"),
        // Geometry: a roomier sidebar and panel reserve, a wider ledger
        // timestamp gutter, crisp 8 pt bubbles and clips. The composer's
        // editor box takes the ledger dock's 9 pt radius (issue #141).
        sidebarIdealWidth: 244,
        reservedLeadingWidth: 615,
        timestampGutterWidth: 56,
        messageCornerRadius: 8,
        voiceClipCornerRadius: 8,
        composerCornerRadius: 9
    )
}

/// The Field Index skin's structural palette (issue #141): the exact colors
/// of the ledger's four structural slots — the deep forest bookplate header
/// banner, the sidebar's sage selection wash, the transcript's bubble
/// border and activity cards, and the composer dock. These belong to the
/// skin's structure, not its shared token set: Classic and the studio skins
/// never read them, so they live here next to the skin they style instead
/// of growing `FleetSkin` for everyone. The bookplate colors are identical
/// in light and dark mode on purpose — the archival header is always dark.
enum FieldIndexPalette {
    /// The bookplate banner's deep forest ground (`#263329`, both modes).
    static let headerBackground = FleetSkin.hexColor(light: "#263329", dark: "#263329")
    /// The banner's bottom hairline (`#384635`, both modes).
    static let headerHairline = FleetSkin.hexColor(light: "#384635", dark: "#384635")
    /// The banner's monospaced eyebrow text (`#B7CB9E`, both modes).
    static let headerEyebrow = FleetSkin.hexColor(light: "#B7CB9E", dark: "#B7CB9E")
    /// The banner's display title (`#EDF3E2`, both modes).
    static let headerTitle = FleetSkin.hexColor(light: "#EDF3E2", dark: "#EDF3E2")
    /// The banner's metadata deck line (`#C1CBB9`, both modes).
    static let headerDeck = FleetSkin.hexColor(light: "#C1CBB9", dark: "#C1CBB9")
    /// Muted sage for monospaced eyebrows (section headers, `YOU`, `AGENT`,
    /// activity headers).
    static let mutedSage = FleetSkin.hexColor(light: "#566353", dark: "#A4B29F")
    /// The sidebar's sage selection wash.
    static let sidebarSelectionWash = FleetSkin.hexColor(light: "#DCE6CE", dark: "#35462F")
    /// The user bubble's 1 pt moss border.
    static let userBubbleBorder = FleetSkin.hexColor(light: "#C5D1B4", dark: "#43543C")
    /// The tool / thinking / activity ledger card's sage ground.
    static let activityCard = FleetSkin.hexColor(light: "#F1F4EA", dark: "#1D261F")
    /// The composer dock's soft sage ground.
    static let dockBackground = FleetSkin.hexColor(light: "#F2F4EC", dark: "#1A221C")
}
