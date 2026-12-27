import AppKit
import SwiftUI
import Testing
@testable import PrimeFleet

// WCAG AA contrast for the sidebar's secondary text and offline status ring
// (issue #420, requirements/ui/visual-design.md "Sidebar contrast", computed
// against the sidebar ground in light and dark appearances).

/// WCAG 2.x relative luminance and contrast ratio over resolved sRGB components.
private func luminance(_ c: (CGFloat, CGFloat, CGFloat)) -> CGFloat {
    func channel(_ v: CGFloat) -> CGFloat {
        v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * channel(c.0) + 0.7152 * channel(c.1) + 0.0722 * channel(c.2)
}

private func contrastRatio(
    _ a: (CGFloat, CGFloat, CGFloat),
    _ b: (CGFloat, CGFloat, CGFloat)
) -> CGFloat {
    let la = luminance(a)
    let lb = luminance(b)
    let (hi, lo) = la >= lb ? (la, lb) : (lb, la)
    return (hi + 0.05) / (lo + 0.05)
}

@Suite struct SidebarContrastTests {
    private let appearances: [(name: String, appearance: NSAppearance)] = [
        ("light", NSAppearance(named: .aqua)!),
        ("dark", NSAppearance(named: .darkAqua)!),
    ]

    /// Resolves a dynamic palette color to its sRGB components under one
    /// appearance, the same way the palette's providers resolve at draw time.
    private func resolved(_ color: Color, _ appearance: NSAppearance) -> (CGFloat, CGFloat, CGFloat) {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        appearance.performAsCurrentDrawingAppearance {
            let srgb = NSColor(color).usingColorSpace(.sRGB)
            red = srgb?.redComponent ?? 0
            green = srgb?.greenComponent ?? 0
            blue = srgb?.blueComponent ?? 0
        }
        return (red, green, blue)
    }

    /// The dynamic providers must actually follow the appearance, otherwise
    /// the ratio assertions below could pass on one unresolved variant.
    @Test func paletteResolvesPerAppearance() {
        let light = resolved(QuietInstrumentPalette.sidebarSecondary, appearances[0].appearance)
        let dark = resolved(QuietInstrumentPalette.sidebarSecondary, appearances[1].appearance)
        #expect(light != dark)
    }

    /// Sidebar secondary text (section headers, idle relative times,
    /// empty-state and recovery-footer labels): the `sidebarSecondary`
    /// token the rows use, on the sidebar ground.
    @Test func sidebarSecondaryTextMeetsAAContrast() {
        for appearance in appearances {
            let text = resolved(QuietInstrumentPalette.sidebarSecondary, appearance.appearance)
            let ground = resolved(QuietInstrumentPalette.sidebar, appearance.appearance)
            #expect(
                contrastRatio(text, ground) >= 4.5,
                "\(appearance.name) secondary text contrast below 4.5:1"
            )
        }
    }

    /// Relative-time text while a status tint is active uses ink.
    @Test func tintedRelativeTimeTextMeetsAAContrast() {
        for appearance in appearances {
            let text = resolved(QuietInstrumentPalette.ink, appearance.appearance)
            let ground = resolved(QuietInstrumentPalette.sidebar, appearance.appearance)
            #expect(
                contrastRatio(text, ground) >= 4.5,
                "\(appearance.name) ink contrast below 4.5:1"
            )
        }
    }

    /// The offline status ring (and the recovery footer's hollow dots):
    /// the `sidebarOfflineRing` token the rows use, on the sidebar ground —
    /// non-text contrast.
    @Test func offlineStatusRingMeetsNonTextContrast() {
        for appearance in appearances {
            let ring = resolved(QuietInstrumentPalette.sidebarOfflineRing, appearance.appearance)
            let ground = resolved(QuietInstrumentPalette.sidebar, appearance.appearance)
            #expect(
                contrastRatio(ring, ground) >= 3.0,
                "\(appearance.name) offline ring contrast below 3:1"
            )
        }
    }
}
