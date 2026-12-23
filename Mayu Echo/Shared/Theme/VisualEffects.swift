import SwiftUI

/// Liquid Glass for panels that float over content. Becomes solid when the system's "Reduce
/// transparency" setting is on.
private struct MayuFloatingPanel: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let radius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)

        if reduceTransparency {
            content
                .background(Color.mayuRaised, in: shape)
                .overlay { shape.strokeBorder(Color.mayuOutline) }
        } else {
            content
                .glassEffect(.regular, in: shape)
        }
    }
}

/// Grows and rises a little as it appears, with a slight spring. Fades only, when the system's
/// "Reduce motion" setting is on.
private struct MayuPopIn: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isShown = false

    func body(content: Content) -> some View {
        let isSettled = isShown || reduceMotion

        content
            .scaleEffect(isSettled ? 1 : 0.97)
            .offset(y: isSettled ? 0 : 8)
            .onAppear {
                withAnimation(.mayuBounce) {
                    isShown = true
                }
            }
    }
}

/// Shrinks a little while pressed. Nothing moves when "Reduce motion" is on.
private struct MayuPressFeedback: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let isPressed: Bool
    let scale: CGFloat

    func body(content: Content) -> some View {
        content
            .scaleEffect(isPressed && !reduceMotion ? scale : 1)
            .animation(.mayuQuick, value: isPressed)
    }
}

extension View {
    /// For a panel that opens over the window. Put the fade on whatever shows it.
    func mayuPopIn() -> some View {
        modifier(MayuPopIn())
    }

    func mayuPressFeedback(_ isPressed: Bool, scale: CGFloat = 0.97) -> some View {
        modifier(MayuPressFeedback(isPressed: isPressed, scale: scale))
    }

    func mayuFloatingPanel(radius: CGFloat = MayuMetrics.cardRadius) -> some View {
        modifier(MayuFloatingPanel(radius: radius))
    }

    /// A card on the canvas.
    func mayuCard(
        fill: Color = .mayuSurface,
        stroke: Color = .mayuHairline,
        radius: CGFloat = MayuMetrics.cardRadius
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)

        return background(fill, in: shape)
            .clipShape(shape)
            .overlay { shape.strokeBorder(stroke) }
    }

    /// The box around a text field or text editor. Pair a field with the plain style.
    func mayuField() -> some View {
        background(Color.mayuFill, in: .rect(cornerRadius: MayuMetrics.smallRadius, style: .continuous))
    }

    /// Fills a split view column, with a fixed minimum size.
    ///
    /// Every column needs this. To find a column's minimum size, macOS offers it zero width.
    /// Without a set minimum, wrapping text then becomes hundreds of lines tall. That makes
    /// the minimum taller than the window, and AppKit stops the app for laying out endlessly.
    func mayuSplitColumn(minWidth: CGFloat, minHeight: CGFloat = 320) -> some View {
        frame(
            minWidth: minWidth,
            maxWidth: .infinity,
            minHeight: minHeight,
            maxHeight: .infinity,
            alignment: .top
        )
    }

    /// Centres content in the column shared by the conversation and the message box. It's
    /// wider when the user chooses a wide conversation in Settings › Appearance.
    func mayuColumn(alignment: Alignment = .leading) -> some View {
        modifier(MayuColumn(alignment: alignment))
    }
}

/// Appearance choices that only change how things are drawn, so views read them directly.
nonisolated enum AppearancePreferences {
    static let wideConversationKey = "mayu.settings.wideConversation.v1"
    static let showSuggestionsKey = "mayu.settings.showSuggestions.v1"
    static let wideColumnWidth: CGFloat = 1_040
}

private struct MayuColumn: ViewModifier {
    let alignment: Alignment
    @AppStorage(AppearancePreferences.wideConversationKey, store: AppEnvironment.defaults) private var isWide = false

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: isWide ? AppearancePreferences.wideColumnWidth : MayuMetrics.columnWidth, alignment: alignment)
            .padding(.horizontal, MayuMetrics.columnPadding)
            .frame(maxWidth: .infinity)
    }
}
