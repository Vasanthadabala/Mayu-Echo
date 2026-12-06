import Foundation

/// When to summarize a chat on its own, like Claude and ChatGPT do once a conversation
/// nearly fills the context window. Without it, the oldest messages are left out instead.
nonisolated enum AutoCompact {
    /// Earlier messages are summarized once a request would fill this much of what it can
    /// hold. The rest leaves room for the summary to be written and the chat to go on.
    static let threshold = 0.85

    /// Whether to summarize before replying to the last message of `transcript`.
    ///
    /// - Parameters:
    ///   - overheadTokens: The instructions and tools sent with each request.
    ///   - inputBudget: The most a request can hold (see `ConversationHistory.inputBudget`).
    static func isNeeded(transcript: [LLMMessage], overheadTokens: Int, inputBudget: Int) -> Bool {
        let active = ConversationHistory.activeMessages(in: transcript)

        // There has to be a reply before the new message, or there's nothing to summarize.
        guard inputBudget > 0, active.dropLast().contains(where: { $0.role == .assistant }) else {
            return false
        }

        let used = ConversationHistory.estimatedTokens(in: active) + overheadTokens
        return Double(used) >= Double(inputBudget) * threshold
    }
}
