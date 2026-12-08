import Foundation

/// How long the agent has been working on a turn, and roughly how much it has written,
/// shown live, as in "19s · 75 tokens".
nonisolated struct TurnProgress: Equatable, Sendable {
    let startedAt: Date
    /// Estimated from what has streamed in: the answer, its thinking, and tool calls.
    var outputTokens = 0

    func summary(at date: Date) -> String {
        let time = ElapsedTime.text(from: startedAt, to: date)

        guard outputTokens > 0 else {
            return time
        }

        let tokens = outputTokens == 1 ? "1 token" : "\(ContextBreakdown.shortCount(outputTokens)) tokens"
        return "\(time) · \(tokens)"
    }
}

/// "45s", "3m 12s", "1h 5m".
nonisolated enum ElapsedTime {
    static func text(from start: Date, to now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))

        switch seconds {
        case ..<60:
            return "\(seconds)s"
        case ..<3_600:
            return "\(seconds / 60)m \(seconds % 60)s"
        default:
            return "\(seconds / 3_600)h \(seconds % 3_600 / 60)m"
        }
    }
}
