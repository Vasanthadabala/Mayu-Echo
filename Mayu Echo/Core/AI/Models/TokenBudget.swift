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
