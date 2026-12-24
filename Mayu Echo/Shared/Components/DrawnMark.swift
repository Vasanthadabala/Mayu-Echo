import SwiftUI

/// A mark in a circle, like a check, that can draw itself. The circle is there from the start,
/// and the mark is uncovered from left to right, the way a check is written.
///
/// Once drawn it's the plain symbol, so it matches the same symbol anywhere else.
struct DrawnMark: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The symbol with its mark, like `checkmark.circle.fill`.
    let systemName: String
    /// The same circle without the mark.
    let circle: String
    /// Whether it also grows into place.
    let pops: Bool
    let delay: TimeInterval
    @State private var isDrawn: Bool
    @State private var isInPlace: Bool

    /// - Parameter draws: Whether to draw it as it appears. It's only for something that just
    ///   happened: one that was already there when a chat opens shouldn't move. Changing it
    ///   later does nothing.
    init(_ systemName: String, circle: String, draws: Bool, pops: Bool = false, delay: TimeInterval = 0) {
        self.systemName = systemName
        self.circle = circle
        self.pops = pops
        self.delay = delay
        _isDrawn = State(initialValue: !draws)
        _isInPlace = State(initialValue: !(draws && pops))
    }

    /// Where the mark starts across the circle, so no time goes on the empty space before it.
    private static let markStart: CGFloat = 0.2

    var body: some View {
        let isWhole = isDrawn || reduceMotion
        let edge = isWhole ? 1 : Self.markStart

        Image(systemName: systemName)
            .mask { HorizontalSlice(start: 0, end: edge) }
            .overlay {
                Image(systemName: circle)
                    .mask { HorizontalSlice(start: edge, end: 1) }
            }
            .scaleEffect(isInPlace || reduceMotion ? 1 : 0.6)
            .onAppear {
                guard !isDrawn else {
                    return
                }

                withAnimation(.easeOut(duration: 0.28).delay(delay)) {
                    isDrawn = true
                }
                withAnimation(.mayuBounce) {
                    isInPlace = true
                }
            }
    }
}

/// The part of a rectangle between two points across it, from 0 to 1.
private struct HorizontalSlice: Shape {
    var start: CGFloat
    var end: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(start, end) }
        set {
            start = newValue.first
            end = newValue.second
        }
    }

    func path(in rect: CGRect) -> Path {
        Path(CGRect(
            x: rect.minX + rect.width * start,
            y: rect.minY,
            width: rect.width * max(end - start, 0),
            height: rect.height
        ))
    }
}
