import Foundation

/// A change to a request that gets it accepted by a server that rejected the original.
///
/// "OpenAI-compatible" servers differ in which parameters they accept, and it changes with
/// each model. Model-name lists go out of date, so the engine reads the server's error,
/// makes the matching change, and retries. It remembers what worked for each connection.
nonisolated enum RequestAdjustment: Hashable, Sendable {
    case dropStreamOptions
    /// OpenAI's reasoning models renamed `max_tokens` to `max_completion_tokens`.
    case useMaxCompletionTokens
    case dropTopP
    case dropTemperature
    /// The model has no native tool support, so describe the tools in the prompt instead.
    case promptedTools
    /// The model can't read images, so tell it one was attached instead.
    case omitImages
    /// The server needs the model's thinking from every earlier reply. DeepSeek does when
    /// tools are offered.
    case includeReasoning
    /// The model can't summarize its thinking, or the account isn't allowed to see it.
    /// OpenAI may ask to verify who you are first. Only used by the Responses API.
    case omitThinkingSummary
    /// The model can't encrypt its thinking. Only used by the Responses API.
    case omitEncryptedThinking
    /// Gemini's own thinking settings, which stream its thinking, aren't accepted, so the
    /// usual `reasoning_effort` is sent instead.
    case plainGeminiThinking
    /// The server doesn't take Anthropic's cache breakpoints, or the system prompt as the
    /// blocks that hold one. Only used by Anthropic's format.
    case omitPromptCaching

    /// The change most likely to fix an error, or nil if none applies.
    static func suggested(
        forError message: String,
        statusCode: Int,
        alreadyApplied: Set<RequestAdjustment>,
        usesTools: Bool,
        hasImages: Bool
    ) -> RequestAdjustment? {
        // Only for errors that blame the request itself, never for things like an invalid
        // key (401), no credit (402), or rate limits (429).
        guard [400, 404, 415, 422, 500, 501].contains(statusCode) else {
            return nil
        }

        let text = message.lowercased()

        func mentions(_ terms: String...) -> Bool {
            terms.contains { text.contains($0) }
        }

        var candidates: [RequestAdjustment] = []

        if mentions("max_completion_tokens") {
            candidates.append(.useMaxCompletionTokens)
        }

        if mentions("stream_options") {
            candidates.append(.dropStreamOptions)
        }

        // Some models reject the two together. Dropping top_p first keeps temperature, which
        // has a bigger effect. If that isn't enough, the next try drops temperature too.
        if mentions("top_p") {
            candidates.append(.dropTopP)
        }

        if mentions("temperature") {
            candidates.append(.dropTemperature)
        }

        let saysUnsupported = mentions("support", "not allowed", "unknown variant", "not available", "missing data")

        // Unsupported only: an image that's too large needs to be reported, not hidden.
        if hasImages, mentions("image", "vision", "multimodal"), saysUnsupported,
           !mentions("too large", "exceed", "file size", "maximum size") {
            candidates.append(.omitImages)
        }

        if usesTools, mentions("tool", "function call"), saysUnsupported {
            candidates.append(.promptedTools)
        }

        return candidates.first { !alreadyApplied.contains($0) }
    }
}
