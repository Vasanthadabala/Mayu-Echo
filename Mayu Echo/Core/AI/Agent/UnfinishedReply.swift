import Foundation

/// Notices a reply that stops just before doing what it says it will, like "Let me search
/// the file for every sourceCode:", with no tool call after it. Small models do this often,
/// especially when the context window is full, and the turn would end there with the job half
/// done. The agent is asked to carry on instead.
nonisolated enum UnfinishedReply {
    /// How many times one turn asks the agent to carry on. A model that keeps stopping won't
    /// be helped by asking again.
    static let maximumNudges = 3

    /// What to tell the agent when a reply with no tool calls stopped short, or nil if it
    /// reads like a finished answer.
    static func nudge(for reply: String) -> String? {
        let answer = ReasoningText.split(reply).answer.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !answer.isEmpty else {
            return nil
        }

        if hasBrokenToolCall(answer) {
            return "Your tool call couldn’t be read. Send it again as valid JSON, in the format described in your instructions."
        }

        guard announcesNextStep(answer) else {
            return nil
        }

        return "You said what you’d do next, but didn’t call a tool, so nothing happened. Call the tool now. If the task is done, give your final answer instead."
    }

    /// A tool call the app couldn't read, so it never ran.
    static func hasBrokenToolCall(_ answer: String) -> Bool {
        answer.contains(LocalToolProtocol.openTag) || answer.contains("```\(LocalToolProtocol.fenceTag)")
    }

    /// Whether the last thing said is what it's about to do.
    static func announcesNextStep(_ answer: String) -> Bool {
        // "…in the JSON file:" promises something that never came.
        if answer.hasSuffix(":") {
            return true
        }

        let lastSentence = Self.lastSentence(of: answer).lowercased()

        // "Let me know…" and "I'll be…" end answers, so only clear next steps count.
        let openings = [
            "let me ", "now let me ", "next, let me ", "next let me ", "first, let me ",
            "now i'll ", "now i’ll ", "next, i'll ", "next, i’ll ", "i'll now ", "i’ll now ",
            "i will now ", "now i will ", "i'm going to ", "i’m going to ", "let's now ", "now let's ",
        ]

        return openings.contains { lastSentence.hasPrefix($0) } && !lastSentence.hasPrefix("let me know")
    }

    /// The last sentence of the last line. A sentence ends at punctuation followed by a
    /// space, so file names like MealEntry.swift stay whole.
    private static func lastSentence(of text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        var sentence = line.trimmingCharacters(in: .whitespaces)

        while let last = sentence.last, ".!?".contains(last) {
            sentence.removeLast()
        }

        let breaks = [". ", "! ", "? "].compactMap { sentence.range(of: $0, options: .backwards)?.upperBound }

        if let start = breaks.max() {
            sentence = String(sentence[start...])
        }

        return sentence.trimmingCharacters(in: .whitespaces)
    }
}
