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
        // User turns: the terminal-prompt box's warm ember-tinted surface
        // (issue #143) — primary text, a 3 pt left ember bar and a
        // monospaced `> USER` header drawn by the bubble.
        userBubbleFill: FleetSkin.hexColor(light: "#F5E8D8", dark: "#2B2319"),
        voiceClipFill: FleetSkin.hexColor(light: "#F5E8D8", dark: "#342A1D"),
        codeBlockBackground: FleetSkin.hexColor(light: "#EDEDEF", dark: "#131317"),
        // Semantic colors: warm green, the ember amber itself, and ember red.
        statusOnline: FleetSkin.hexColor(light: "#1F9D55", dark: "#3DDC7F"),
        statusWarning: FleetSkin.hexColor(light: "#B9690E", dark: "#F0A63C"),
        statusError: FleetSkin.hexColor(light: "#D93A2B", dark: "#FF5F56"),
        // Geometry: a 54 pt timestamp gutter, a 242 pt sidebar, crisp 6 pt
        // clips, the console input box's sharp 6 pt radius (issue #143).
        sidebarIdealWidth: 242,
        reservedLeadingWidth: 613,
        timestampGutterWidth: 54,
        messageCornerRadius: 6,
        voiceClipCornerRadius: 6,
        composerCornerRadius: 6
    )
}

/// The Ember & Graphite skin's structural palette (issue #143): the exact
/// colors of the cockpit's structural slots — the graphite header bar and
/// its ember accent stripe, the sidebar's warm active fill, the recessed
/// console well, and the composer's graphite dock. These belong to the
/// skin's structure, not its shared token set: Classic and the other skins
/// never read them.
enum EmberGraphitePalette {
    /// The cockpit header bar's graphite ground.
    static let headerBar = FleetSkin.hexColor(light: "#EDEDEF", dark: "#24242B")
    /// The header's 2.5 pt full-width ember accent stripe.
    static let headerStripe = FleetSkin.hexColor(light: "#B9690E", dark: "#F0A63C")
    /// The sidebar active row's warm ember-tinted graphite fill.
    static let sidebarActiveFill = FleetSkin.hexColor(light: "#F4EBDF", dark: "#2D251A")
    /// The activity blocks' recessed console well.
    static let consoleWell = FleetSkin.hexColor(light: "#E8E8EC", dark: "#131317")
    /// The composer's graphite console dock.
    static let consoleDock = FleetSkin.hexColor(light: "#EDEDEF", dark: "#212127")
}
