import AppKit
import SwiftData
import SwiftUI

/// What the ring under the message box shows.
struct ContextStatus {
    let breakdown: ContextBreakdown
    /// Whether earlier messages are summarized when the chat fills up.
    var autoCompacts = false
    /// The chat it's for. Showing another chat shows its own amount at once, and doesn't glide
    /// there from the last one's.
    var chat: PersistentIdentifier?

    var isNearlyFull: Bool {
        breakdown.fraction >= 0.85
    }

    var tint: Color {
        isNearlyFull ? .mayuCaution : Color(nsColor: .systemBlue)
    }

    /// The line under the bar.
    var caption: String {
        guard isNearlyFull else {
            return "\(ContextBreakdown.shortCount(breakdown.used)) of \(ContextBreakdown.shortCount(breakdown.contextLength)) tokens"
        }

        return autoCompacts
            ? "Nearly full. Earlier messages will be summarized with your next message."
            : "Nearly full. The oldest messages will be left out."
    }

    static func percent(_ fraction: Double) -> String {
        // One decimal under 1%, unless that would only say "0.0%" or "1.0%".
        fraction.formatted(.percent.precision(.fractionLength(fraction >= 0.001 && fraction < 0.0095 ? 1 : 0)))
    }
}

/// The ring under the message box. Clicking it opens a popover above it, pointing at the
/// ring, that shows how full the context window is.
struct ContextWindowButton: View {
    let status: ContextStatus
    @State private var isOpen = false
    @State private var isHovered = false

    var body: some View {
        let percent = ContextStatus.percent(status.breakdown.fraction)

        Button {
            isOpen.toggle()
        } label: {
            ProgressRing(progress: status.breakdown.fraction, color: status.tint)
                .id(status.chat)
                .frame(width: 15, height: 15)
                .frame(width: 28, height: 28)
                .background {
                    RoundedRectangle(cornerRadius: MayuMetrics.smallRadius, style: .continuous)
                        .fill(isOpen ? Color.mayuFillStrong : (isHovered ? Color.mayuFill : .clear))
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.mayuQuick, value: isHovered)
        .help("\(percent) of the context window used")
        .accessibilityLabel("Context window, \(percent) used")
        // Opens from the ring, with its arrow pointing at it. Clicking elsewhere or pressing
        // Esc closes it.
        .popover(isPresented: $isOpen, attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
            ContextCard(status: status)
        }
    }
}

/// How full the context window is, in one line and one bar.
private struct ContextCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let status: ContextStatus

    var body: some View {
        let breakdown = status.breakdown
        let percent = ContextStatus.percent(breakdown.fraction)

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Context window")
                    .font(.system(size: 13, weight: .medium))

                Spacer(minLength: 12)

                Text(percent)
                    .font(.system(size: 13, weight: .semibold))
                    .monospacedDigit()
                    .contentTransition(reduceMotion ? .identity : .numericText(value: breakdown.fraction))
                    .foregroundStyle(status.isNearlyFull ? Color.mayuCaution : Color.primary)
            }

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.mayuFillStrong)

                    Capsule()
                        .fill(status.tint.gradient)
                        .frame(width: breakdown.fraction > 0 ? max(proxy.size.width * breakdown.fraction, 6) : 0)
                }
            }
            .frame(height: 6)
            .accessibilityHidden(true)

            Text(status.caption)
                .font(.system(size: 11.5))
                .monospacedDigit()
                .foregroundStyle(status.isNearlyFull ? Color.mayuCaution : Color.mayuSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(width: 248)
        .animation(reduceMotion ? nil : .mayuSettle, value: percent)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Context window, \(percent) used. \(status.caption)")
    }
}
