import Foundation

actor RemoteAPIEngine: LLMEngine {
    private var generationTask: Task<Void, Never>?
    private var generationID: UUID?
    /// Each chat has its own engine, so what's learned about servers is kept in one place for
    /// all of them. Otherwise every new chat would have to learn it again.
    private static let knowledge = RemoteServerKnowledge()

    /// Quick tries for a connection that couldn't be opened, often a reused one the server
    /// had already closed. Longer outages are tried again by the agent, which says so.
    private static let maximumRetries = 2
    /// How long to keep trying quietly when the server says it's busy or over its limit,
    /// which helpers working at once can run into. Past that it throws `serverBusy`, and
    /// whoever asked goes on trying where the user can see it (see `NetworkRetry.patience`).
    private static let busyServerWindow: TimeInterval = 20
    /// How long to go without a model's details after asking for them failed. Without this,
    /// they'd be asked for again before every step of an agent's turn.
    private static let failedInfoLifetime: TimeInterval = 60

    func availableModels() async throws -> [LLMModel] {
        APIProviderCatalog.allModels
    }

    func load(model: LLMModel) async throws {
        guard model.provider == .api else {
            throw LLMEngineError.unsupportedModel(model.displayName)
        }
        // Remote connections don't require an explicit load step.
    }

    func streamChat(
        messages: [LLMMessage],
        model: LLMModel,
        options: LLMGenerationOptions,
        toolAccess: AgentToolAccess
    ) async -> AsyncThrowingStream<LLMStreamEvent, Error> {
        generationTask?.cancel()

        let generationID = UUID()
        let stream = AsyncThrowingStream<LLMStreamEvent, Error>.makeStream(of: LLMStreamEvent.self)
        let task = Task {
            await runGeneration(
                messages: messages,
                model: model,
                options: options,
                toolAccess: toolAccess,
                continuation: stream.continuation
            )
            clearGenerationTask(id: generationID)
        }

        self.generationID = generationID
        generationTask = task
        stream.continuation.onTermination = { @Sendable _ in
            task.cancel()
        }

        return stream.stream
    }

    func cancel() async {
        generationTask?.cancel()
        generationTask = nil
        generationID = nil
    }

    private func clearGenerationTask(id: UUID) {
        guard generationID == id else {
            return
        }

        generationTask = nil
        generationID = nil
    }

    private func runGeneration(
        messages: [LLMMessage],
        model: LLMModel,
        options: LLMGenerationOptions,
        toolAccess: AgentToolAccess,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) async {
        do {
            guard let configID = model.apiProviderConfigID,
                  let config = APIProviderCatalog.config(withID: configID)?.resolved(for: model) else {
                throw LLMEngineError.apiError("The connection for \(model.displayName) was removed. Choose another model, or add the connection again in Models.")
            }

            let secret = APIProviderCatalog.apiKey(for: config)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            // Ollama, LM Studio, and other servers people run themselves often don't use keys.
            guard !secret.isEmpty || !config.requiresKey else {
                throw LLMEngineError.missingAPIKey(config.name)
            }

            let request = RemoteChatRequest(
                config: config,
                apiKey: try await APICredentials.credential(for: config, secret: secret),
                messages: messages,
                options: options,
                toolAccess: toolAccess
            )

            // While the model thinks, nothing may come back for minutes, and quiet
            // connections were being closed. This keeps the connection busy until it's done.
            let keepAlive = config.isLocalServer ? nil : URL(string: config.normalizedBaseURL).flatMap(ConnectionKeepAlive.shared.begin)
            defer {
                if let keepAlive {
                    ConnectionKeepAlive.shared.end(keepAlive)
                }
            }

            let (bytes, format, adjustments) = try await send(request)
            let usesPromptedTools = request.offersTools && adjustments.contains(.promptedTools)

            switch format {
            case .openAICompatible:
                try await readOpenAIStream(
                    bytes,
                    usesPromptedTools: usesPromptedTools,
                    continuation: continuation
                )
            case .openAIResponses:
                try await readResponsesStream(
                    bytes,
                    usesPromptedTools: usesPromptedTools,
                    continuation: continuation
                )
            case .anthropicCompatible:
                try await readAnthropicStream(bytes, continuation: continuation)
            }

            continuation.yield(.completed)
            continuation.finish()
        } catch {
            continuation.finish(throwing: error)
        }
    }

    // MARK: - Sending

    /// Sends the request. If the server rejects part of it, changes the request and tries
    /// again. If the server is busy, waits briefly and tries again.
    ///
    /// - Returns: The reply, along with the format and adjustments that worked.
    private func send(_ request: RemoteChatRequest) async throws -> (
        bytes: URLSession.AsyncBytes,
        format: APIProviderFormat,
        adjustments: Set<RequestAdjustment>
    ) {
        // Includes the format, because the same server can accept different things in each.
        let key = [request.config.format.rawValue, request.config.normalizedBaseURL, request.config.modelID]
            .joined(separator: "|")
        var recovery = RequestRecovery(
            request,
            info: await info(for: request, key: key),
            limits: await Self.knowledge.limits(for: key) ?? ServerLimits()
        )
        var retries = 0
        var busyRetries = 0
        let start = Date()

        while true {
            try Task.checkCancellation()

            let bytes: URLSession.AsyncBytes
            let response: URLResponse

            do {
                (bytes, response) = try await URLSession.shared.bytes(
                    for: recovery.request.urlRequest(adjustments: recovery.limits.adjustments)
                )
            } catch where NetworkRetry.isTransient(error) && retries < Self.maximumRetries {
                // Often a reused connection the server or network had already closed.
                retries += 1
                try await Task.sleep(for: .seconds(Double(retries)))
                continue
            }

            guard let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) else {
                await Self.knowledge.setLimits(recovery.limits, for: key)
                return (bytes, recovery.request.format, recovery.limits.adjustments)
            }

            let body = try await Self.errorBody(from: bytes)
            let message = Self.friendlyErrorMessage(from: body, statusCode: http.statusCode)

            if recovery.recover(
                from: Self.explanation(in: body),
                parameter: Self.blamedParameter(in: body),
                statusCode: http.statusCode
            ) {
                continue
            }

            // A used-up quota won't come back in the next few seconds, so that isn't waited
            // for quietly: the reason is shown while it's tried again.
            if !Self.isHardLimit(body, statusCode: http.statusCode),
               let delay = Self.retryDelay(for: http, attempt: busyRetries),
               Date().timeIntervalSince(start) + delay < Self.busyServerWindow {
                busyRetries += 1
                try await Task.sleep(for: .seconds(delay))
                continue
            }

            // Nothing was sent to sign in with, so that's what to fix.
            if http.statusCode == 401, request.apiKey.isEmpty {
                throw LLMEngineError.missingAPIKey(request.config.name)
            }

            if Self.isContextOverflow(message, statusCode: http.statusCode) {
                throw LLMEngineError.contextOverflow(message)
            }

            // The server's own trouble, or a limit that resets: worth trying again for a
            // while. A wrong key or a request it can't accept isn't.
            throw Self.mayPass(statusCode: http.statusCode)
                ? LLMEngineError.serverBusy(message)
                : LLMEngineError.apiError(message)
        }
    }

    /// Whether the server refused the request because it's longer than the model's context
    /// window. Sizes are estimated before sending, and code uses more tokens than prose.
    static func isContextOverflow(_ message: String, statusCode: Int) -> Bool {
        guard [400, 413, 422].contains(statusCode) else {
            return false
        }

        let text = message.lowercased()
        return [
            "prompt is too long", "context length", "context window", "context_length_exceeded",
            "too many tokens", "input is too long", "maximum context", "exceeds the maximum number of tokens",
            // llama.cpp's server, and LM Studio's.
            "input token count", "context size", "context the overflows", "exceed_context_size"
        ].contains { text.contains($0) }
    }

    private func info(for request: RemoteChatRequest, key: String) async -> APIModelInfo? {
        if let known = await Self.knowledge.info(for: key) {
            return known
        }

        guard let infoRequest = APIModelInfo.request(for: request.config, apiKey: request.apiKey) else {
            return nil
        }

        guard let (data, response) = try? await URLSession.shared.data(for: infoRequest),
              let statusCode = (response as? HTTPURLResponse)?.statusCode else {
            // Offline or timed out. A cancelled request says nothing about the server.
            if !Task.isCancelled {
                await Self.knowledge.setInfo(nil, for: key, lasting: Self.failedInfoLifetime)
            }
            return nil
        }

        switch statusCode {
        case 200:
            let info = APIModelInfo.parse(data, for: request.config)
            await Self.knowledge.setInfo(info, for: key)
            return info
        case 404, 405:
            // It isn't offered here, so don't ask again.
            await Self.knowledge.setInfo(nil, for: key)
            return nil
        default:
            // Something that might change, like an invalid key or a busy server.
            await Self.knowledge.setInfo(nil, for: key, lasting: Self.failedInfoLifetime)
            return nil
        }
    }

    /// Whether a refusal with this status might not be refused next time: a timeout, a rate
    /// limit, or a fault on the server's side.
    static func mayPass(statusCode: Int) -> Bool {
        [408, 425, 429].contains(statusCode) || (500...599).contains(statusCode)
    }

    /// How long to wait before trying again quietly, or nil to leave it to the caller.
    static func retryDelay(for response: HTTPURLResponse, attempt: Int) -> TimeInterval? {
        // A 500 is the server's own fault and often passes, but it can also be how a server
        // reports a request it can't handle, so it's only tried once more quietly.
        if response.statusCode == 500 {
            return attempt == 0 ? 1.5 : nil
        }

        guard [429, 502, 503, 504, 529].contains(response.statusCode) else {
            return nil
        }

        if let header = response.value(forHTTPHeaderField: "Retry-After"),
           let seconds = TimeInterval(header) {
            // A long wait usually means a daily limit. Better to show that than to hang.
            return seconds <= 15 ? max(seconds, 0.5) : nil
        }

        return min(1.5 * pow(2, Double(attempt)), 20)
    }

    /// A 429 that means the account's quota or credit is used up, not that the server is busy
    /// for a moment. Waiting and trying again only delays the message.
    static func isHardLimit(_ body: String, statusCode: Int) -> Bool {
        guard statusCode == 429 else {
            return false
        }

        let error = errorJSON(in: body)?["error"] as? [String: Any]

        if [error?["code"] as? String, error?["type"] as? String].contains("insufficient_quota") {
            return true
        }

        let text = (explanation(in: body) ?? body).lowercased()
        return ["insufficient_quota", "billing", "credit", "per day", "per-day", "daily", "limit: 0", "quota exceeded"]
            .contains { text.contains($0) }
    }

    private static func errorBody(from bytes: URLSession.AsyncBytes) async throws -> String {
        var body = ""

        // Enough for a server that repeats the request in its error, which a shorter read cut
        // off mid-JSON and so lost the reason.
        for try await line in bytes.lines {
            body += line + "\n"

            if body.utf8.count > 64_000 {
                break
            }
        }

        return body
    }

    /// Providers (OpenAI/OpenRouter-compatible) return errors as JSON, most commonly
    /// `{"error": {"message": "...", ...}}`. Surface just that message instead of the raw
    /// body — dumping the full JSON (codes, user IDs, etc.) as the assistant's reply reads
    /// like the app is broken rather than like a clear error.
    static func friendlyErrorMessage(from bodyText: String, statusCode: Int) -> String {
        explanation(in: bodyText) ?? "The request failed (HTTP \(statusCode))."
    }

    /// What the server says went wrong. Nil if it doesn't say.
    static func explanation(in bodyText: String) -> String? {
        if let message = errorJSON(in: bodyText).flatMap(errorMessage), !message.isEmpty {
            return message
        }

        let trimmed = bodyText.trimmingCharacters(in: .whitespacesAndNewlines)

        // JSON that was cut off or has a shape of its own: take the first message in it.
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            let pattern = #""(?:message|msg)"\s*:\s*"((?:[^"\\]|\\.)*)""#

            guard let match = trimmed.range(of: pattern, options: .regularExpression) else {
                return nil
            }

            let matched = String(trimmed[match])

            guard let value = matched.range(of: #":\s*""#, options: .regularExpression) else {
                return nil
            }

            let raw = String(matched[value.upperBound...].dropLast())
            let decoded = (try? JSONSerialization.jsonObject(with: Data("[\"\(raw)\"]".utf8))) as? [String]
            let message = decoded?.first ?? raw
            return message.isEmpty ? nil : message
        }

        // A short plain-text reply, such as a proxy's. A web page isn't worth showing.
        guard !trimmed.isEmpty, !trimmed.hasPrefix("<") else {
            return nil
        }

        return trimmed.count > 300 ? String(trimmed.prefix(300)) + "…" : trimmed
    }

    /// The setting the server says is wrong. Nil if it doesn't say.
    private static func blamedParameter(in bodyText: String) -> String? {
        (errorJSON(in: bodyText)?["error"] as? [String: Any])?["param"] as? String
    }

    private static func errorJSON(in bodyText: String) -> [String: Any]? {
        let object = try? JSONSerialization.jsonObject(with: Data(bodyText.utf8))

        // Gemini puts its errors in a list.
        return object as? [String: Any] ?? (object as? [[String: Any]])?.first
    }

    /// Whether an error sent partway through a reply is the server's own trouble (overloaded,
    /// or a fault upstream), so the same request is worth sending again.
    static func isServerFault(_ json: [String: Any]) -> Bool {
        // The Responses API puts the kind in `code`, and an error event has it at the top.
        let error = json["error"] as? [String: Any] ?? json
        let kinds = [error["type"], error["code"]].compactMap { $0 as? String }

        if kinds.contains(where: [
            "overloaded_error", "api_error", "server_error", "service_unavailable", "internal_server_error",
            "rate_limit_error", "rate_limit_exceeded", "timeout_error"
        ].contains) {
            return true
        }

        let code = (error["code"] as? Int) ?? (error["code"] as? String).flatMap(Int.init)
        return code.map(mayPass(statusCode:)) ?? false
    }

    /// What to throw for an error sent partway through a reply.
    static func streamError(in json: [String: Any], fallback: String) -> LLMEngineError {
        let message = errorMessage(in: json) ?? fallback

        // The server's own trouble is worth another try; a request it can't accept isn't.
        if isServerFault(json) {
            return .serverBusy(message)
        }

        // Some servers only count the tokens once the reply has started.
        return isContextOverflow(message, statusCode: 400) ? .contextOverflow(message) : .apiError(message)
    }

    /// Why a reply ended, when it wasn't because it was done.
    enum StopReason: Equatable {
        case reachedLimit
        case filtered
        case refused
        /// The model wrote a tool call the server couldn't read, or the server gave up.
        case broken

        /// Reads the reason in either format. Nil for an ordinary ending. Gemini adds its own
        /// reason after the usual one, as in "content_filter: RECITATION".
        init?(_ reason: Any?) {
            guard let reason = (reason as? String)?.lowercased() else {
                return nil
            }

            if ["length", "max_tokens", "model_context_window_exceeded"].contains(reason) {
                self = .reachedLimit
            } else if reason.contains("malformed_function_call") || reason == "error" {
                self = .broken
            } else if reason.hasPrefix("content_filter") {
                self = .filtered
            } else if reason == "refusal" {
                self = .refused
            } else {
                return nil
            }
        }

        var error: LLMEngineError {
            switch self {
            case .reachedLimit, .broken:
                return .replyCutOff("The provider stopped responding partway through.")
            case .filtered:
                return .apiError("The provider’s content filter stopped this reply.")
            case .refused:
                return .apiError("The model declined to answer this. Try rephrasing it, or choose another model.")
            }
        }
    }

    /// What a server sent instead of a stream of events, kept short.
    private struct UnexpectedReply {
        private(set) var hasEvents = false
        private var text = ""

        mutating func add(_ line: String) {
            if line.hasPrefix("data:") {
                hasEvents = true
                text = ""
            } else if !hasEvents, text.utf8.count < 8_000,
                      !line.hasPrefix(":"), !line.hasPrefix("event:"), !line.hasPrefix("id:"), !line.hasPrefix("retry:") {
                text += line + "\n"
            }
        }

        /// Throws if the server answered, but not with a reply. A wrong address does that: a
        /// web page, or an error sent as if it had worked.
        func check() throws {
            guard !hasEvents else {
                return
            }

            let hint = "Check the connection’s base URL in Models. Most end in /v1."
            let reason = RemoteAPIEngine.explanation(in: text).map { "The server said: \(NetworkRetry.brief($0))" }
            throw LLMEngineError.apiError("\(reason ?? "The server answered, but not with a reply.") \(hint)")
        }
    }

    static func errorMessage(in json: [String: Any]) -> String? {
        if let error = json["error"] as? [String: Any] {
            // OpenRouter puts the upstream provider's actual reason in the metadata.
            if let metadata = error["metadata"] as? [String: Any],
               let raw = metadata["raw"] as? String, !raw.isEmpty {
                let detail = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any]
                return detail.flatMap { errorMessage(in: $0) } ?? raw
            }

            return error["message"] as? String
        }

        // A list of problems, as Cloudflare's gateway sends.
        if let first = (json["errors"] as? [[String: Any]])?.first, let message = first["message"] as? String {
            return message
        }

        // Servers built with FastAPI list each field that has a problem. Only the name and
        // the explanation are used, because the rest can repeat what was sent.
        if let problems = json["detail"] as? [[String: Any]] {
            let messages = problems.compactMap { problem -> String? in
                guard let message = problem["msg"] as? String else {
                    return nil
                }
                let field = (problem["loc"] as? [Any])?.last.map { "\($0): " } ?? ""
                return field + message
            }

            return messages.isEmpty ? nil : messages.joined(separator: "\n")
        }

        return ["error", "message", "detail"].lazy.compactMap { json[$0] as? String }.first
    }

    /// Reads the JSON from one line of a server-sent event stream.
    private static func eventJSON(from line: String) -> [String: Any]? {
        guard line.hasPrefix("data:") else {
            return nil
        }

        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        return (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any]
    }

    // MARK: - OpenAI-compatible responses

    /// Gemini marks its thinking this way when asked to include it.
    static func isGeminiThought(_ delta: [String: Any]) -> Bool {
        ((delta["extra_content"] as? [String: Any])?["google"] as? [String: Any])?["thought"] as? Bool == true
    }

    private func readOpenAIStream(
        _ bytes: URLSession.AsyncBytes,
        usesPromptedTools: Bool,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) async throws {
        var pendingToolCalls: [Int: PendingToolCall] = [:]
        var progress = ToolCallProgressThrottle()
        var replyFields = OpenAIReplyFields()
        var filter = ToolAwareStreamFilter()
        var hasThought = false
        var unexpected = UnexpectedReply()
        var stopReason: StopReason?

        for try await line in bytes.eventStreamLines {
            try Task.checkCancellation()
            unexpected.add(line)

            guard let json = Self.eventJSON(from: line) else {
                if line.hasPrefix("data:"), line.hasSuffix("[DONE]") {
                    break
                }
                continue
            }

            // Servers can fail partway through, after the response already started as a 200.
            if json["error"] != nil, let message = Self.errorMessage(in: json) {
                throw Self.streamError(in: json, fallback: message)
            }

            // Usage usually comes in its own event with no choices.
            if let usage = json["usage"] as? [String: Any] {
                continuation.yield(.usage(TokenUsage(
                    inputTokens: usage["prompt_tokens"] as? Int,
                    outputTokens: usage["completion_tokens"] as? Int
                )))
            }

            guard let choice = (json["choices"] as? [[String: Any]])?.first else {
                continue
            }

            if let reason = StopReason(choice["finish_reason"]) {
                stopReason = reason

                if reason == .reachedLimit {
                    continuation.yield(.reachedTokenLimit)
                }
            }

            guard let delta = choice["delta"] as? [String: Any] else {
                continue
            }

            replyFields.add(delta)

            // DeepSeek, vLLM, and LM Studio use the first name; OpenRouter and Ollama the second.
            if let reasoning = (delta["reasoning_content"] ?? delta["reasoning"]) as? String,
               !reasoning.isEmpty {
                continuation.yield(.reasoning(reasoning))
            }

            if let content = delta["content"] as? String, !content.isEmpty, Self.isGeminiThought(delta) {
                // Each one is a short summary that starts with a bold heading.
                continuation.yield(.reasoning(hasThought ? "\n\n" + content : content))
                hasThought = true
            } else if let content = delta["content"] as? String, !content.isEmpty {
                let visible = usesPromptedTools ? filter.consume(content) : content

                if !visible.isEmpty {
                    continuation.yield(.token(visible))
                }
            }

            for toolCallDelta in (delta["tool_calls"] as? [[String: Any]]) ?? [] {
                // Some servers leave out the index when they send each call whole. After the last
                // one so far, so two calls never share an index and run together.
                let index = toolCallDelta["index"] as? Int ?? ((pendingToolCalls.keys.max() ?? -1) + 1)
                replyFields.add(extraContent: toolCallDelta["extra_content"], toCallAt: index)

                // Changed in place. Copying the call out and back in copied all of its arguments
                // so far for every fragment.
                pendingToolCalls[index, default: PendingToolCall()].add(toolCallDelta)

                if let pending = pendingToolCalls[index], let name = pending.name,
                   progress.isDue(index, length: pending.arguments.utf8.count) {
                    continuation.yield(.toolCallProgress(index: index, name: name, argumentsJSON: pending.arguments))
                }
            }
        }

        try unexpected.check()

        if usesPromptedTools {
            continuation.finishToolAwareStream(&filter)
        }

        // Thrown only now, because the token counts come after the reason.
        if let stopReason, stopReason != .reachedLimit {
            throw stopReason.error
        }

        var toolCalls: [ToolCallRequest] = []
        var callIDs: [Int: String] = [:]

        for (index, pending) in pendingToolCalls.sorted(by: { $0.key < $1.key }) {
            guard let name = pending.name else {
                continue
            }

            // The last fragments may have been held back.
            if progress.isUnreported(index, length: pending.arguments.utf8.count) {
                continuation.yield(.toolCallProgress(index: index, name: name, argumentsJSON: pending.arguments))
            }

            let id = pending.id ?? UUID().uuidString
            callIDs[index] = id
            toolCalls.append(ToolCallRequest(id: id, name: name, argumentsJSON: pending.arguments))
        }

        if !toolCalls.isEmpty {
            if let reply = replyFields.reply(callIDs: callIDs) {
                continuation.yield(.providerReply(reply))
            }

            continuation.yield(.toolCalls(toolCalls))
        }
    }

    // MARK: - Responses API replies

    private func readResponsesStream(
        _ bytes: URLSession.AsyncBytes,
        usesPromptedTools: Bool,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) async throws {
        var stream = ResponsesStream()
        var filter = ToolAwareStreamFilter()
        var unexpected = UnexpectedReply()

        for try await line in bytes.eventStreamLines {
            try Task.checkCancellation()
            unexpected.add(line)

            guard let json = Self.eventJSON(from: line) else {
                continue
            }

            for event in try stream.read(json) {
                guard usesPromptedTools, case .token(let text) = event else {
                    continuation.yield(event)
                    continue
                }

                let visible = filter.consume(text)

                if !visible.isEmpty {
                    continuation.yield(.token(visible))
                }
            }

            if stream.isFinished {
                break
            }
        }

        try unexpected.check()
        let calls = try stream.finish()

        if usesPromptedTools {
            continuation.finishToolAwareStream(&filter)
        }

        for event in calls {
            continuation.yield(event)
        }
    }

    // MARK: - Anthropic-compatible responses

    /// The token counts in a `usage` object from Anthropic's format. Nil if there isn't one.
    static func anthropicUsage(_ usage: Any?) -> TokenUsage? {
        guard let usage = usage as? [String: Any] else {
            return nil
        }

        let cached = usage["cache_read_input_tokens"] as? Int
        let written = usage["cache_creation_input_tokens"] as? Int

        // `input_tokens` is only what came after the last cache breakpoint. What was read
        // from the cache or written to it is counted separately, but is still in the prompt.
        let input = (usage["input_tokens"] as? Int).map { $0 + (cached ?? 0) + (written ?? 0) }

        return TokenUsage(
            inputTokens: input,
            outputTokens: usage["output_tokens"] as? Int,
            cachedInputTokens: cached,
            cacheWriteTokens: written
        )
    }

    private func readAnthropicStream(
        _ bytes: URLSession.AsyncBytes,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) async throws {
        var blocks: [Int: AnthropicBlock] = [:]
        var progress = ToolCallProgressThrottle()
        var unexpected = UnexpectedReply()
        var stopReason: StopReason?

        func reportProgress(ofBlockAt index: Int, isFinal: Bool) {
            guard let block = blocks[index], let name = block.name else {
                return
            }

            let length = block.accumulated.utf8.count

            guard isFinal ? progress.isUnreported(index, length: length) : progress.isDue(index, length: length) else {
                return
            }

            continuation.yield(.toolCallProgress(index: index, name: name, argumentsJSON: block.accumulated))
        }

        func reportUsage(_ usage: Any?) {
            if let usage = Self.anthropicUsage(usage) {
                continuation.yield(.usage(usage))
            }
        }

        stream: for try await line in bytes.eventStreamLines {
            try Task.checkCancellation()
            unexpected.add(line)

            guard let json = Self.eventJSON(from: line),
                  let type = json["type"] as? String else {
                continue
            }

            switch type {
            case "message_start":
                reportUsage((json["message"] as? [String: Any])?["usage"])

            case "content_block_start":
                guard let index = json["index"] as? Int,
                      let contentBlock = json["content_block"] as? [String: Any],
                      let blockType = contentBlock["type"] as? String else {
                    continue
                }

                var block = AnthropicBlock(type: blockType)

                switch blockType {
                case "tool_use":
                    block.id = contentBlock["id"] as? String ?? UUID().uuidString
                    block.name = contentBlock["name"] as? String
                case "text":
                    block.accumulated = contentBlock["text"] as? String ?? ""
                case "thinking":
                    block.accumulated = contentBlock["thinking"] as? String ?? ""
                    block.signature = contentBlock["signature"] as? String ?? ""
                case "redacted_thinking":
                    block.accumulated = contentBlock["data"] as? String ?? ""
                default:
                    break
                }

                blocks[index] = block

            case "content_block_delta":
                guard let index = json["index"] as? Int, let delta = json["delta"] as? [String: Any] else {
                    continue
                }

                if let text = delta["text"] as? String {
                    blocks[index]?.accumulated += text
                    continuation.yield(.token(text))
                } else if let thinking = delta["thinking"] as? String {
                    blocks[index]?.accumulated += thinking
                    // Anthropic's models send empty thinking when it's hidden.
                    if !thinking.isEmpty {
                        continuation.yield(.reasoning(thinking))
                    }
                } else if let signature = delta["signature"] as? String {
                    blocks[index]?.signature += signature
                } else if let partialJSON = delta["partial_json"] as? String {
                    blocks[index]?.accumulated += partialJSON
                    reportProgress(ofBlockAt: index, isFinal: false)
                }

            case "content_block_stop":
                // The last fragments may have been held back.
                if let index = json["index"] as? Int {
                    reportProgress(ofBlockAt: index, isFinal: true)
                }

            case "message_delta":
                reportUsage(json["usage"])

                if let reason = StopReason((json["delta"] as? [String: Any])?["stop_reason"]) {
                    stopReason = reason

                    if reason == .reachedLimit {
                        continuation.yield(.reachedTokenLimit)
                    }
                }

            case "error":
                throw Self.streamError(in: json, fallback: "The provider stopped responding partway through.")

            case "message_stop":
                break stream

            default:
                continue
            }
        }

        try unexpected.check()

        if let stopReason, stopReason != .reachedLimit {
            throw stopReason.error
        }

        let orderedBlocks = blocks.sorted { $0.key < $1.key }.map(\.value)
        let toolCalls = orderedBlocks
            .compactMap { block -> ToolCallRequest? in
                guard block.type == "tool_use", let name = block.name else {
                    return nil
                }

                return ToolCallRequest(
                    id: block.id ?? UUID().uuidString,
                    name: name,
                    argumentsJSON: block.accumulated
                )
            }

        if !toolCalls.isEmpty {
            if let reply = AnthropicBlock.reply(from: orderedBlocks) {
                continuation.yield(.providerReply(reply))
            }

            continuation.yield(.toolCalls(toolCalls))
        }
    }
}

// MARK: - Building requests

/// Everything needed to build the HTTP request, so it can be rebuilt with different
/// adjustments when a server rejects the first try.
nonisolated struct RemoteChatRequest: Sendable {
    let config: APIProviderConfig
    let apiKey: String
    let messages: [LLMMessage]
    let options: LLMGenerationOptions
    let toolAccess: AgentToolAccess
    /// The connection's format, unless the model needs the Responses API.
    var format: APIProviderFormat
    /// The longest reply to allow, including any thinking.
    var replyTokens: Int
    /// Nil leaves it up to the model.
    var effort: ReasoningEffort?
    /// Lets an Anthropic model decide how much to think. Some models only think if this is on.
    var usesAdaptiveThinking = false
    /// Whether to send back the model's thinking from this turn.
    var returnsThinking = true

    init(
        config: APIProviderConfig,
        apiKey: String,
        messages: [LLMMessage],
        options: LLMGenerationOptions,
        toolAccess: AgentToolAccess
    ) {
        self.config = config
        self.apiKey = apiKey
        self.messages = messages
        self.options = options
        self.toolAccess = toolAccess
        self.format = config.format
        self.replyTokens = options.maxTokens
    }

    /// Gemini's levels top out at high.
    static func geminiThinkingLevel(_ effort: ReasoningEffort) -> String {
        switch effort {
        case .low: return "low"
        case .medium: return "medium"
        case .high, .xhigh, .max: return "high"
        }
    }

    /// Whether this request offers any tool: the project's, drawing pictures, or the web.
    var offersTools: Bool {
        toolAccess.allowsTools || options.canGenerateImages || options.canBrowseWeb || !options.externalTools.isEmpty
    }

    var hasThinkingToReturn: Bool {
        returnsThinking && messages.contains { $0.providerReply != nil }
    }

    /// Images the user attached. Pictures that were drawn stay in the chat but aren't sent.
    var hasImages: Bool {
        messages.contains { message in
            message.role == .user && message.attachments?.contains { $0.kind == .image } ?? false
        }
    }

    func urlRequest(adjustments: Set<RequestAdjustment>) throws -> URLRequest {
        guard let url = URL(string: "\(config.normalizedBaseURL)/\(format.endpoint)") else {
            throw LLMEngineError.invalidEndpoint(config.baseURL)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        // Local servers can take minutes to load a model and read a long prompt before they
        // send anything. The default limit of 60 seconds would cut them off.
        request.timeoutInterval = 600
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        switch format {
        case .openAICompatible, .openAIResponses:
            if apiKey.isEmpty {
                // Servers on this Mac usually don't use keys.
            } else if config.usesGoogleAPIKey {
                request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
            } else {
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }

            // Google ends a request that runs past its deadline, which a long think can reach.
            // This asks for 10 minutes, as Google's own SDK does.
            if config.isGoogleGemini {
                request.setValue("\(Int(request.timeoutInterval))", forHTTPHeaderField: "X-Server-Timeout")
            }

            // Optional OpenRouter-specific headers (appear on leaderboards)
            if config.isOpenRouter {
                request.setValue("https://mayu.app", forHTTPHeaderField: "HTTP-Referer")
                request.setValue("Mayu Echo", forHTTPHeaderField: "X-Title")
            }

        case .anthropicCompatible:
            if !apiKey.isEmpty {
                request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            }
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        }

        // Always in the same order, so requests that start the same can use the provider's
        // cache, and don't look as if the history changed.
        request.httpBody = try JSONSerialization.data(
            withJSONObject: payload(adjustments: adjustments),
            options: .sortedKeys
        )
        return request
    }

    func payload(adjustments: Set<RequestAdjustment>) -> [String: Any] {
        let usesPromptedTools = offersTools && adjustments.contains(.promptedTools)
        var prepared = adjustments.contains(.omitImages)
            ? ConversationHistory.replacingImages(in: messages)
            : messages

        if usesPromptedTools {
            prepared = LocalToolProtocol.prepare(prepared, access: toolAccess, images: options.canGenerateImages, web: options.canBrowseWeb, agents: options.canRunAgents, external: options.externalTools)
        }

        let sendsSchemas = offersTools && !usesPromptedTools

        switch format {
        case .openAICompatible:
            return openAIPayload(prepared, offersTools: sendsSchemas, adjustments: adjustments)
        case .openAIResponses:
            return responsesPayload(prepared, offersTools: sendsSchemas, adjustments: adjustments)
        case .anthropicCompatible:
            return anthropicPayload(prepared, offersTools: sendsSchemas, adjustments: adjustments)
        }
    }

    // MARK: OpenAI format

    private func openAIPayload(
        _ messages: [LLMMessage],
        offersTools: Bool,
        adjustments: Set<RequestAdjustment>
    ) -> [String: Any] {
        var payload: [String: Any] = [
            "model": config.modelID,
            "stream": true,
            "messages": messages.map {
                openAIMessage($0, includesReasoning: adjustments.contains(.includeReasoning))
            }
        ]

        payload[adjustments.contains(.useMaxCompletionTokens) ? "max_completion_tokens" : "max_tokens"] = replyTokens

        if config.isGoogleGemini, !adjustments.contains(.plainGeminiThinking) {
            // Streams Gemini's thinking as it goes. Otherwise nothing arrives until it's done,
            // which can take minutes, and a connection that quiet can be closed on the way.
            var thinking: [String: Any] = ["include_thoughts": true]
            thinking["thinking_level"] = effort.map(Self.geminiThinkingLevel)
            payload["extra_body"] = ["google": ["thinking_config": thinking]]
        } else if let effort {
            if config.isOpenRouter {
                payload["reasoning"] = ["effort": effort.rawValue]
            } else {
                payload["reasoning_effort"] = effort.rawValue
            }
        }

        if !adjustments.contains(.dropTemperature) {
            payload["temperature"] = options.temperature
        }

        if !adjustments.contains(.dropTopP) {
            payload["top_p"] = options.topP
        }

        // Asks for token counts at the end of the stream.
        if !adjustments.contains(.dropStreamOptions) {
            payload["stream_options"] = ["include_usage": true]
        }

        if offersTools {
            payload["tools"] = ProjectAgentTools.toolSchemas(for: toolAccess, images: options.canGenerateImages, web: options.canBrowseWeb, agents: options.canRunAgents, external: options.externalTools)
        }

        return payload
    }

    /// Maps a message to OpenAI's chat-completions JSON shape, including the
    /// `tool_calls` array on assistant messages and `tool_call_id` on tool results —
    /// both required for the model to correctly follow a multi-turn tool-use exchange.
    private func openAIMessage(_ message: LLMMessage, includesReasoning: Bool) -> [String: Any] {
        switch message.role {
        case .system:
            return ["role": "system", "content": message.content]

        case .tool:
            return [
                "role": "tool",
                "content": message.content,
                "tool_call_id": message.toolCallID ?? ""
            ]

        case .assistant:
            let providerReply = returnsThinking ? message.providerReply : nil
            var json: [String: Any] = ["role": "assistant", "content": message.content]

            if includesReasoning {
                json["reasoning_content"] = message.reasoning ?? ""
            }

            json.merge(providerReply?.openAIMessageFields ?? [:]) { _, original in original }

            if let toolCalls = message.toolCalls, !toolCalls.isEmpty {
                var callsJSON = toolCalls.map { call -> [String: Any] in
                    var callJSON: [String: Any] = [
                        "id": call.id,
                        "type": "function",
                        "function": ["name": call.name, "arguments": call.argumentsJSON]
                    ]
                    callJSON["extra_content"] = providerReply?.extraContent(forToolCall: call.id)
                    return callJSON
                }

                // Gemini turns down a step whose calls have no signature, and only its first
                // call gets one. A call can lack it if another model made it, or if it was
                // left out to make a request fit or work, so Google's placeholder stands in.
                if config.isGoogleGemini, !callsJSON.contains(where: { $0["extra_content"] != nil }) {
                    callsJSON[0]["extra_content"] = GoogleAI.placeholderSignature
                }

                json["tool_calls"] = callsJSON
            }

            return json

        case .user:
            let images = message.attachments?.filter { $0.kind == .image } ?? []

            // Plain text stays a plain string, because some servers only accept that.
            guard !images.isEmpty else {
                return ["role": "user", "content": message.content]
            }

            var parts: [[String: Any]] = images.map { image in
                [
                    "type": "image_url",
                    "image_url": ["url": "data:\(image.mimeType);base64,\(image.base64)"]
                ]
            }

            if !message.content.isEmpty {
                parts.append(["type": "text", "text": message.content])
            }

            return ["role": "user", "content": parts]
        }
    }

    // MARK: Anthropic format

    private func anthropicPayload(
        _ messages: [LLMMessage],
        offersTools: Bool,
        adjustments: Set<RequestAdjustment>
    ) -> [String: Any] {
        // Each step of an agent's turn sends everything again. Marking where the tools, the
        // system prompt and the conversation end lets the provider read them from its cache,
        // at a fraction of the price, instead of processing them again.
        let cachesPrompt = !adjustments.contains(.omitPromptCaching)

        var payload: [String: Any] = [
            "model": config.modelID,
            "stream": true,
            "max_tokens": replyTokens,
            "messages": anthropicMessages(from: messages.filter { $0.role != .system }, cachesPrompt: cachesPrompt)
        ]

        if let effort {
            payload["output_config"] = ["effort": effort.rawValue]
        }

        if usesAdaptiveThinking {
            // Without a summary, there'd be a long wait with nothing to see. It costs nothing.
            payload["thinking"] = ["type": "adaptive", "display": "summarized"]
        }

        // Only temperature: newer Anthropic models reject requests that also set top_p. It
        // can't be changed while the model is thinking.
        if !adjustments.contains(.dropTemperature), !usesAdaptiveThinking {
            payload["temperature"] = options.temperature
        }

        // Anthropic takes one system prompt, so combine them instead of dropping the rest.
        let systemText = messages
            .filter { $0.role == .system }
            .map(\.content)
            .joined(separator: "\n\n")

        if !systemText.isEmpty {
            // Only a block can be marked. It's one block, so the prompt reads as it would
            // from a string.
            if cachesPrompt {
                let block: [String: Any] = ["type": "text", "text": systemText, "cache_control": Self.cacheBreakpoint]
                payload["system"] = [block]
            } else {
                payload["system"] = systemText
            }
        }

        if offersTools {
            var tools = ProjectAgentTools.anthropicToolSchemas(for: toolAccess, images: options.canGenerateImages, web: options.canBrowseWeb, agents: options.canRunAgents, external: options.externalTools)

            // The tools come first and change least, so they're still read from the cache
            // when the system prompt has changed, as it can between turns.
            if cachesPrompt, !tools.isEmpty {
                tools[tools.count - 1]["cache_control"] = Self.cacheBreakpoint
            }

            payload["tools"] = tools
        }

        return payload
    }

    // MARK: Anthropic prompt caching

    /// Marks the end of what a provider should keep in its cache. The provider keeps it for 5
    /// minutes from when it was last read, which the steps of a turn stay well within.
    /// Keeping it for an hour costs twice as much to write.
    private static let cacheBreakpoint = ["type": "ephemeral"]

    /// Marks the two places in the conversation that a request can be read from the cache up
    /// to. With the tools and the system prompt, that's all 4 marks a request may have.
    private static func addCacheBreakpoints(to messages: inout [(role: String, content: [[String: Any]])]) {
        func mark(_ index: Int) {
            // Thinking can be in the cache, but can't be where a mark goes.
            let block = messages[index].content.lastIndex { block in
                !["thinking", "redacted_thinking"].contains(block["type"] as? String)
            }

            if let block {
                messages[index].content[block]["cache_control"] = cacheBreakpoint
            }
        }

        guard let last = messages.indices.last else {
            return
        }

        // The whole conversation so far, which the next step starts with.
        mark(last)

        // Where the request before this one ended, which is where the cache was last written.
        // The provider only looks back 20 blocks from a mark to find that, which one step
        // with many tool calls can pass. Then all of the conversation would be written again.
        if let reply = messages.lastIndex(where: { $0.role == "assistant" }), reply > 0, reply < last {
            mark(reply - 1)
        }
    }

    /// Anthropic's Messages API requires strict user/assistant alternation starting with
    /// "user", and structured content blocks (not plain strings) once tool use is involved.
    private func anthropicMessages(from messages: [LLMMessage], cachesPrompt: Bool) -> [[String: Any]] {
        var result: [(role: String, content: [[String: Any]])] = []

        func append(role: String, block: [String: Any]) {
            if let last = result.last, last.role == role {
                result[result.count - 1].content.append(block)
            } else {
                result.append((role, [block]))
            }
        }

        // The API rejects empty text blocks.
        func appendText(_ text: String, role: String) {
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                append(role: role, block: ["type": "text", "text": text])
            }
        }

        let returnedBlocks = repliesToReturn(in: messages, parts: \.anthropicBlocks)

        for message in messages {
            if let blocks = returnedBlocks[message.id] {
                blocks.forEach { append(role: "assistant", block: $0) }
                continue
            }

            switch message.role {
            case .system:
                continue

            case .user:
                for image in message.attachments ?? [] where image.kind == .image {
                    append(role: "user", block: [
                        "type": "image",
                        "source": [
                            "type": "base64",
                            "media_type": image.mimeType,
                            "data": image.base64
                        ]
                    ])
                }

                appendText(message.content, role: "user")

            case .assistant:
                appendText(message.content, role: "assistant")

                for call in message.toolCalls ?? [] {
                    let input = (try? JSONSerialization.jsonObject(
                        with: Data(call.argumentsJSON.utf8)
                    )) as? [String: Any] ?? [:]

                    append(role: "assistant", block: [
                        "type": "tool_use",
                        "id": call.id,
                        "name": call.name,
                        "input": input
                    ])
                }

            case .tool:
                append(role: "user", block: [
                    "type": "tool_result",
                    "tool_use_id": message.toolCallID ?? "",
                    "content": message.content
                ])
            }
        }

        if let first = result.first, first.role != "user" {
            result.insert(("user", [["type": "text", "text": "(continued)"]]), at: 0)
        }

        if cachesPrompt {
            Self.addCacheBreakpoints(to: &result)
        }

        return result.map { ["role": $0.role, "content": $0.content] }
    }

    /// The model's replies from this turn, to send back exactly as they arrived.
    ///
    /// Models need their thinking back with the results of the tools they called. It can be
    /// left out of earlier turns. Anthropic doesn't allow it to be left out from between two
    /// replies that include theirs, and OpenAI may ignore what comes after the gap. So it's
    /// either every reply in this turn or none.
    ///
    /// - Parameter parts: Gets the parts of a reply, or nil if it's in another format.
    func repliesToReturn(
        in messages: [LLMMessage],
        parts: (ProviderReply) -> [[String: Any]]?
    ) -> [LLMMessage.ID: [[String: Any]]] {
        let turnStart = messages.lastIndex { $0.role == .user }.map { $0 + 1 } ?? messages.startIndex
        let replies = messages[turnStart...].filter { $0.role == .assistant }
        let returned = replies.compactMap { reply in
            reply.providerReply.flatMap(parts).map { (reply.id, $0) }
        }

        guard returnsThinking, returned.count == replies.count else {
            return [:]
        }

        return Dictionary(returned) { first, _ in first }
    }
}

nonisolated struct PendingToolCall: Sendable {
    var id: String?
    var name: String?
    var arguments = ""

    /// Adds one streamed fragment of an OpenAI-style tool call.
    mutating func add(_ delta: [String: Any]) {
        // An empty ID can't link a call to its result, so treat it as missing.
        if let id = delta["id"] as? String, !id.isEmpty {
            self.id = id
        }

        if let function = delta["function"] as? [String: Any] {
            if let name = function["name"] as? String {
                self.name = (self.name ?? "") + name
            }

            if let argumentsFragment = function["arguments"] as? String {
                arguments += argumentsFragment
            }
        }
    }
}

/// Limits how often a tool call's growing arguments are reported. Each report carries all of
/// them so far, which the chat parses again for its preview, and while a report holds on to
/// the string, the next fragment has to copy it. Reporting every fragment was quadratic.
nonisolated struct ToolCallProgressThrottle {
    private static let interval: Duration = .milliseconds(100)
    private static let byteStep = 4_096

    private var reported: [Int: (time: ContinuousClock.Instant, length: Int)] = [:]

    /// Whether the call at `index` is due a report, now that its arguments are this long. Its
    /// first report is never held back, so the chat can show which tool is starting.
    mutating func isDue(_ index: Int, length: Int) -> Bool {
        let now = ContinuousClock.now

        if let last = reported[index],
           last.time.duration(to: now) < Self.interval,
           length - last.length < Self.byteStep {
            return false
        }

        reported[index] = (now, length)
        return true
    }

    /// Whether the call's arguments have grown since its last report. For the final report.
    mutating func isUnreported(_ index: Int, length: Int) -> Bool {
        guard reported[index]?.length != length else {
            return false
        }

        reported[index] = (ContinuousClock.now, length)
        return true
    }
}

/// What servers have turned out to accept, and what providers say about their models.
private actor RemoteServerKnowledge {
    /// Keyed by format, server, and model.
    private var limits: [String: ServerLimits] = [:]
    /// Nil info if the provider doesn't say. Nil expiry if it won't change.
    private var info: [String: (info: APIModelInfo?, expiry: Date?)] = [:]

    func limits(for key: String) -> ServerLimits? {
        limits[key]
    }

    func setLimits(_ newLimits: ServerLimits, for key: String) {
        limits[key] = newLimits
    }

    /// Nil if it's not known (or no longer), so it should be asked for.
    func info(for key: String) -> APIModelInfo?? {
        guard let entry = info[key], entry.expiry.map({ $0 > Date() }) ?? true else {
            return nil
        }

        return .some(entry.info)
    }

    func setInfo(_ newInfo: APIModelInfo?, for key: String, lasting lifetime: TimeInterval? = nil) {
        info[key] = (newInfo, lifetime.map { Date().addingTimeInterval($0) })
    }
}

private nonisolated struct AnthropicBlock: Sendable {
    var type: String
    var id: String?
    var name: String?
    var signature = ""
    /// The text, thinking, or tool arguments.
    var accumulated = ""

    /// Nil if the reply can't be sent back as it was. For example, if it was cut off partway
    /// through a tool call.
    static func reply(from blocks: [AnthropicBlock]) -> ProviderReply? {
        var content: [[String: Any]] = []

        for block in blocks {
            // Anthropic's models can send empty text, but don't accept it back.
            if block.type == "text", block.accumulated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                continue
            }

            guard let json = block.json else {
                return nil
            }

            content.append(json)
        }

        return ProviderReply.encode(content).map(ProviderReply.anthropicBlocks)
    }

    private var json: [String: Any]? {
        switch type {
        case "text":
            return ["type": type, "text": accumulated]

        case "thinking":
            var json = ["type": type, "thinking": accumulated]
            // Other companies' servers may not use signatures.
            json["signature"] = signature.isEmpty ? nil : signature
            return json

        case "redacted_thinking":
            return ["type": type, "data": accumulated]

        case "tool_use":
            // With no arguments, nothing is sent.
            let arguments = accumulated.isEmpty ? "{}" : accumulated

            guard let id, let name,
                  let input = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any] else {
                return nil
            }

            return ["type": type, "id": id, "name": name, "input": input]

        default:
            return nil
        }
    }
}
