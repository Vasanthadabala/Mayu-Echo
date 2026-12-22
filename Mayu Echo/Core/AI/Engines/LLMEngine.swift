import Foundation

nonisolated protocol LLMEngine: Sendable {
    func load(model: LLMModel) async throws

    func streamChat(
        messages: [LLMMessage],
        model: LLMModel,
        options: LLMGenerationOptions,
        toolAccess: AgentToolAccess
    ) async -> AsyncThrowingStream<LLMStreamEvent, Error>

    func cancel() async
}

extension AsyncThrowingStream<LLMStreamEvent, Error>.Continuation {
    /// Ends a filtered stream: shows any text still held back, then reports the tool calls.
    nonisolated func finishToolAwareStream(_ filter: inout ToolAwareStreamFilter) {
        let (text, calls) = filter.finish()

        if !text.isEmpty {
            yield(.token(text))
        }

        if !calls.isEmpty {
            yield(.toolCalls(calls))
        }
    }
}

nonisolated struct ToolCallRequest: Sendable, Hashable, Codable, Identifiable {
    let id: String
    let name: String
    let argumentsJSON: String
}

nonisolated enum LLMStreamEvent: Sendable, Hashable {
    case token(String)
    /// The model's thinking, for providers that stream it separately from the answer.
    case reasoning(String)
    /// Token counts from the provider. May arrive more than once per response.
    case usage(TokenUsage)
    /// Fired on every incremental fragment of a tool call while it's still streaming in,
    /// so the UI can show a live preview (e.g. a file edit's content growing) before the
    /// call is complete. `argumentsJSON` is the accumulated-so-far raw JSON, which is not
    /// guaranteed to be valid/parseable until the call finishes.
    case toolCallProgress(index: Int, name: String?, argumentsJSON: String)
    case toolCalls([ToolCallRequest])
    /// Sent with tool calls, to be returned to the model along with their results.
    case providerReply(ProviderReply)
    /// The reply was cut off because it reached the response token limit.
    case reachedTokenLimit
    /// The model's thinking reached its limit, so it was ended and the model answered from
    /// what it had.
    case thinkingReachedLimit
    case completed
}

enum LLMEngineError: LocalizedError, Sendable {
    case emptyPrompt
    case invalidEndpoint(String)
    case invalidModelDirectory(String)
    case modelNotLoaded
    case modelNotDownloaded(String)
    /// An API connection has no key saved for it.
    case missingAPIKey(String)
    case providerUnavailable(String)
    case unsupportedModel(String)
    /// A remote API request reached the server but it responded with an error — the
    /// string is already a clean, human-readable message (extracted from the response
    /// body's JSON where possible), not a connectivity problem.
    case apiError(String)
    /// The server said it's overloaded or had a fault of its own, partway through a reply.
    /// Unlike `apiError`, the same request is worth sending again.
    case serverBusy(String)
    /// The reply ended before it was finished, without the server saying why. Worth another
    /// try or two, but not minutes of them: each one is a whole reply, and a server that always
    /// ends this way won't change.
    case replyCutOff(String)
    /// Trying again for minutes didn't get through, so the work stopped where it was. The
    /// string says why. What was done is kept, and Continue carries on from there.
    case stalled(String)
    /// The server turned the request down as too long for the model. Sending less of the
    /// earlier conversation can get it through.
    case contextOverflow(String)
    /// Auto-load is off, so the user has to load the model first.
    case modelNeedsManualLoad(String)
    case busy
    /// Another session is using a model on this Mac.
    case localModelInUse
    case emptyResponse
    /// A model file that was added from elsewhere isn't there any more.
    case modelFileMissing(String)
    /// llama.cpp couldn't open a model's file.
    case modelFileUnreadable(String)
    /// llama.cpp gave up on a reply. Not tried again by itself: on this Mac that means reading
    /// the whole conversation again, most likely to run out of memory at the same place.
    case localReplyFailed(String)
    case nothingToDescribe
    /// The context size chosen in Settings doesn't fit in memory with the model.
    case contextTooLarge(String, String)

    var errorDescription: String? {
        switch self {
        case .emptyPrompt:
            return "Add a message before running the model."
        case .invalidEndpoint(let endpoint):
            return "The local provider endpoint is invalid: \(endpoint)"
        case .invalidModelDirectory(let path):
            return "The local model folder is incomplete: \(path)"
        case .modelNotLoaded:
            return "No local model is loaded."
        case .modelNotDownloaded(let model):
            return "\(model) is not downloaded yet."
        case .missingAPIKey(let connection):
            return "\(connection) has no API key. Add one in Models, with Edit… in the connection’s menu."
        case .providerUnavailable(let provider):
            return "\(provider) is not reachable. Make sure its local server is running."
        case .unsupportedModel(let model):
            return "\(model) is not supported by this engine."
        case .apiError(let message), .serverBusy(let message), .replyCutOff(let message),
             .contextOverflow(let message), .stalled(let message):
            return message
        case .modelNeedsManualLoad(let model):
            return "\(model) isn't loaded. Load it in Models, or turn on “Load automatically” in Settings → Models."
        case .busy:
            return "The model is busy. Try again when it finishes."
        case .localModelInUse:
            return "Models on this Mac can only write one reply at a time, and one is being written in another chat. Try again when it’s finished, or use an API model."
        case .emptyResponse:
            return "The model returned an empty response."
        case .modelFileMissing(let model):
            return "The file for \(model) was moved or deleted. Find it again in Models, or choose another model."
        case .localReplyFailed(let model):
            return "\(model) stopped before its reply was finished. This Mac may be short of memory: close other apps, or choose a smaller context window in Settings → Context."
        case .modelFileUnreadable(let model):
            return "\(model) couldn’t be opened. The file may be damaged, or a kind of model that llama.cpp doesn’t support yet."
        case .nothingToDescribe:
            return "There are no text changes to describe."
        case .contextTooLarge(let model, let size):
            return "\(model) couldn’t load with a \(size) context window. There isn’t enough memory. Choose a smaller one, or Auto, in Settings → Context."
        }
    }
}
