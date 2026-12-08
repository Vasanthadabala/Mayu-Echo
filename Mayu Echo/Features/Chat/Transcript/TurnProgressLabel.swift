import SwiftUI

extension EnvironmentValues {
    /// The running turn's progress, for the rows that say what the agent is doing.
    @Entry var turnProgress: TurnProgress?
}

/// "19s · 75 tokens", counting up while the agent works.
struct TurnProgressLabel: View {
    @Environment(\.turnProgress) private var progress

    var body: some View {
        if let progress {
            TimelineView(.periodic(from: progress.startedAt, by: 1)) { context in
                Text(progress.summary(at: context.date))
            }
            .font(.mayuLabel)
            .monospacedDigit()
            .foregroundStyle(Color.mayuTertiary)
            .lineLimit(1)
            .fixedSize()
            .transition(.opacity)
        }
    }
}
