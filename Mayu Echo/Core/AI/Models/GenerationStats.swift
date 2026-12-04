import Foundation

/// Token counts reported by a provider for one request.
nonisolated struct TokenUsage: Hashable, Sendable {
    var inputTokens: Int?
    var outputTokens: Int?

    /// Providers report usage in pieces (Anthropic sends input first and output last), so
    /// newer values replace older ones field by field.
    func merging(_ newer: TokenUsage) -> TokenUsage {
        TokenUsage(
            inputTokens: newer.inputTokens ?? inputTokens,
            outputTokens: newer.outputTokens ?? outputTokens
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
            parts.append(String(format: "%@%.1f tok/s", isEstimated ? "~" : "", tokensPerSecond))
        }

        parts.append("\(isEstimated ? "~" : "")\(outputTokens.formatted()) tokens")
        parts.append(String(format: "%.1fs", totalDuration))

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

        if isEstimated {
            lines.append("Token count is estimated. This provider didn't report usage.")
        }

        return lines.joined(separator: "\n")
    }
}
