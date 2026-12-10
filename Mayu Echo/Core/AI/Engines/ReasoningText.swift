import Foundation

/// Separates a model's inline `<think>…</think>` block from its answer. Reasoning models such
/// as DeepSeek R1 and Qwen3 write their thinking straight into the reply when run locally.
nonisolated enum ReasoningText {
    struct Parts: Equatable, Sendable {
        var reasoning: String?
        var answer: String
        /// The thinking block hasn't been closed yet, so the model is still thinking.
        var isThinking = false
    }

    /// The tags a thinking block opens and closes with.
    static let tags = [("<think>", "</think>"), ("<thinking>", "</thinking>")]

    /// Only a block at the very start counts, so an answer that merely mentions `<think>`
    /// (say, in a code sample) is left alone.
    static func split(_ text: String) -> Parts {
        let trimmed = text.drop(while: \.isWhitespace)

        for (open, close) in tags {
            if trimmed.hasPrefix(open) {
                let body = trimmed.dropFirst(open.count)

                guard let closeRange = body.range(of: close) else {
                    return Parts(reasoning: clean(body), answer: "", isThinking: true)
                }

                return Parts(
                    reasoning: clean(body[..<closeRange.lowerBound]),
                    answer: String(body[closeRange.upperBound...])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
        }

        return Parts(reasoning: nil, answer: text)
    }

    /// The thinking tag a prompt ends with, if any. Some chat templates (Qwen3.5 and later)
    /// open the thinking block in the prompt, so the model's reply starts inside it and only
    /// closes it.
    static func openTag(endingPrompt promptEnd: String) -> String? {
        let trimmed = promptEnd.trimmingCharacters(in: .whitespacesAndNewlines)
        return tags.first { trimmed.hasSuffix($0.0) }?.0
    }

    /// Whether a piece of thinking, as it streams in, ends a line or a sentence: a clean place
    /// to stop thinking that has reached its limit.
    static func endsAThought(_ piece: String) -> Bool {
        if piece.contains("\n") {
            return true
        }

        let trimmed = piece.trimmingCharacters(in: .whitespaces)
        return trimmed.last.map { ".!?。！？".contains($0) } ?? false
    }

    /// The tag that closes a thinking block opened with `openTag`.
    static func closeTag(for openTag: String) -> String? {
        let trimmed = openTag.trimmingCharacters(in: .whitespacesAndNewlines)
        return tags.first { $0.0 == trimmed }?.1
    }

    private static func clean(_ text: Substring) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
