import Foundation

/// How a model's context window is shared between a request and its reply.
nonisolated struct TokenBudget: Equatable, Sendable {
    /// Covers tool descriptions and chat formatting, which aren't counted in the messages.
    private static let overhead = 1_024

    let contextLength: Int
    /// The longest reply to allow, including any thinking.
    let requestedReply: Int

    /// Kept free for the reply, however long the chat gets. It's never more than a quarter
    /// of the window, so a long reply limit can't crowd out the question.
    var reservedReply: Int {
        max(min(requestedReply, contextLength / 4), 1)
    }

    /// The most the messages can use.
    var input: Int {
        max(contextLength - reservedReply - Self.overhead, contextLength / 3)
    }

    /// How long the reply can be after `inputTokens` of messages. Short chats leave room for
    /// long replies.
    ///
    /// Token counts are estimates, and code often uses more than expected, so this allows
    /// for a quarter more.
    func reply(afterInput inputTokens: Int) -> Int {
        let free = contextLength - inputTokens * 5 / 4 - Self.overhead * 2
        return min(requestedReply, max(free, reservedReply))
    }
}

/// How a reply from a model on this Mac is shared between thinking and the answer.
///
/// Thinking gets its own limit at each Intelligence level, and the answer gets room of its
/// own. When the thinking reaches its limit, the engine ends it and the model answers from
/// what it has, so a long think can't use up the reply and leave no answer.
nonisolated struct LocalReplyLimits: Equatable, Sendable {
    /// The most the thinking can use, or nil when the engine doesn't limit it separately.
    let thinking: Int?
    /// The most the answer can use. Without a separate thinking limit, this covers any
    /// thinking too.
    let answer: Int

    /// From here up, a window has room for longer thinking and answers. It's 128K, counting
    /// models that call 128,000 tokens 128K.
    static let largeWindow = 128_000

    /// The longest answer: room for a whole code file, or a document of about 6,000 words.
    /// A 128K window has room for twice that from Medium up. Low's answers stay short.
    static func longestAnswer(
        for intelligence: LLMGenerationOptions.Intelligence,
        contextLength: Int
    ) -> Int {
        intelligence != .low && contextLength >= largeWindow ? 16_384 : 8_192
    }

    /// How long a model may think at each level. A 128K window lets High and Max think
    /// longer. Low answers without thinking.
    static func thinkingLimit(
        for intelligence: LLMGenerationOptions.Intelligence,
        contextLength: Int
    ) -> Int? {
        let isLarge = contextLength >= largeWindow

        return switch intelligence {
        case .low: nil
        case .medium: 4_096
        case .high: isLarge ? 8_192 : 6_144
        case .max: isLarge ? 12_288 : 8_192
        }
    }
}

nonisolated extension LocalReplyLimits {
    /// - Parameters:
    ///   - limitsThinking: Whether the engine can end the thinking on its own, which it can
    ///     when the prompt opens the thinking block.
    ///   - longestReply: The longest reply the chat allows, thinking included.
    ///   - contextLength: The model's context window.
    ///   - available: How much of the context window the reply can use.
    init(
        intelligence: LLMGenerationOptions.Intelligence,
        limitsThinking: Bool,
        longestReply: Int,
        contextLength: Int,
        available: Int
    ) {
        let room = max(min(longestReply, available), 1)
        let longestAnswer = Self.longestAnswer(for: intelligence, contextLength: contextLength)
        let thinkingLimit = Self.thinkingLimit(for: intelligence, contextLength: contextLength)

        guard limitsThinking, let thinkingLimit else {
            // A model may still think on its own, so it gets the level's whole reply, shared.
            thinking = nil
            answer = min(room, longestAnswer + (thinkingLimit ?? 0))
            return
        }

        // When a long chat leaves too little room for both, the thinking gives way first,
        // and never takes more than half, so there's still room for a real answer.
        let thinking = min(thinkingLimit, max(room - longestAnswer, room / 2))
        self.thinking = thinking
        answer = min(longestAnswer, room - thinking)
    }
}

nonisolated enum TokenCount {
    /// The smallest context window with room for both a question and a reply.
    static let smallestContext = 2_048
    private static let largest = 100_000_000

    /// Reads "200000", "200,000", "2,00,000", "200K", or "1.05M". Nil if it isn't clearly a number, since
    /// guessing could turn "1M" into 1.
    static func parse(_ text: String) -> Int? {
        var number = text.lowercased()
            .replacingOccurrences(of: "tokens", with: "")
            // Some countries separate thousands with spaces, or, in Switzerland, apostrophes.
            .filter { !$0.isWhitespace && !"_'’".contains($0) }
        var multiplier = 1.0

        if number.hasSuffix("k") {
            multiplier = 1_000
        } else if number.hasSuffix("m") {
            multiplier = 1_000_000
        }

        if multiplier > 1 {
            number.removeLast()
        } else if number.wholeMatch(of: #/\d{1,3}(\.\d{3})+/#) != nil {
            // Some countries write 200,000 as 200.000.
            number.removeAll { $0 == "." }
        }

        // "128,000", or "1,28,000" in India. The app shows numbers the way the user's region
        // writes them, so it has to accept them that way too.
        if number.wholeMatch(of: #/\d{1,3}(,\d{3})+(\.\d+)?/#) != nil
            || number.wholeMatch(of: #/\d{1,2}(,\d{2})*,\d{3}/#) != nil {
            number.removeAll { $0 == "," }
        }

        guard number.wholeMatch(of: #/[0-9]+(\.[0-9]+)?/#) != nil, let value = Double(number) else {
            return nil
        }

        let total = (value * multiplier).rounded()

        guard total >= 1, total <= Double(largest), multiplier > 1 || value == total else {
            return nil
        }

        return Int(total)
    }
}
