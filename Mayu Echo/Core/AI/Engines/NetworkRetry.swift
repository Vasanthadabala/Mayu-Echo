import Foundation

/// Network failures that are worth trying again: the connection dropped, timed out, or
/// couldn't be made. A long silence while a model thinks can be enough for a router or VPN
/// to close the connection, and the next try usually works.
nonisolated enum NetworkRetry {
    /// Tries after the first one fails.
    static let maximumRetries = 3

    static func isTransient(_ error: Error) -> Bool {
        guard let code = (error as? URLError)?.code else {
            return false
        }

        return [
            .networkConnectionLost, .timedOut, .cannotConnectToHost, .notConnectedToInternet,
            .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed, .cannotLoadFromNetwork
        ].contains(code)
    }

    /// Requests bigger than this can keep a model quiet long enough for the server to close
    /// the connection. Trying the same request again usually fails the same way.
    static let largeRequestTokens = 60_000

    /// The budget for the next try after a large request dropped: a good deal smaller, so
    /// older results are shortened or left out. Nil for a small request, which is tried again
    /// as it was.
    static func reducedBudget(afterSending tokens: Int) -> Int? {
        guard tokens > largeRequestTokens else {
            return nil
        }

        return max(largeRequestTokens / 2, tokens * 6 / 10)
    }

    /// An attempt that ran this long before it dropped was most likely still thinking. Trying
    /// again with as much thinking would probably drop the same way.
    static let longAttempt: TimeInterval = 90

    /// The Intelligence for the next try after an attempt dropped: a level less after a long
    /// one, so the model answers sooner. Nil to try again as it was.
    static func reducedIntelligence(
        _ intelligence: LLMGenerationOptions.Intelligence,
        afterAttemptOf duration: TimeInterval
    ) -> LLMGenerationOptions.Intelligence? {
        guard duration >= longAttempt else {
            return nil
        }

        switch intelligence {
        case .low: return nil
        case .medium: return .low
        case .high: return .medium
        case .max: return .high
        }
    }

    /// Longer each time, so a network that's coming back has time to.
    static func delay(beforeRetry retry: Int) -> TimeInterval {
        [2, 5, 10][min(max(retry, 1), 3) - 1]
    }
}
