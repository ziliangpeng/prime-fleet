import AppKit
import SwiftUI

/// Light/dark-adaptive colors with no asset catalog: dynamic `NSColor`
/// providers resolve per appearance at draw time (Command Line Tools ship no
/// `actool`).
enum AdaptiveColor {
    static func color(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }

    static func hexColor(light: String, dark: String) -> Color {
        color(
            light: nsColor(hex: light) ?? .black,
            dark: nsColor(hex: dark) ?? .black
        )
    }

    /// `#RRGGBB` (the `#` optional) as an `NSColor`; nil for anything malformed.
    static func nsColor(hex: String) -> NSColor? {
        let value = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard value.count == 6, let rgb = UInt64(value, radix: 16) else { return nil }
        let red = Double((rgb >> 16) & 0xFF) / 255
        let green = Double((rgb >> 8) & 0xFF) / 255
        let blue = Double(rgb & 0xFF) / 255
        return NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
    }
}
