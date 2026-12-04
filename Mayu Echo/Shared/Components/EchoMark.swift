import SwiftUI

/// The Mayu Echo mark: an "m" made of two arches, the second a fainter echo of the first.
struct EchoMark: View {
    let size: CGFloat

    var body: some View {
        let stroke = StrokeStyle(lineWidth: size * 0.13, lineCap: .round, lineJoin: .round)

        ZStack {
            // The echo goes behind, so the solid arch covers where they meet.
            EchoArch(position: .echo)
                .stroke(style: stroke)
                .opacity(0.38)

            EchoArch(position: .first)
                .stroke(style: stroke)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// One arch. The sizes are fractions of the frame, so the mark looks the same at any size.
/// `Tools/make-app-icon.swift` draws the app icon from the same numbers.
nonisolated struct EchoArch: Shape {
    enum Position {
        case first
        case echo
    }

    let position: Position

    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let origin = CGPoint(x: rect.midX - side / 2, y: rect.midY - side / 2)

        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: origin.x + x * side, y: origin.y + y * side)
        }

        let radius: CGFloat = 0.18
        let left: CGFloat = position == .first ? 0.14 : 0.50
        let springLine: CGFloat = 0.26 + radius
        let baseline: CGFloat = 0.76

        var path = Path()
        path.move(to: point(left, position == .first ? baseline : springLine))
        path.addLine(to: point(left, springLine))
        path.addArc(
            center: point(left + radius, springLine),
            radius: radius * side,
            startAngle: .degrees(180),
            endAngle: .degrees(0),
            clockwise: false
        )
        path.addLine(to: point(left + radius * 2, baseline))
        return path
    }
}
