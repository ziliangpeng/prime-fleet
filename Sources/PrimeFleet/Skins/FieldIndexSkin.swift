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
        // timestamp gutter, crisp 8 pt bubbles and clips.
        sidebarIdealWidth: 244,
        reservedLeadingWidth: 615,
        timestampGutterWidth: 56,
        messageCornerRadius: 8,
        voiceClipCornerRadius: 8
    )
}
