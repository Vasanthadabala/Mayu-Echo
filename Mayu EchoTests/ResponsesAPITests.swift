import Foundation
import Testing
@testable import Mayu_Echo

/// What OpenAI really sends, unless noted.
enum ResponsesErrors {
    /// Sent even if the request doesn't set `reasoning_effort`, as these models think by default.
    static let toolsNeedResponses = "Function tools with reasoning_effort are not supported for gpt-6.1-sol in /v1/chat/completions. To use function tools, use /v1/responses or set reasoning_effort to 'none'."
    static let unsupportedEffort = "Unsupported value: 'max' is not supported with the 'gpt-5.2-2025-12-11' model. Supported values are: 'low', 'medium', 'high', and 'xhigh'."
    static let unverifiedThinking = "The encrypted content gAAA...= could not be verified. Reason: Encrypted content could not be decrypted or parsed."
    static let missingThinking = "Item with id 'rs_1' not found. Items are not persisted when `store` is set to false. Try again with `store` set to true, or remove this item from your input."
}

private func makeRequest(
    _ format: APIProviderFormat = .openAIResponses,
    url: String = "https://example.com/v1",
    level: LLMGenerationOptions.Intelligence = .extraHigh,
    access: AgentToolAccess = .full,
    messages: [LLMMessage] = [LLMMessage(role: .user, content: "Hi")]
) -> RemoteChatRequest {
    var options = LLMGenerationOptions()
    options.applyIntelligencePreset(level)

    return RemoteChatRequest(
        config: APIProviderConfig(name: "", baseURL: url, format: format, modelID: "m"),
        apiKey: "KEY", messages: messages, options: options, toolAccess: access
    )
}

/// Compares JSON by value, whatever order its keys are in.
private func isSame(_ left: Any?, _ right: Any?) -> Bool {
    guard let left, let right else {
        return false
    }
    return (left as AnyObject).isEqual(right)
}

// MARK: - Requests

struct ResponsesRequestTests {
    private let call = ToolCallRequest(id: "call_1", name: "read_file", argumentsJSON: #"{"path":"a"}"#)

    private func payload(
        _ request: RemoteChatRequest, _ adjustments: Set<RequestAdjustment> = []
    ) -> [String: Any] {
        RequestRecovery(request, info: nil, limits: ServerLimits()).request.payload(adjustments: adjustments)
    }

    @Test func usesItsOwnFieldNames() throws {
        let sent = payload(makeRequest())

        #expect(sent["model"] as? String == "m")
        #expect(sent["stream"] as? Bool == true)
        #expect(sent["store"] as? Bool == false, "OpenAI must not keep the user's chats")
        #expect((sent["max_output_tokens"] as? Int ?? 0) > 25_000)
        #expect(sent["reasoning"] as? [String: String] == ["effort": "max", "summary": "auto"])
        #expect(sent["include"] as? [String] == ["reasoning.encrypted_content"])
        #expect(sent["temperature"] != nil && sent["top_p"] != nil)

        for key in ["messages", "max_tokens", "max_completion_tokens", "reasoning_effort", "stream_options", "previous_response_id"] {
            #expect(sent[key] == nil, "\(key) is for Chat Completions, or needs replies to be stored")
        }

        let urlRequest = try makeRequest().urlRequest(adjustments: [])
        #expect(urlRequest.url?.absoluteString == "https://example.com/v1/responses")
        #expect(urlRequest.value(forHTTPHeaderField: "Authorization") == "Bearer KEY")
        #expect(urlRequest.value(forHTTPHeaderField: "x-api-key") == nil)
    }

    @Test func describesToolsWithoutStrictMode() throws {
        let tools = try #require(payload(makeRequest())["tools"] as? [[String: Any]])
        let chatTools = ProjectAgentTools.toolSchemas(for: .full).compactMap { $0["function"] as? [String: Any] }
        #expect(!tools.isEmpty && tools.count == chatTools.count)

        for (tool, chatTool) in zip(tools, chatTools) {
            #expect(tool["type"] as? String == "function")
            #expect(tool["function"] == nil)
            #expect(tool["strict"] as? Bool == false, "By default, optional arguments could become required")
            #expect(isSame(tool["name"], chatTool["name"]))
            #expect(isSame(tool["description"], chatTool["description"]))
            #expect(isSame(tool["parameters"], chatTool["parameters"]))
        }

        #expect(payload(makeRequest(access: .none))["tools"] == nil)
    }

    @Test func convertsTheConversation() throws {
        let image = MessageAttachment(kind: .image, name: "a.png", mimeType: "image/png", data: Data("img".utf8))
        let input = payload(makeRequest(messages: [
            LLMMessage(role: .system, content: "Rules"),
            LLMMessage(role: .user, content: "Look", attachments: [image]),
            LLMMessage(role: .assistant, content: "Reading.", toolCalls: [call]),
            LLMMessage(role: .tool, content: "CONTENT", toolCallID: "call_1"),
            LLMMessage(role: .assistant, content: "\n", toolCalls: [call]),
            LLMMessage(role: .tool, content: "", toolCallID: "call_1"),
            LLMMessage(role: .assistant, content: "Done."),
            LLMMessage(role: .user, content: "Thanks")
        ]))["input"]

        let functionCall = ["type": "function_call", "call_id": "call_1", "name": "read_file", "arguments": #"{"path":"a"}"#]
        let expected: [[String: Any]] = [
            ["role": "system", "content": "Rules"],
            ["role": "user", "content": [
                ["type": "input_image", "image_url": "data:image/png;base64,aW1n", "detail": "auto"],
                ["type": "input_text", "text": "Look"]
            ]],
            ["role": "assistant", "content": "Reading."],
            functionCall,
            ["type": "function_call_output", "call_id": "call_1", "output": "CONTENT"],
            functionCall,
            ["type": "function_call_output", "call_id": "call_1", "output": ""],
            ["role": "assistant", "content": "Done."],
            ["role": "user", "content": "Thanks"]
        ]
        #expect(isSame(input, expected), "\(ScriptedProvider.json(input ?? ""))")
    }

    @Test func adjustmentsChangeTheRequest() {
        let image = MessageAttachment(kind: .image, name: "a.png", mimeType: "image/png", data: Data("img".utf8))
        let request = makeRequest(messages: [LLMMessage(role: .user, content: "Look", attachments: [image])])
        let sent = payload(request, [
            .dropTemperature, .dropTopP, .omitThinkingSummary, .omitEncryptedThinking, .omitImages, .promptedTools
        ])

        for key in ["temperature", "top_p", "include", "tools"] {
            #expect(sent[key] == nil, "\(key) should be gone")
        }
        #expect(sent["reasoning"] as? [String: String] == ["effort": "max"])

        let input = sent["input"] as? [[String: Any]]
        #expect((input?.first?["content"] as? String)?.contains("# Calling tools") == true)
        #expect((input?.last?["content"] as? String)?.contains("can't view images") == true)
    }

    @Test func leavesOutThinkingForModelsThatDoNotThink() {
        let recovery = RequestRecovery(makeRequest(), info: nil, limits: ServerLimits(efforts: []))
        let sent = recovery.request.payload(adjustments: [])
        #expect(sent["reasoning"] == nil && sent["include"] == nil)
        #expect(sent["store"] as? Bool == false)
    }

    @Test func existingConnectionsKeepTheirFormat() throws {
        #expect(APIProviderFormat(rawValue: "OpenAI-compatible") == .openAICompatible)
        #expect(APIProviderFormat(rawValue: "Anthropic-compatible") == .anthropicCompatible)
        #expect(try makeRequest(.openAICompatible).urlRequest(adjustments: []).url?.path == "/v1/chat/completions")
        #expect(try makeRequest(.anthropicCompatible).urlRequest(adjustments: []).url?.path == "/v1/messages")

        let config = APIProviderConfig(name: "n", baseURL: "u", format: .openAIResponses, modelID: "m")
        #expect(try JSONDecoder().decode(APIProviderConfig.self, from: JSONEncoder().encode(config)) == config)
    }
}

// MARK: - Sending thinking back

struct ResponsesReplyTests {
    private let call = ToolCallRequest(id: "c", name: "read_file", argumentsJSON: "{}")

    private func items(_ id: String) -> [[String: Any]] {
        [
            ["type": "reasoning", "id": "rs_\(id)", "summary": [], "content": NSNull(), "encrypted_content": "secret-\(id)"],
            ["type": "message", "id": "msg_\(id)", "role": "assistant", "status": "completed", "phase": "commentary",
             "content": [["type": "output_text", "text": "Reading.", "annotations": []]]],
            ["type": "reasoning", "id": "rs2_\(id)", "summary": [["type": "summary_text", "text": "More"]], "encrypted_content": "more-\(id)"],
            ["type": "function_call", "id": "fc_\(id)", "call_id": "c", "name": "read_file", "arguments": "{}", "status": "completed"]
        ]
    }

    private func reply(_ id: String, returned: Bool = true) -> [LLMMessage] {
        var message = LLMMessage(role: .assistant, content: "plain \(id)", toolCalls: [call])
        message.providerReply = returned ? ProviderReply.encode(items(id)).map(ProviderReply.responseItems) : nil
        return [message, LLMMessage(role: .tool, content: "result", toolCallID: "c")]
    }

    private let user = LLMMessage(role: .user, content: "Go")

    private func input(_ messages: [LLMMessage], returnsThinking: Bool = true) -> [[String: Any]] {
        var request = makeRequest(messages: messages)
        request.returnsThinking = returnsThinking
        return request.payload(adjustments: [])["input"] as? [[String: Any]] ?? []
    }

    @Test func sendsEveryPartBackUnchangedAndInOrder() {
        let output: [String: Any] = ["type": "function_call_output", "call_id": "c", "output": "result"]
        let expected = [["role": "user", "content": "Go"]] + items("1") + [output] + items("2") + [output]
        let sent = input([user] + reply("1") + reply("2"))
        #expect(isSame(sent, expected), "\(ScriptedProvider.json(sent))")
    }

    @Test func sendsAllOfThisTurnsThinkingOrNone() {
        func sent(_ messages: [LLMMessage], returnsThinking: Bool = true) -> String {
            ScriptedProvider.json(input(messages, returnsThinking: returnsThinking))
        }

        let gap = sent([user] + reply("1") + reply("2", returned: false) + reply("3"))
        #expect(!gap.contains("secret") && gap.contains("plain 1") && gap.contains("plain 3"))

        let earlierTurn = sent([user] + reply("1") + [user] + reply("2"))
        #expect(!earlierTurn.contains("secret-1") && earlierTurn.contains("plain 1") && earlierTurn.contains("secret-2"))

        // A call that's sent without its thinking can't keep its ID. OpenAI would look for both.
        let without = sent([user] + reply("1"), returnsThinking: false)
        #expect(!without.contains("secret") && !without.contains("fc_1") && without.contains("function_call_output"))

        let shortened = ConversationHistory.fitted([user] + reply("1") + reply("2"), tokenBudget: 1)
        #expect(shortened.allSatisfy { $0.providerReply == nil })
    }

    @Test func eachFormatIgnoresTheOthers() {
        let messages = [user] + reply("1")

        for format in [APIProviderFormat.openAICompatible, .anthropicCompatible] {
            let sent = ScriptedProvider.json(makeRequest(format, messages: messages).payload(adjustments: []))
            #expect(sent.contains("plain 1") && !sent.contains("secret"))
        }

        var claude = messages
        claude[1].providerReply = ProviderReply.encode([["type": "thinking", "thinking": "hm"]]).map(ProviderReply.anthropicBlocks)
        let sent = ScriptedProvider.json(input(claude))
        #expect(sent.contains("plain 1") && !sent.contains("hm"))
    }

    @Test func countsTowardTheContextOnce() throws {
        let message = reply("1")[0]
        let data = try #require(ProviderReply.encode(items("1")))
        #expect(ConversationHistory.estimatedTokens(in: message) == data.count / 4)
    }
}

// MARK: - Replies

struct ResponsesStreamTests {
    private func read(_ events: [[String: Any]], into stream: inout ResponsesStream) throws -> [LLMStreamEvent] {
        try events.flatMap { try stream.read($0) }
    }

    private func readAll(_ events: [[String: Any]]) throws -> [LLMStreamEvent] {
        var stream = ResponsesStream()
        return try read(events, into: &stream) + stream.finish()
    }

    private func end(
        _ type: String = "response.completed", _ response: [String: Any] = [:]
    ) -> [String: Any] {
        ["type": type, "response": response, "sequence_number": 99]
    }

    private func text(_ delta: String, output: Int = 0, type: String = "response.output_text.delta") -> [String: Any] {
        ["type": type, "item_id": "msg", "output_index": output, "content_index": 0, "delta": delta]
    }

    private func functionCall(_ id: String, arguments: String, status: String = "completed") -> [String: Any] {
        ["type": "function_call", "id": "fc_\(id)", "call_id": "call_\(id)", "name": "read_file", "arguments": arguments, "status": status]
    }

    private func errorMessage(_ events: [[String: Any]]) -> String? {
        do {
            _ = try readAll(events)
            return nil
        } catch {
            return (error as? LLMEngineError)?.errorDescription
        }
    }

    @Test func readsTextAndUsage() throws {
        let events = try readAll([
            ["type": "response.created", "response": ["status": "in_progress", "error": NSNull(), "usage": NSNull()]],
            ["type": "response.output_item.added", "output_index": 0, "item": ["type": "message", "id": "msg"]],
            text("Hel"), text(""), text("lo"),
            ["type": "response.output_text.done", "output_index": 0, "content_index": 0, "text": "Hello"],
            ["type": "response.something_new", "delta": "Ignored"],
            end("response.completed", ["usage": [
                "input_tokens": 75, "input_tokens_details": ["cached_tokens": 10],
                "output_tokens": 1186, "output_tokens_details": ["reasoning_tokens": 1024], "total_tokens": 1261
            ]])
        ])
        #expect(events == [.token("Hel"), .token("lo"), .usage(TokenUsage(inputTokens: 75, outputTokens: 1186))])
    }

    @Test func separatesBlocksOfTextAndThinking() throws {
        func thinking(_ delta: String, output: Int = 0, summary: Int) -> [String: Any] {
            ["type": "response.reasoning_summary_text.delta", "output_index": output, "summary_index": summary, "delta": delta]
        }

        let events = try readAll([
            thinking("First", summary: 0), thinking(" part", summary: 0), thinking("Second", summary: 1),
            text("Let me check.", output: 1),
            thinking("Third", output: 2, summary: 0),
            text("It works", output: 3), text(".", output: 3),
            end()
        ])
        #expect(events == [
            .reasoning("First"), .reasoning(" part"), .reasoning("\n\nSecond"),
            .token("Let me check."),
            .reasoning("\n\nThird"),
            .token("\n\nIt works"), .token(".")
        ])
    }

    @Test func showsRefusalsAndOpenModelsThinking() throws {
        let events = try readAll([
            text("Hmm", type: "response.reasoning_text.delta"),
            text("I can’t help with that.", output: 1, type: "response.refusal.delta"),
            end()
        ])
        #expect(events == [.reasoning("Hmm"), .token("I can’t help with that.")])
    }

    @Test func readsToolCallsInOrderAndKeepsEveryPart() throws {
        let thinking: [String: Any] = ["type": "reasoning", "id": "rs_1", "summary": [], "encrypted_content": "FINAL"]
        let first = functionCall("a", arguments: #"{"path":"a"}"#)
        let second = functionCall("b", arguments: #"{"path":"b"}"#)

        func arguments(_ delta: String, _ output: Int) -> [String: Any] {
            ["type": "response.function_call_arguments.delta", "output_index": output, "delta": delta]
        }

        let events = try readAll([
            // This isn't complete until it's done.
            ["type": "response.output_item.added", "output_index": 0, "item": ["type": "reasoning", "id": "rs_1", "encrypted_content": "PARTIAL"]],
            ["type": "response.output_item.added", "output_index": 1, "item": functionCall("a", arguments: "", status: "in_progress")],
            arguments(#"{"path""#, 1), arguments(#":"a"}"#, 1),
            // They can finish in any order. Some servers send a call all at once.
            ["type": "response.output_item.done", "output_index": 2, "item": second],
            ["type": "response.output_item.done", "output_index": 1, "item": first],
            ["type": "response.output_item.done", "output_index": 0, "item": thinking],
            end()
        ])

        // Progress is throttled, so fragments that arrive close together are reported together.
        // The call shows as soon as it starts, and its last report has all of its arguments.
        let progress = events.compactMap { event -> String? in
            if case .toolCallProgress(index: 1, name: "read_file", argumentsJSON: let json) = event {
                return json
            }
            return nil
        }
        #expect(events.first == .toolCallProgress(index: 1, name: "read_file", argumentsJSON: ""))
        #expect(progress.last == #"{"path":"a"}"#)
        #expect(events.last == .toolCalls([
            ToolCallRequest(id: "call_a", name: "read_file", argumentsJSON: #"{"path":"a"}"#),
            ToolCallRequest(id: "call_b", name: "read_file", argumentsJSON: #"{"path":"b"}"#)
        ]))

        guard case .providerReply(let reply) = events.dropLast().last else {
            Issue.record("The reply wasn't kept")
            return
        }
        #expect(isSame(reply.responseItems, [thinking, first, second]))
    }

    @Test func doesNotKeepRepliesThatCannotBeSentBack() throws {
        func keepsReply(_ events: [[String: Any]]) throws -> Bool {
            try readAll(events).contains { if case .providerReply = $0 { true } else { false } }
        }

        let done: [String: Any] = ["type": "response.output_item.done", "output_index": 0, "item": functionCall("a", arguments: "{}")]
        #expect(try keepsReply([done, end()]))
        #expect(try !keepsReply([done, end("response.incomplete", ["incomplete_details": ["reason": "max_output_tokens"]])]))

        // Its result couldn't be linked to it.
        var unlinked = functionCall("a", arguments: "{}")
        unlinked["call_id"] = ""
        #expect(try !keepsReply([["type": "response.output_item.done", "output_index": 0, "item": unlinked], end()]))

        // It's only needed with the results of tools.
        #expect(try !keepsReply([text("Hi"), ["type": "response.output_item.done", "output_index": 0, "item": ["type": "message"]], end()]))
    }

    @Test func reportsRepliesThatAreCutOff() throws {
        let cutOff = end("response.incomplete", [
            "status": "incomplete", "incomplete_details": ["reason": "max_output_tokens"],
            "usage": ["input_tokens": 1, "output_tokens": 2]
        ])
        #expect(try readAll([text("Half"), cutOff]) == [
            .token("Half"), .usage(TokenUsage(inputTokens: 1, outputTokens: 2)), .reachedTokenLimit
        ])

        #expect(errorMessage([text("Half"), end("response.incomplete", ["incomplete_details": ["reason": "content_filter"]])])
            == "The provider’s content filter stopped this reply.")
        #expect(errorMessage([end("response.incomplete", ["incomplete_details": ["reason": "max_messages"]])])
            == "The provider stopped this reply early: max_messages")
        #expect(errorMessage([end("response.incomplete", ["incomplete_details": NSNull()])])
            == "The provider stopped this reply early.")
        // For example, if the connection was lost.
        #expect(errorMessage([text("Half")]) == "The provider stopped responding partway through.")
    }

    @Test func reportsErrorsPartwayThrough() {
        #expect(errorMessage([text("Half"), [
            "type": "error", "code": "ERR_SOMETHING", "message": "Something went wrong", "param": NSNull(), "sequence_number": 1
        ]]) == "Something went wrong")
        #expect(errorMessage([end("response.failed", [
            "status": "failed", "error": ["code": "server_error", "message": "The model broke"]
        ])]) == "The model broke")
        #expect(errorMessage([end("response.failed", ["error": NSNull()])])
            == "The provider stopped responding partway through.")

        // Not OpenAI's format, but some servers in between use these.
        #expect(errorMessage([["type": "error", "error": ["message": "Nested"]]]) == "Nested")
        #expect(errorMessage([["error": ["message": "No type"]]]) == "No type")
    }
}

// MARK: - Choosing the API

struct ResponsesRecoveryTests {
    private func recovery(
        _ request: RemoteChatRequest = makeRequest(.openAICompatible), _ limits: ServerLimits = ServerLimits()
    ) -> RequestRecovery {
        RequestRecovery(request, info: nil, limits: limits)
    }

    @Test(arguments: [
        ResponsesErrors.toolsNeedResponses,
        "Function tools with reasoning_effort are not supported for gpt-5.4 in /v1/chat/completions. Please use /v1/responses instead.",
        // From Amazon Bedrock.
        "Function tools with reasoning_effort are not supported for gpt-6.2-astra in /v1/chat/completions. To use function tools, use /v1/responses.",
        // These are made up, in case the wording changes.
        "Chat Completions does not support function calling with this model.",
        "This model is only available in the Responses API."
    ])
    func switchesBeforeGivingUpThinkingOrTools(message: String) {
        var recovery = recovery()
        let didRecover = recovery.recover(from: message, parameter: "reasoning_effort", statusCode: 400)
        #expect(didRecover)
        #expect(recovery.request.format == .openAIResponses)
        #expect(recovery.request.effort == .max, "Thinking should stay on")
        #expect(recovery.limits == ServerLimits(usesResponses: true), "Nothing else should change, especially tools")

        // Later requests start there.
        #expect(self.recovery(makeRequest(.openAICompatible), recovery.limits).request.format == .openAIResponses)
    }

    @Test(arguments: [
        "registry.ollama.ai/library/gemma does not support tools", "No endpoints found that support tool use",
        "Unsupported parameter: 'temperature' is not supported with this model.", "Failed to parse responses",
        "max_tokens is too large: 200000. This model supports at most 16384 completion tokens."
    ])
    func otherErrorsKeepUsingChatCompletions(message: String) {
        var recovery = recovery()
        let didRecover = recovery.recover(from: message, statusCode: 400)
        #expect(didRecover == !message.hasPrefix("Failed"))
        #expect(recovery.request.format == .openAICompatible && recovery.limits.usesResponses == nil)
    }

    @Test func onlySwitchesForErrorsAboutTheRequest() {
        for status in [401, 402, 403, 429, 503] {
            var recovery = recovery()
            let didRecover = recovery.recover(from: ResponsesErrors.toolsNeedResponses, statusCode: status)
            #expect(!didRecover && recovery.limits == ServerLimits())
        }

        // Claude's API has nothing to switch to.
        var claude = recovery(makeRequest(.anthropicCompatible))
        _ = claude.recover(from: ResponsesErrors.toolsNeedResponses, statusCode: 400)
        #expect(claude.request.format == .anthropicCompatible && claude.limits.usesResponses == nil)
    }

    @Test func undoesWhatChatCompletionsCouldNotDo() {
        var recovery = recovery(
            makeRequest(.openAICompatible), ServerLimits(adjustments: [.promptedTools, .dropTemperature], efforts: [])
        )
        #expect(recovery.request.effort == nil)
        let didRecover = recovery.recover(from: ResponsesErrors.toolsNeedResponses, statusCode: 400)
        #expect(didRecover)
        #expect(recovery.request.effort == .max)
        #expect(recovery.limits == ServerLimits(adjustments: [.dropTemperature], usesResponses: true))

        // Levels that were listed are about the model, so they still apply.
        var listed = self.recovery(makeRequest(.openAICompatible), ServerLimits(efforts: [.low, .high]))
        _ = listed.recover(from: ResponsesErrors.toolsNeedResponses, statusCode: 400)
        #expect(listed.request.effort == .high && listed.limits.efforts == [.low, .high])
    }

    @Test(arguments: [404, 405, 501])
    func goesBackIfTheServerDoesNotOfferIt(status: Int) {
        var recovery = recovery(makeRequest(.openAICompatible), ServerLimits(maximumReply: 9_000))
        _ = recovery.recover(from: ResponsesErrors.toolsNeedResponses, statusCode: 400)
        let wentBack = recovery.recover(from: "Not Found", statusCode: status)
        #expect(wentBack)
        #expect(recovery.request.format == .openAICompatible && recovery.request.effort == .max)
        #expect(recovery.limits == ServerLimits(maximumReply: 9_000, usesResponses: false))

        // Now it's fixed as it was before: first without thinking, then with prompted tools.
        let withoutThinking = recovery.recover(from: ResponsesErrors.toolsNeedResponses, statusCode: 400)
        #expect(withoutThinking && recovery.limits.efforts == [] && recovery.limits.adjustments.isEmpty)
        let withPromptedTools = recovery.recover(from: ResponsesErrors.toolsNeedResponses, statusCode: 400)
        #expect(withPromptedTools && recovery.limits.adjustments == [.promptedTools])
        #expect(recovery.request.format == .openAICompatible)

        let triedAgain = recovery.recover(from: ResponsesErrors.toolsNeedResponses, statusCode: 400)
        #expect(!triedAgain)
    }

    @Test func showsOtherErrorsFromTheResponsesAPI() {
        for (status, message) in [
            (400, "Your input exceeds the context window of this model."), (401, "Missing scopes: api.responses.write"),
            (403, "You have insufficient permissions for this operation."), (429, "You exceeded your current quota")
        ] {
            var recovery = recovery()
            _ = recovery.recover(from: ResponsesErrors.toolsNeedResponses, statusCode: 400)
            let didRecover = recovery.recover(from: message, statusCode: status)
            #expect(!didRecover, "\(message)")
            #expect(recovery.request.format == .openAIResponses)
        }

        // It's known to work, or the user chose it, so it isn't missing.
        for missing in [recovery(makeRequest(.openAICompatible), ServerLimits(usesResponses: true)), recovery(makeRequest())] {
            var missing = missing
            let didRecover = missing.recover(from: "The model `m` does not exist", statusCode: 404)
            #expect(!didRecover && missing.request.format == .openAIResponses)
        }
    }

    /// The explanation doesn't say which setting it's about.
    @Test func findsTheThinkingLevelFromTheParameter() {
        var recovery = recovery(makeRequest())
        let didRecover = recovery.recover(
            from: ResponsesErrors.unsupportedEffort, parameter: "reasoning.effort", statusCode: 400
        )
        #expect(didRecover)
        #expect(recovery.request.effort == .xhigh)
        #expect(recovery.limits == ServerLimits(efforts: [.low, .medium, .high, .xhigh]))
    }

    /// The exact wording of these isn't known.
    @Test(arguments: [
        ("Your organization must be verified to generate reasoning summaries.", "reasoning.summary", RequestAdjustment.omitThinkingSummary),
        ("Unsupported parameter: 'reasoning.summary' is not supported with this model.", nil, .omitThinkingSummary),
        ("Encrypted content is not supported with this model.", "include", .omitEncryptedThinking),
        ("Unsupported parameter: 'include'", nil, .omitEncryptedThinking)
    ] as [(String, String?, RequestAdjustment)])
    func leavesOutExtrasWithoutTurningOffThinking(message: String, parameter: String?, expected: RequestAdjustment) {
        var recovery = recovery(makeRequest())
        let didRecover = recovery.recover(from: message, parameter: parameter, statusCode: 400)
        #expect(didRecover)
        #expect(recovery.request.effort == .max)
        #expect(recovery.limits == ServerLimits(adjustments: [expected]))
    }

    @Test(arguments: [
        (ResponsesErrors.unverifiedThinking, nil, 400),
        (ResponsesErrors.missingThinking, "input", 404),
        ("Item 'rs_1' of type 'reasoning' was provided without its required following item.", "input", 400),
        ("Item 'fc_1' of type 'function_call' was provided without its required 'reasoning' item: 'rs_1'.", "input", 400),
        // Made up, for servers that don't accept part of their own reply.
        ("Unknown parameter", "input[2].status", 400)
    ] as [(String, String?, Int)])
    func leavesOutThinkingThatIsRejected(message: String, parameter: String?, status: Int) {
        var reply = LLMMessage(role: .assistant, content: "", toolCalls: [ToolCallRequest(id: "c", name: "read_file", argumentsJSON: "{}")])
        reply.providerReply = ProviderReply.encode([["type": "reasoning", "id": "rs_1"]]).map(ProviderReply.responseItems)
        let messages = [LLMMessage(role: .user, content: "Go"), reply, LLMMessage(role: .tool, content: "", toolCallID: "c")]

        var recovery = recovery(makeRequest(messages: messages))
        let didRecover = recovery.recover(from: message, parameter: parameter, statusCode: status)
        #expect(didRecover)
        #expect(!recovery.request.returnsThinking && recovery.request.effort == .max)
        #expect(recovery.limits == ServerLimits(), "It only affects this request")

        let triedAgain = recovery.recover(from: "Something else", parameter: parameter, statusCode: status)
        #expect(!triedAgain)
    }

    @Test func alwaysGivesUpEventually() {
        for status in [400, 404, 405, 422, 500, 501] {
            for message in [
                ResponsesErrors.toolsNeedResponses, ResponsesErrors.missingThinking, ResponsesErrors.unsupportedEffort,
                "reasoning summary encrypted 'include' effort 'low' tool image temperature top_p not supported in /v1/responses"
            ] {
                for format in APIProviderFormat.allCases {
                    var recovery = recovery(makeRequest(format))
                    var attempts = 0
                    while recovery.recover(from: message, parameter: "reasoning.effort", statusCode: status), attempts < 50 {
                        attempts += 1
                    }
                    #expect(attempts < 20, "\(status): \(message)")
                }
            }
        }
    }
}
