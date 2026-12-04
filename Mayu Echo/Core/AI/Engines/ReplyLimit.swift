import Foundation

/// Finds a shorter reply limit to try after a server rejects the one it was sent.
///
/// Besides the model's own limit, many providers count the limit toward your credit or rate
/// limit before replying. Without this, asking for longer replies would break requests that
/// used to work.
nonisolated enum ReplyLimit {
    struct Suggestion: Equatable, Sendable {
        let tokens: Int
        /// Whether it's the model's own limit, which applies to every request. The others
        /// depend on things that change, like your credit or the length of the chat.
        var isModelLimit = false
    }

    /// Anything shorter would probably be used up by thinking before the answer starts.
    /// Showing the error is more helpful.
    private static let shortestUsefulReply = 1_024
    private static let safetyMargin = 128

    /// - Returns: Nil if the error isn't about the reply limit, or a shorter one won't help.
    static func suggested(forError message: String, statusCode: Int, current: Int) -> Suggestion? {
        guard [400, 402, 413, 422, 429, 500].contains(statusCode) else {
            return nil
        }

        // "16,384" → "16384"
        let text = message.lowercased().replacing(#/(\d),(?=\d{3})/#) { $0.output.1 }

        func shorter(_ tokens: Int) -> Suggestion? {
            tokens >= shortestUsefulReply && tokens < current ? Suggestion(tokens: tokens) : nil
        }

        if let match = text.firstMatch(of: #/can only afford (\d+)/#), let affordable = Int(match.1) {
            return shorter(affordable)
        }

        // Only when this one request is over the limit. Otherwise, waiting is what helps.
        if let match = text.firstMatch(of: #/\((?:tpm|itpm|otpm)\).*?limit:? (\d+).*?requested:? (\d+)/#),
           let limit = Int(match.1), let requested = Int(match.2) {
            return requested > limit ? shorter(current - (requested - limit) - safetyMargin) : nil
        }

        guard ![402, 429].contains(statusCode), isAboutReplyLength(text) else {
            return nil
        }

        // Not "context_window", which Groq mentions when it's the model's own limit.
        if ["context length", "context limit", "context window"].contains(where: text.contains) {
            return shorter(roomLeft(in: text, current: current) ?? current / 2)
        }

        // Other numbers can be anything, so use one that's clearly the limit if possible.
        let stated = text.matches(of: #/(?:at most|equal to) `?(\d+)/#).map(\.output.1)
        let numbers = stated.isEmpty ? text.matches(of: #/\d+/#).map(\.output) : stated
        let limit = numbers
            .compactMap { Int($0) }
            .filter { $0 >= 256 && $0 <= current }
            // "Up to 65537 (exclusive)" means 65,536.
            .map { text.contains("\($0) (exclusive)") ? $0 - 1 : $0 }
            .filter { $0 < current }
            .max()

        if let limit {
            return Suggestion(tokens: limit, isModelLimit: true)
        }

        return shorter(current / 2)
    }

    private static func isAboutReplyLength(_ text: String) -> Bool {
        let namesLimit = [
            "max_tokens", "max_completion_tokens", "max_output_tokens", "maxoutputtokens",
            "output tokens", "completion tokens", "in the completion", "in the output"
        ].contains(where: text.contains)

        let saysTooLong = [
            "too large", "too high", "too big", "exceed", "at most", "less than or equal",
            "maximum", "range"
        ].contains(where: text.contains)

        // For example, when it's shorter than a thinking budget. A lower limit can't fix that.
        return namesLimit && saysTooLong && !text.contains("must be greater than")
    }

    /// How long the reply can be when the request and the reply don't fit together.
    private static func roomLeft(in text: String, current: Int) -> Int? {
        func numbers(_ first: Substring, _ second: Substring) -> (Int, Int)? {
            guard let first = Int(first), let second = Int(second) else {
                return nil
            }
            return (first, second)
        }

        // "190000 + 32000 > 200000": the messages, the reply, and the context window.
        if let match = text.firstMatch(of: #/(\d+) \+ \d+ > (\d+)/#),
           let (input, window) = numbers(match.1, match.2) {
            return window - input - safetyMargin
        }

        // "32768 > 32768 - 500": the reply, the context window, and the messages.
        if let match = text.firstMatch(of: #/\d+ > (\d+) - (\d+)/#),
           let (window, input) = numbers(match.1, match.2) {
            return window - input - safetyMargin
        }

        // "Maximum context length is 32768 tokens. However, you requested 40000 tokens"
        if let match = text.firstMatch(
            of: #/context length is (\d+).*?(?:requested(?: about)?|total of(?: at least)?) (\d+) tokens/#
        ), let (window, total) = numbers(match.1, match.2), total > window {
            return current - (total - window) - safetyMargin
        }

        return nil
    }
}
