import SwiftUI

/// Shared sizes, so every screen lines up.
nonisolated enum MayuMetrics {
    /// The conversation and the message box share this width. It keeps lines of text at a
    /// comfortable length.
    static let columnWidth: CGFloat = 760
    static let columnPadding: CGFloat = 22

    /// Rows, buttons, and chips.
    static let smallRadius: CGFloat = 7
    /// Cards and code blocks.
    static let cardRadius: CGFloat = 12
    /// The message box and floating panels.
    static let panelRadius: CGFloat = 20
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
