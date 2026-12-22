import AppKit
import SwiftUI

/// Mayu Echo's colours.
///
/// The app is black, white, and gray. Depth comes from a few surface levels and thin lines,
/// and emphasis comes from contrast. Colour is only used where it means something: added and
/// removed lines, risks, and errors.
extension Color {
    // MARK: Surfaces, from back to front

    /// Behind the conversation and other content.
    static let mayuCanvas = gray(light: 1.0, dark: 0.085)
    /// Cards and grouped content on the canvas.
    static let mayuSurface = gray(light: 0.972, dark: 0.122)
    /// Things that sit above everything else, like the message box.
    static let mayuRaised = gray(light: 1.0, dark: 0.145)
    /// Code and command output.
    static let mayuCode = gray(light: 0.965, dark: 0.112)

    // MARK: Interaction

    /// Behind something the pointer is over, and other quiet fills.
    static let mayuFill = overlay(light: 0.05, dark: 0.07)
    /// Behind something selected or pressed.
    static let mayuFillStrong = overlay(light: 0.09, dark: 0.12)

    // MARK: Lines

    // Both get stronger when the system's "Increase contrast" setting is on.

    static let mayuHairline = Color(nsColor: .mayuHairline)
    /// Outlines that need to stand out, like the message box.
    static let mayuOutline = Color(nsColor: .adaptive(
        light: NSColor(white: 0, alpha: 0.16),
        dark: NSColor(white: 1, alpha: 0.17),
        lightContrast: NSColor(white: 0, alpha: 0.55),
        darkContrast: NSColor(white: 1, alpha: 0.55)
    ))

    // MARK: Text

    // Use these instead of the system's secondary and tertiary styles. Those are too faint for
    // small text in light mode, and mixing the two sets puts the levels out of order.

    static let mayuSecondary = gray(light: 0.29, dark: 0.76)
    /// Quiet text that still has to be easy to read.
    static let mayuTertiary = gray(light: 0.40, dark: 0.63)

    // MARK: Emphasis

    /// The main action. It inverts with the appearance (near-black in light mode, near-white
    /// in dark mode), so it's always the strongest thing on screen. Pair it with `mayuOnInk`.
    static let mayuInk = gray(light: 0.11, dark: 0.95)
    static let mayuOnInk = gray(light: 1.0, dark: 0.09)

    // MARK: Meaning

    static let mayuAdded = adaptive(
        light: NSColor(srgbRed: 0.06, green: 0.44, blue: 0.23, alpha: 1),
        dark: NSColor(srgbRed: 0.43, green: 0.80, blue: 0.55, alpha: 1)
    )
    /// Removed lines, errors, and actions that destroy something.
    static let mayuRemoved = Color(nsColor: .mayuRemoved)
    /// Something to check before continuing, like a risky command.
    static let mayuCaution = Color(nsColor: .mayuCaution)

    private static func gray(light: CGFloat, dark: CGFloat) -> Color {
        adaptive(light: NSColor(white: light, alpha: 1), dark: NSColor(white: dark, alpha: 1))
    }

    /// A see-through tint, so it works on any surface.
    private static func overlay(light: CGFloat, dark: CGFloat) -> Color {
        adaptive(light: NSColor(white: 0, alpha: light), dark: NSColor(white: 1, alpha: dark))
    }

    private static func adaptive(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: .adaptive(light: light, dark: dark))
    }
}

/// The colours AppKit text needs, the same as the ones above.
extension NSColor {
    static let mayuRemoved = adaptive(
        light: NSColor(srgbRed: 0.74, green: 0.15, blue: 0.16, alpha: 1),
        dark: NSColor(srgbRed: 0.98, green: 0.53, blue: 0.51, alpha: 1)
    )
    static let mayuCaution = adaptive(
        light: NSColor(srgbRed: 0.55, green: 0.33, blue: 0.00, alpha: 1),
        dark: NSColor(srgbRed: 0.96, green: 0.74, blue: 0.36, alpha: 1)
    )
    static let mayuSecondary = adaptive(light: NSColor(white: 0.29, alpha: 1), dark: NSColor(white: 0.76, alpha: 1))
    static let mayuTertiary = adaptive(light: NSColor(white: 0.40, alpha: 1), dark: NSColor(white: 0.63, alpha: 1))
    static let mayuHairline = adaptive(
        light: NSColor(white: 0, alpha: 0.09),
        dark: NSColor(white: 1, alpha: 0.10),
        lightContrast: NSColor(white: 0, alpha: 0.32),
        darkContrast: NSColor(white: 1, alpha: 0.32)
    )
    /// Behind `code` in a line of text.
    static let mayuCodeSpan = adaptive(light: NSColor(white: 0, alpha: 0.055), dark: NSColor(white: 1, alpha: 0.08))
    static let mayuCodeSpanEdge = adaptive(light: NSColor(white: 0, alpha: 0.07), dark: NSColor(white: 1, alpha: 0.07))

    /// - Parameters:
    ///   - lightContrast: Used in light mode when the system's "Increase contrast" setting is
    ///     on, if it should look different then.
    ///   - darkContrast: The same, for dark mode.
    static func adaptive(
        light: NSColor,
        dark: NSColor,
        lightContrast: NSColor? = nil,
        darkContrast: NSColor? = nil
    ) -> NSColor {
        NSColor(name: nil) { appearance in
            let names: [NSAppearance.Name] = [
                .aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua
            ]

            switch appearance.bestMatch(from: names) {
            case .darkAqua: return dark
            case .accessibilityHighContrastAqua: return lightContrast ?? light
            case .accessibilityHighContrastDarkAqua: return darkContrast ?? dark
            default: return light
            }
        }
    }
}
