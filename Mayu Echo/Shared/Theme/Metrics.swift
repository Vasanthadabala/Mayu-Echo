import SwiftUI

/// Shared sizes, so every screen lines up.
nonisolated enum MayuMetrics {
    /// The conversation and the message box share this width. It keeps lines of text at a
    /// comfortable length.
    static let columnWidth: CGFloat = 760
    static let columnPadding: CGFloat = 22

    /// The column for the icon at the start of a row, so the text after it lines up.
    static let iconWidth: CGFloat = 16

    /// Rows, buttons, and chips.
    static let smallRadius: CGFloat = 7
    /// Cards and code blocks.
    static let cardRadius: CGFloat = 12
    /// The message box and floating panels.
    static let panelRadius: CGFloat = 20
}

/// Shared timing, so everything moves the same way.
extension Animation {
    /// Hover and press feedback.
    static let mayuQuick = Animation.easeOut(duration: 0.12)
    /// Things that open, close, or move a short way.
    static let mayuSmooth = Animation.smooth(duration: 0.22)
    /// Panels, overlays, and anything that moves across the window.
    static let mayuPanel = Animation.smooth(duration: 0.3)

    // These two spring. Only for things that move or change size, never for text or scrolling,
    // and not when "Reduce motion" is on.

    /// Something changing into something else, or a bar moving to a new value. Comes to rest
    /// softly, with next to no bounce.
    static let mayuSettle = Animation.spring(duration: 0.32, bounce: 0.15)
    /// Small things that arrive: a check mark, the mode switch, a panel popping up.
    static let mayuBounce = Animation.spring(duration: 0.33, bounce: 0.28)
}

/// Shared text styles.
extension Font {
    static let mayuDisplay = Font.system(size: 26, weight: .semibold)
    static let mayuBody = Font.system(size: 14)
    static let mayuLabel = Font.system(size: 13)
    static let mayuCaption = Font.system(size: 11.5)
    static let mayuCodeText = Font.system(size: 12.5, design: .monospaced)
    static let mayuCodeSmall = Font.system(size: 11.5, design: .monospaced)
}
