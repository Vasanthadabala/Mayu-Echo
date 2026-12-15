import Foundation

// MARK: - Building requests

/// OpenAI's Responses API. Some of its models can only use tools here.
nonisolated extension RemoteChatRequest {
    func responsesPayload(
        _ messages: [LLMMessage],
        offersTools: Bool,
        adjustments: Set<RequestAdjustment>
    ) -> [String: Any] {
        var payload: [String: Any] = [
            "model": config.modelID,
            "stream": true,
            // Otherwise, OpenAI keeps the whole conversation for at least 30 days.
            "store": false,
            "max_output_tokens": replyTokens,
            "input": responsesInput(from: messages)
        ]

        // Models that don't think reject all of these.
        if let effort {
            var reasoning = ["effort": effort.rawValue]

            // Without a summary, there'd be a long wait with nothing to see.
            if !adjustments.contains(.omitThinkingSummary) {
                reasoning["summary"] = "auto"
            }

            payload["reasoning"] = reasoning

            // Nothing is stored, so thinking can only be sent back in this form. OpenAI now
            // includes it without being asked, but other servers may not.
            if !adjustments.contains(.omitEncryptedThinking) {
                payload["include"] = ["reasoning.encrypted_content"]
            }
        }

        if !adjustments.contains(.dropTemperature) {
            payload["temperature"] = options.temperature
        }

        if !adjustments.contains(.dropTopP) {
            payload["top_p"] = options.topP
        }

        if offersTools {
            payload["tools"] = ProjectAgentTools.responsesToolSchemas(for: toolAccess, images: options.canGenerateImages, web: options.canBrowseWeb, agents: options.canRunAgents, external: options.externalTools)
        }

        return payload
    }

    private func responsesInput(from messages: [LLMMessage]) -> [[String: Any]] {
        let returned = repliesToReturn(in: messages, parts: \.responseItems)
        return messages.flatMap { returned[$0.id] ?? responseItems(for: $0) }
    }

    /// Tool calls and their results are items of their own, instead of parts of a message.
    private func responseItems(for message: LLMMessage) -> [[String: Any]] {
        switch message.role {
        case .system:
            return [["role": "system", "content": message.content]]

        case .tool:
            return [[
                "type": "function_call_output",
                "call_id": message.toolCallID ?? "",
                "output": message.content
            ]]

        case .assistant:
            var items: [[String: Any]] = []

            if !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                items.append(["role": "assistant", "content": message.content])
            }

            for call in message.toolCalls ?? [] {
                items.append([
                    "type": "function_call",
                    "call_id": call.id,
                    "name": call.name,
                    "arguments": call.argumentsJSON
                ])
            }

            return items

        case .user:
            let images = message.attachments?.filter { $0.kind == .image } ?? []

            guard !images.isEmpty else {
                return [["role": "user", "content": message.content]]
            }

            var parts: [[String: Any]] = images.map { image in
                [
                    "type": "input_image",
                    "image_url": "data:\(image.mimeType);base64,\(image.base64)",
                    "detail": "auto"
                ]
            }

            if !message.content.isEmpty {
                parts.append(["type": "input_text", "text": message.content])
            }

            return [["role": "user", "content": parts]]
        }
    }
}

// MARK: - Reading replies

/// Reads the events in a reply from the Responses API.
nonisolated struct ResponsesStream {
    /// Whether the last event has arrived. Without it, the reply isn't complete.
    private(set) var isFinished = false
    private var wasCutOff = false
    /// Each finished part of the reply, exactly as it arrived.
    private var items: [Int: [String: Any]] = [:]
    private var calls: [Int: PendingToolCall] = [:]
    private var progressThrottle = ToolCallProgressThrottle()
    private var textPart: [Int?] = []
    private var thinkingPart: [Int?] = []

    private static let stoppedMessage = "The provider stopped responding partway through."

    mutating func read(_ event: [String: Any]) throws -> [LLMStreamEvent] {
        let type = event["type"] as? String

        // Some servers leave out the type when they pass on an error.
        if type == "error" || event["error"] is [String: Any] {
            throw Self.failure(in: event)
        }

        let index = event["output_index"] as? Int ?? 0
        let item = event["item"] as? [String: Any] ?? [:]
        let response = event["response"] as? [String: Any] ?? [:]

        switch type {
        case "response.output_text.delta", "response.refusal.delta":
            return Self.newText(in: event, previousPart: &textPart).map { [.token($0)] } ?? []

        // Most models only share a summary. Open models can share all of their thinking.
        case "response.reasoning_summary_text.delta", "response.reasoning_text.delta":
            return Self.newText(in: event, previousPart: &thinkingPart).map { [.reasoning($0)] } ?? []

        case "response.output_item.added":
            return updateCall(at: index, from: item, isFinal: false)

        case "response.function_call_arguments.delta":
            calls[index]?.arguments += event["delta"] as? String ?? ""

            guard let length = calls[index]?.arguments.utf8.count, progressThrottle.isDue(index, length: length) else {
                return []
            }

            return progress(ofCallAt: index)

        case "response.output_item.done":
            // Only these are complete. Encrypted thinking can change until now.
            items[index] = item
            return updateCall(at: index, from: item, isFinal: true)

        case "response.completed":
            isFinished = true
            return Self.usage(in: response)

        case "response.incomplete":
            let reason = (response["incomplete_details"] as? [String: Any])?["reason"] as? String

            switch reason {
            case "max_output_tokens":
                isFinished = true
                wasCutOff = true
                return Self.usage(in: response) + [.reachedTokenLimit]
            case "content_filter":
                throw LLMEngineError.apiError("The provider’s content filter stopped this reply.")
            default:
                throw LLMEngineError.apiError("The provider stopped this reply early\(reason.map { ": \($0)" } ?? ".")")
            }

        case "response.failed":
            throw Self.failure(in: response)

        default:
            return []
        }
    }

    /// The tool calls, along with what the model needs back with their results.
    func finish() throws -> [LLMStreamEvent] {
        guard isFinished else {
            throw LLMEngineError.apiError(Self.stoppedMessage)
        }

        let calls = calls.sorted { $0.key < $1.key }.map(\.value)

        guard !calls.isEmpty else {
            return []
        }

        var events: [LLMStreamEvent] = []

        // It can't be sent back if part of it is missing, or if a result couldn't be linked
        // to its call.
        if !wasCutOff, calls.allSatisfy({ $0.id != nil }),
           let data = ProviderReply.encode(items.sorted { $0.key < $1.key }.map(\.value)) {
            events.append(.providerReply(.responseItems(data)))
        }

        events.append(.toolCalls(calls.compactMap { call in
            call.name.map {
                ToolCallRequest(id: call.id ?? UUID().uuidString, name: $0, argumentsJSON: call.arguments)
            }
        }))

        return events
    }

    private mutating func updateCall(at index: Int, from item: [String: Any], isFinal: Bool) -> [LLMStreamEvent] {
        guard item["type"] as? String == "function_call", let name = item["name"] as? String else {
            return []
        }

        // Not its "id", which isn't what links a call to its result.
        let id = (item["call_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let arguments = item["arguments"] as? String ?? ""
        calls[index] = PendingToolCall(id: id, name: name, arguments: arguments)

        // The finished call is reported unless the last fragment's report already showed it all.
        let length = arguments.utf8.count
        let isDue = isFinal ? progressThrottle.isUnreported(index, length: length) : progressThrottle.isDue(index, length: length)
        return isDue ? progress(ofCallAt: index) : []
    }

    private func progress(ofCallAt index: Int) -> [LLMStreamEvent] {
        calls[index].map {
            [.toolCallProgress(index: index, name: $0.name, argumentsJSON: $0.arguments)]
        } ?? []
    }

    /// A reply can have several blocks of text or thinking. Nothing separates them, so this
    /// adds a blank line before each new one.
    private static func newText(in event: [String: Any], previousPart: inout [Int?]) -> String? {
        guard let text = event["delta"] as? String, !text.isEmpty else {
            return nil
        }

        let part = ["output_index", "content_index", "summary_index"].map { event[$0] as? Int }
        let startsNewBlock = !previousPart.isEmpty && previousPart != part
        previousPart = part
        return startsNewBlock ? "\n\n" + text : text
    }

    private static func usage(in response: [String: Any]) -> [LLMStreamEvent] {
        guard let usage = response["usage"] as? [String: Any] else {
            return []
        }

        return [.usage(TokenUsage(
            inputTokens: usage["input_tokens"] as? Int,
            outputTokens: usage["output_tokens"] as? Int
        ))]
    }

    private static func failure(in json: [String: Any]) -> LLMEngineError {
let message = RemoteAPIEngine.errorMessage(in: json) ?? stoppedMessage
        // The server's own trouble is worth another try; a request it can't accept isn't.
        return RemoteAPIEngine.isServerFault(json) ? .serverBusy(message) : .apiError(message)
    }
}
