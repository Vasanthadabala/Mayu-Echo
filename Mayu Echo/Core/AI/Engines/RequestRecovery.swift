import Foundation

/// What a server has turned out to accept. Later requests start from here, so only the first
/// one has to find out.
nonisolated struct ServerLimits: Equatable, Sendable {
    var adjustments: Set<RequestAdjustment> = []
    var maximumReply: Int?
    /// Nil if it's still unknown. Empty if the server doesn't accept any.
    var efforts: [ReasoningEffort]?
    var allowsAdaptiveThinking = true
    /// Whether an OpenAI-compatible connection should use the Responses API instead of Chat
    /// Completions. Nil until an error says it's needed. False if the server doesn't offer it.
    var usesResponses: Bool?
}

/// Prepares a request, then works out how to fix it each time the server rejects it.
nonisolated struct RequestRecovery: Sendable {
    private(set) var request: RemoteChatRequest
    /// Only worth keeping if the request works.
    private(set) var limits: ServerLimits
    private let info: APIModelInfo?
    private var replyReductions = 0
    /// What to go back to if the server doesn't offer the Responses API.
    private var chatCompletions: (request: RemoteChatRequest, limits: ServerLimits)?

    private static let maximumReplyReductions = 4

    init(_ request: RemoteChatRequest, info: APIModelInfo?, limits: ServerLimits) {
        self.limits = limits
        self.request = request
        self.info = info

        if request.format == .openAICompatible, limits.usesResponses == true {
            self.request.format = .openAIResponses
        }

        self.request.effort = bestEffort
        self.request.usesAdaptiveThinking = limits.allowsAdaptiveThinking && info?.supportsAdaptiveThinking == true

        let longestReply = [info?.maximumReply, limits.maximumReply].compactMap(\.self).min() ?? .max
        let window = info?.contextLength
            ?? request.config.usableContextLength
            ?? LLMModel.defaultAPIContextLength

        self.request.replyTokens = TokenBudget(
            contextLength: window,
            requestedReply: min(request.options.maxTokens, longestReply)
        ).reply(afterInput: ConversationHistory.estimatedTokens(in: request.messages))
    }

    /// The closest level to the user's choice that the model is known to support.
    private var bestEffort: ReasoningEffort? {
        let desired = request.options.intelligence.effort

        guard let supported = limits.efforts ?? info?.efforts else {
            return desired
        }

        return desired.closest(in: supported)
    }

    /// Changes the request to fix an error. Each change is only tried once, or makes the
    /// request smaller, so this can't go on forever.
    ///
    /// - Parameters:
    ///   - explanation: What the provider said was wrong, if anything. The rest of the
    ///     response isn't used. It may repeat the request, so words from the user's chat
    ///     could be mistaken for the problem.
    ///   - parameter: The setting the provider blames. Its explanation may only mention the
    ///     value. It's only used for thinking, so other errors are still shown.
    /// - Returns: False if there's nothing left to try.
    mutating func recover(from explanation: String?, parameter: String? = nil, statusCode: Int) -> Bool {
        if goBackToChatCompletions(statusCode: statusCode) {
            return true
        }

        let message = explanation ?? ""
        // Never for things like an invalid key (401) or rate limits (429).
        let blamesRequest = [400, 404, 415, 422, 500, 501].contains(statusCode)
        let details = "\(message) \(parameter ?? "")".lowercased()

        // Switching has to come first. The error that asks for it also mentions thinking and
        // tools, so the other fixes would turn off thinking, then describe the tools in the
        // prompt. Caching comes before thinking for the same reason: an error about a cache
        // breakpoint names the block it's on.
        if blamesRequest, switchToResponses(message.lowercased()) || fixPromptCaching(details)
            || fixGeminiThinking(details) || fixReturnedThinking(details)
            || fixThinkingExtras(details) || fixThinking(details) {
            return true
        }

        if replyReductions < Self.maximumReplyReductions,
           let shorter = ReplyLimit.suggested(
               forError: message,
               statusCode: statusCode,
               current: request.replyTokens
           ) {
            replyReductions += 1
            request.replyTokens = shorter.tokens

            if shorter.isModelLimit {
                limits.maximumReply = shorter.tokens
            }

            return true
        }

        if let adjustment = RequestAdjustment.suggested(
            forError: message,
            statusCode: statusCode,
            alreadyApplied: limits.adjustments,
            usesTools: request.offersTools,
            hasImages: request.hasImages
        ) {
            limits.adjustments.insert(adjustment)
            return true
        }

        // If the server doesn't say what it didn't like, try without these optional settings.
        // Never if it does, because another try could hide what it said. This isn't
        // remembered: if something else caused the error, thinking would stay off without
        // the user knowing.
        if [400, 422].contains(statusCode), Self.saysNothingUseful(message.lowercased()) {
            if request.effort != nil || request.usesAdaptiveThinking {
                request.effort = nil
                request.usesAdaptiveThinking = false
                return true
            }

            // Then without caching, the other thing a server that copies Anthropic's API may
            // not take. This one is remembered: nothing is lost without it but the saving,
            // and otherwise every request would fail once first.
            if cachesPrompt, !request.config.isAnthropic {
                limits.adjustments.insert(.omitPromptCaching)
                return true
            }
        }

        return false
    }

    private static func saysNothingUseful(_ explanation: String) -> Bool {
        [
            "", "bad request", "invalid request", "invalid_request_error", "provider returned error",
            "unprocessable entity", "unprocessable content", "validation error"
        ].contains(explanation.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)))
    }

    // MARK: - Choosing the API

    /// Some of OpenAI's models can only use tools with the Responses API. Others only work
    /// there. The error says so, so there's no need for a list of models.
    private mutating func switchToResponses(_ message: String) -> Bool {
        guard request.format == .openAICompatible, limits.usesResponses == nil else {
            return false
        }

        let suggestsIt = message.contains("/responses") || message.contains("responses api")
        // It's this API that can't use tools, not the model.
        let needsAnotherAPIForTools = request.offersTools
            && (message.contains("chat/completions") || message.contains("chat completions"))
            && (message.contains("tool") || message.contains("function"))
            && message.contains("support")

        guard suggestsIt || needsAnotherAPIForTools else {
            return false
        }

        chatCompletions = (request, limits)
        limits.usesResponses = true
        request.format = .openAIResponses

        // Tools and thinking may both work there, even if they couldn't be used before.
        limits.adjustments.remove(.promptedTools)

        if limits.efforts == [] {
            limits.efforts = nil
        }

        request.effort = bestEffort
        return true
    }

    /// Some servers pass on OpenAI's errors but don't offer its Responses API. The first
    /// request will fail again, but this time it'll be fixed another way, or its error shown.
    private mutating func goBackToChatCompletions(statusCode: Int) -> Bool {
        // Only right after switching. Later, it means something else, like a missing model.
        guard let previous = chatCompletions, [404, 405, 501].contains(statusCode) else {
            return false
        }

        (request, limits) = previous
        limits.usesResponses = false
        chatCompletions = nil
        return true
    }

    // MARK: - Prompt caching

    private var cachesPrompt: Bool {
        request.format == .anthropicCompatible && !limits.adjustments.contains(.omitPromptCaching)
    }

    /// Servers that copy Anthropic's API don't all take its cache breakpoints, or the system
    /// prompt as the blocks that hold one. Without them the request is what it was before
    /// caching, and only costs more.
    private mutating func fixPromptCaching(_ details: String) -> Bool {
        guard cachesPrompt else {
            return false
        }

        let rejectsBreakpoints = ["cache_control", "cache control", "cachecontrol"].contains(where: details.contains)
        // "system: Input should be a valid string", for one. Anthropic's own API takes
        // blocks, so there it would be about something else.
        let rejectsSystemBlocks = !request.config.isAnthropic && details.contains("system")
            && ["string", "array", "list"].contains(where: details.contains)

        guard rejectsBreakpoints || rejectsSystemBlocks else {
            return false
        }

        limits.adjustments.insert(.omitPromptCaching)
        return true
    }

    // MARK: - Thinking that's sent back

    private mutating func fixReturnedThinking(_ details: String) -> Bool {
        // DeepSeek needs its thinking from every turn, not just this one.
        if details.contains("reasoning_content"),
           ["pass", "missing", "required"].contains(where: details.contains),
           request.format == .openAICompatible,
           !limits.adjustments.contains(.includeReasoning) {
            limits.adjustments.insert(.includeReasoning)
            return true
        }

        let isAboutReturnedThinking = [
            "signature", "thinking block", "redacted_thinking", "bound to a different conversation",
            "reasoning_details", "reasoning_content", "extra_content",
            // The Responses API. The last one is the position of the part it rejected.
            "encrypted content", "encrypted_content", "type 'reasoning'", "'reasoning' item",
            "items are not persisted", "input["
        ].contains(where: details.contains)

        // It only affects this request, so it isn't remembered.
        guard isAboutReturnedThinking, request.hasThinkingToReturn else {
            return false
        }

        request.returnsThinking = false
        return true
    }

    // MARK: - Thinking settings

    /// Not every Gemini model or server takes the settings that stream its thinking. The
    /// usual setting still works, and its own fixes can take over from there.
    private mutating func fixGeminiThinking(_ details: String) -> Bool {
        guard request.config.isGoogleGemini, request.format == .openAICompatible,
              !limits.adjustments.contains(.plainGeminiThinking),
              ["thinking", "thought", "extra_body"].contains(where: details.contains),
              // A "thought signature" error is about thinking that was sent back, which has
              // its own fix. This one would be remembered, and stop thinking being shown.
              !(details.contains("signature") && request.hasThinkingToReturn) else {
            return false
        }

        limits.adjustments.insert(.plainGeminiThinking)
        return true
    }

    /// Leaves out an extra that isn't supported, so thinking can stay on.
    private mutating func fixThinkingExtras(_ details: String) -> Bool {
        guard request.format == .openAIResponses, request.effort != nil else {
            return false
        }

        if details.contains("summar") {
            return limits.adjustments.insert(.omitThinkingSummary).inserted
        }

        if details.contains("encrypted") || details.contains("'include'") {
            return limits.adjustments.insert(.omitEncryptedThinking).inserted
        }

        return false
    }

    private mutating func fixThinking(_ details: String) -> Bool {
        let isUnsupported = [
            "support", "not allowed", "not permitted", "unknown", "unrecognized", "unexpected", "invalid"
        ].contains(where: details.contains)
        let mentionsEffort = details.contains("effort") || details.contains("output_config")

        if request.usesAdaptiveThinking, !mentionsEffort, isUnsupported,
           details.contains("thinking") || details.contains("adaptive") {
            limits.allowsAdaptiveThinking = false
            request.usesAdaptiveThinking = false
            return true
        }

        guard let effort = request.effort,
              mentionsEffort || (isUnsupported && (details.contains("thinking") || details.contains("reasoning"))) else {
            return false
        }

        // Use a level the error says is supported, instead of giving up on the setting.
        let supported = ReasoningEffort.levels(in: details).filter { $0 != effort }

        if limits.efforts == nil, let closest = effort.closest(in: supported) {
            limits.efforts = supported
            request.effort = closest
        } else {
            limits.efforts = []
            request.effort = nil
        }

        return true
    }
}
