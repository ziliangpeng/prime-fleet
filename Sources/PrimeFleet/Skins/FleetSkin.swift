import AppKit
import SwiftUI

/// The registry of shipped skins (issue #133). PR 2 ships the Classic skin
/// only; the skin PRs that follow add one case per skin and stay exhaustive
/// (`switch` without `default:`), so a forgotten site is a compile error.
enum FleetSkinID: String, CaseIterable, Identifiable, Sendable {
    case classic

    var id: String { rawValue }

    /// The name shown wherever skins are listed (the picker lands with the
    /// skin PRs).
    var displayName: String {
        switch self {
        case .classic: return "Classic"
        }
    }
}

/// One skin's semantic design tokens (issue #133): the colors, geometry and
/// typography the whole shell reads from `@Environment(\.fleetSkin)`. A skin
/// is pure data — no views, no assets, no per-view branches — and the
/// memberwise defaults below ARE the Classic skin's exact current values,
/// so `FleetSkin.classic` is the all-defaults instance and this PR changes
/// nothing visually.
///
/// Everything is a plain `Sendable` value. Light/dark-adaptive colors come
/// from dynamic `NSColor` providers (`FleetSkin.color(light:dark:)`) instead
/// of `.xcassets`: Command Line Tools ship no `actool`, so palettes stay
/// pure Swift. The composer's `NSFont` is not `Sendable`, so the skin
/// carries scalar descriptors and the editor builds the font on the main
/// actor.
struct FleetSkin: Equatable, Sendable {
    // MARK: - Surfaces & chrome

    /// The window content's background. Classic keeps the system window
    /// chrome (`.clear` paints nothing behind it).
    var windowBackground: Color = .clear
    /// The sidebar column's background. Classic keeps the system sidebar
    /// material.
    var sidebarBackground: Color = .clear
    /// The conversation pane's background. Classic keeps the window chrome.
    var conversationBackground: Color = .clear
    /// The composer's input surface.
    var composerBackground: Color = Color(nsColor: .textBackgroundColor)
    /// The composer's 1 pt border.
    var composerBorder: Color = Color.primary.opacity(0.14)
    /// The subagent panel's background. Classic keeps the window chrome.
    var subagentPanelBackground: Color = .clear
    /// A hairline divider's color. Classic keeps the system `Divider`s; a
    /// skin that draws its own hairlines reads this.
    var hairlineColor: Color = Color(nsColor: .separatorColor)
    /// A hairline divider's width.
    var hairlineWidth: CGFloat = 1

    // MARK: - Accent & semantic colors

    /// The accent for links, unread markers and highlights.
    var accent: Color = .accentColor
    /// The pinned sidebar row's resting tint (blue at 0.12 in light mode,
    /// 0.18 in dark mode, matching the former `colorScheme` switch).
    var pinnedRowTint: Color = FleetSkin.color(
        light: NSColor.blue.withAlphaComponent(0.12),
        dark: NSColor.blue.withAlphaComponent(0.18)
    )
    /// The user message bubble's fill.
    var userBubbleFill: Color = Color.accentColor.opacity(0.16)
    /// The user message bubble's text color.
    var userBubbleText: Color = .primary
    /// The voice clip bubble's fill.
    var voiceClipFill: Color = Color.accentColor.opacity(0.16)
    /// A code block's background.
    var codeBlockBackground: Color = Color.primary.opacity(0.05)
    /// The subagent child view's tinted header strip.
    var childHeaderTint: Color = Color.accentColor.opacity(0.08)
    /// Online status.
    var statusOnline: Color = .green
    /// Warning status (context pressure, degraded connections).
    var statusWarning: Color = .orange
    /// Error status.
    var statusError: Color = .red

    // MARK: - Geometry & typography

    /// The sidebar column's width bounds.
    var sidebarMinWidth: CGFloat = 190
    var sidebarIdealWidth: CGFloat = 230
    var sidebarMaxWidth: CGFloat = 320
    /// The leading width the subagent panel's maximum reserves for the split
    /// view and its resize handle (`SubagentPanelWidth.reservedLeadingWidth`).
    var reservedLeadingWidth: Double = 601
    /// The transcript's fixed timestamp gutter column.
    var timestampGutterWidth: CGFloat = 46
    /// The timestamp gutter's point size.
    var timestampFontSize: CGFloat = 10
    /// The message bubbles' corner radius.
    var messageCornerRadius: CGFloat = 12
    /// The voice clip bubble's corner radius.
    var voiceClipCornerRadius: CGFloat = 12
    /// The composer's corner radius.
    var composerCornerRadius: CGFloat = 8
    /// The input bar's outer padding (horizontal, vertical).
    var composerPadding: CGSize = CGSize(width: 16, height: 10)
    /// The message bubbles' content padding.
    var bubbleHorizontalPadding: CGFloat = 12
    var bubbleVerticalPadding: CGFloat = 8
    /// Assistant message body text.
    var bodyFont: Font = .body
    /// Code blocks.
    var codeFont: Font = .system(.callout, design: .monospaced)
    /// Secondary meta text (status captions, transcript dividers).
    var metaFont: Font = .caption
    /// The composer's type size. The `NSTextView` font is built from this on
    /// the main actor; `NSFont` itself is not `Sendable`.
    var composerFontSize: CGFloat = 13
    /// The composer's type weight (AppKit's `NSFont.Weight`, a plain
    /// `Sendable` value; `NSFont` itself is not, so it is built at the use
    /// sites from these tokens).
    var composerFontWeight: NSFont.Weight = .regular
    /// The composer's text (and caret) color.
    var composerTextColor: Color = Color(nsColor: .labelColor)
    /// The composer's text container inset.
    var composerInset: CGSize = CGSize(width: 6, height: 7)

    /// The Classic skin: the all-defaults instance. The defaults above are
    /// its exact current values, so wiring them in changes nothing visually.
    static let classic = FleetSkin()

    /// The composer font as a SwiftUI `Font`: the placeholder renders with
    /// it, and the `NSTextView` builds the same face from the same tokens.
    var composerFont: Font {
        Font(NSFont.systemFont(ofSize: composerFontSize, weight: composerFontWeight))
    }

    /// The placeholder's padding inside the composer, derived from
    /// `composerInset` so a skin that changes the inset keeps its placeholder
    /// on the typed text's baseline: AppKit pads each line fragment 5 pt
    /// inside the inset, and SwiftUI's `Text` line box runs about a point
    /// taller than the `NSTextView`'s. Classic's (6, 7) inset yields the
    /// (10, 8) the placeholder used to hardcode.
    var composerPlaceholderPadding: CGSize {
        CGSize(width: composerInset.width + 4, height: composerInset.height + 1)
    }

    /// A light/dark-adaptive color with no asset catalog: the dynamic
    /// `NSColor` provider resolves per appearance at draw time. Command Line
    /// Tools ship no `actool`, so skins define their palettes in pure Swift.
    static func color(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }
}

/// The environment key behind `EnvironmentValues.fleetSkin` (issue #133).
/// Written the classic way — the `@Entry` macro's plugin does not ship with
/// Command Line Tools — and `FleetSkin` is a `Sendable` value with an
/// immutable default, so the key is concurrency-safe.
private struct FleetSkinKey: EnvironmentKey {
    static let defaultValue: FleetSkin = .classic
}

extension EnvironmentValues {
    /// The active skin (issue #133). Every view reads its tokens from here;
    /// the default is Classic, and the skin switch writes a new value into
    /// the tree.
    var fleetSkin: FleetSkin {
        get { self[FleetSkinKey.self] }
        set { self[FleetSkinKey.self] = newValue }
    }
}
