import AppKit
import SwiftUI

/// The Ember & Graphite skin (issue #139): a warm graphite studio palette —
/// warm gray canvas, graphite sidebar and panel, with a rich ember
/// amber-copper accent. User and voice bubbles are warm ember-tinted with
/// primary text and crisp architectural 6 pt corners; semantic colors are
/// the warm green/ember/red set. Every color is a dynamic light/dark pair
/// declared through `FleetSkin.hexColor` as the palette's exact hex values,
/// so the skin reads as itself and needs no asset catalog. Tokens not listed
/// keep the Classic defaults (bubble padding, composer inset, composer
/// radius).
extension FleetSkin {
    static let emberGraphite = FleetSkin(
        id: .emberGraphite,
        // Canvas: warm paper-gray (light) / deep graphite (dark).
        windowBackground: FleetSkin.hexColor(light: "#F6F6F8", dark: "#1D1D22"),
        sidebarBackground: FleetSkin.hexColor(light: "#EDEDEF", dark: "#212127"),
        conversationBackground: FleetSkin.hexColor(light: "#F6F6F8", dark: "#1D1D22"),
        // Composer: a white card with a graphite border (Classic's 8 pt
        // radius).
        composerBackground: FleetSkin.hexColor(light: "#FFFFFF", dark: "#25252C"),
        composerBorder: FleetSkin.hexColor(light: "#D6D6DE", dark: "#383844"),
        subagentPanelBackground: FleetSkin.hexColor(light: "#F1F1F4", dark: "#191920"),
        hairlineColor: FleetSkin.hexColor(light: "#DCDCE2", dark: "#303039"),
        // Accent: rich ember amber-copper in light mode, glowing amber in
        // dark.
        accent: FleetSkin.hexColor(light: "#B9690E", dark: "#F0A63C"),
        // The warm ember tint of pinned rows.
        pinnedRowTint: FleetSkin.hexColor(light: "#F4EBDF", dark: "#2D251A"),
        // User bubbles: warm ember-tinted with primary text, crisp 6 pt
        // architectural corners.
        userBubbleFill: FleetSkin.hexColor(light: "#F5E8D8", dark: "#342A1D"),
        voiceClipFill: FleetSkin.hexColor(light: "#F5E8D8", dark: "#342A1D"),
        codeBlockBackground: FleetSkin.hexColor(light: "#EDEDEF", dark: "#131317"),
        // Semantic colors: warm green, the ember amber itself, and ember red.
        statusOnline: FleetSkin.hexColor(light: "#1F9D55", dark: "#3DDC7F"),
        statusWarning: FleetSkin.hexColor(light: "#B9690E", dark: "#F0A63C"),
        statusError: FleetSkin.hexColor(light: "#D93A2B", dark: "#FF5F56"),
        // Geometry: a 54 pt timestamp gutter, a 242 pt sidebar, crisp 6 pt
        // bubbles and clips.
        sidebarIdealWidth: 242,
        reservedLeadingWidth: 613,
        timestampGutterWidth: 54,
        messageCornerRadius: 6,
        voiceClipCornerRadius: 6
    )
}
