import Foundation

/// Token counts reported by a provider for one request.
nonisolated struct TokenUsage: Hashable, Sendable {
    /// All of the prompt, including what the provider read from its cache or wrote to it.
    var inputTokens: Int?
    var outputTokens: Int?
    /// The part of the prompt the provider read from its cache, which costs a fraction of
    /// the usual price. Nil if the provider doesn't say.
    var cachedInputTokens: Int?
    /// The part of the prompt the provider added to its cache, which costs a little more
    /// than usual. Nil if the provider doesn't say.
    var cacheWriteTokens: Int?

    /// Providers report usage in pieces (Anthropic sends input first and output last), so
    /// newer values replace older ones field by field.
    func merging(_ newer: TokenUsage) -> TokenUsage {
        TokenUsage(
            inputTokens: newer.inputTokens ?? inputTokens,
            outputTokens: newer.outputTokens ?? outputTokens,
            cachedInputTokens: newer.cachedInputTokens ?? cachedInputTokens,
            cacheWriteTokens: newer.cacheWriteTokens ?? cacheWriteTokens
        )
    }
}

/// How one response performed. Useful for comparing local models on this Mac.
nonisolated struct GenerationStats: Hashable, Sendable {
    let outputTokens: Int
    /// True when the provider didn't report usage and the count is based on text length.
    let isEstimated: Bool
    let inputTokens: Int?
    let timeToFirstToken: TimeInterval
    let totalDuration: TimeInterval
    /// How much of the input the provider read from its cache, and how much it added. Nil
    /// if the provider doesn't say.
    var cachedInputTokens: Int?
    var cacheWriteTokens: Int?
    /// The model's thinking reached its limit, so Mayu ended it and the model answered from
    /// what it had.
    var thinkingReachedLimit = false

    /// Speed while actually generating. The wait for the first token (prompt processing or
    /// network) is excluded so it doesn't make the model look slower than it is.
    var tokensPerSecond: Double? {
        let generationTime = totalDuration - timeToFirstToken

        guard outputTokens > 1, generationTime > 0.05 else {
            return nil
        }

        return Double(outputTokens) / generationTime
    }

    var summary: String {
        var parts: [String] = []

        if let tokensPerSecond {
            // A decimal only matters for slow models.
            let speed = String(format: tokensPerSecond < 99.95 ? "%.1f" : "%.0f", tokensPerSecond)
            parts.append("\(isEstimated ? "~" : "")\(speed) tok/s")
        }

        parts.append("\(isEstimated ? "~" : "")\(outputTokens.formatted()) tokens")
        parts.append(String(format: "%.1fs", totalDuration))

        if thinkingReachedLimit {
            parts.append("Thinking reached its limit")
        }

        return parts.joined(separator: " · ")
    }

    var details: String {
        var lines = [
            String(format: "First token after %.2fs", timeToFirstToken),
            String(format: "Finished in %.2fs", totalDuration)
        ]

        if let inputTokens {
            lines.append("\(inputTokens.formatted()) input tokens")
        }

        // Reading costs a fraction of the usual price, and writing a little more than it.
        if let cachedInputTokens, cachedInputTokens > 0 {
            lines.append("\(cachedInputTokens.formatted()) of them read from the provider's cache")
        }

        if let cacheWriteTokens, cacheWriteTokens > 0 {
            lines.append("\(cacheWriteTokens.formatted()) of them written to the provider's cache")
        }

        if isEstimated {
            lines.append("Token count is estimated. This provider didn't report usage.")
        }

        if thinkingReachedLimit {
            lines.append("The model's thinking reached the limit for this Intelligence level, so it answered from the thinking it had done. A higher level allows more.")
        }

        return lines.joined(separator: "\n")
    }
}
