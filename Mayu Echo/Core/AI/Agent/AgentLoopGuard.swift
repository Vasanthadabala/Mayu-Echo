import Foundation

/// Keeps the agent working until it's done, while stopping one
/// that's stuck. There's no small step limit, so a long audit or refactor isn't cut off.
nonisolated enum AgentLoopGuard {
    /// The same request this many times in a row means the agent is going round in circles.
    static let repeatLimit = 3
    /// A ceiling so nothing can run, and cost, forever. The user can stop sooner.
    static let stepLimit = 200

    /// What a step asked for. Two steps with the same signature made the same requests.
    ///
    /// Checking on a background command is the same request each time, with a different
    /// answer: an agent waiting for a build or a server to start isn't going round in
    /// circles. Those steps never match one another.
    static func signature(of calls: [ToolCallRequest]) -> String {
        if calls.contains(where: { $0.name == BackgroundCommandTools.readToolName }) {
            return UUID().uuidString
        }

        return calls
            .map { "\($0.name)\u{1F}\($0.argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines))" }
            .sorted()
            .joined(separator: "\u{1E}")
    }

    /// Whether the last few steps all asked for exactly the same thing.
    static func isStuck(_ signatures: [String]) -> Bool {
        signatures.count >= repeatLimit && Set(signatures.suffix(repeatLimit)).count == 1
    }
}
