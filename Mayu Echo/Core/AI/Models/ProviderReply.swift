import Foundation

/// The parts of a reply that a provider needs back, exactly as it sent them.
///
/// They're kept as JSON because each provider has its own format, and changing anything,
/// even the order, can make it reject the request.
nonisolated enum ProviderReply: Codable, Hashable, Sendable {
    /// Every part of a reply from Anthropic's Messages API, in order: thinking, text, and tool calls.
    case anthropicBlocks(Data)
    /// Every part of a reply from OpenAI's Responses API, in order: thinking, messages, and
    /// tool calls.
    case responseItems(Data)
    /// Extra fields for an OpenAI-format message, and for its tool calls by ID.
    case openAIFields(message: Data, toolCalls: [String: Data])

    static func encode(_ object: Any) -> Data? {
        guard JSONSerialization.isValidJSONObject(object) else {
            return nil
        }
        return try? JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
    }

    var anthropicBlocks: [[String: Any]]? {
        guard case .anthropicBlocks(let data) = self else {
            return nil
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
    }

    var responseItems: [[String: Any]]? {
        guard case .responseItems(let data) = self else {
            return nil
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
    }

    var openAIMessageFields: [String: Any] {
        guard case .openAIFields(let message, _) = self else {
            return [:]
        }
        return (try? JSONSerialization.jsonObject(with: message)) as? [String: Any] ?? [:]
    }

    /// Gemini adds signatures to its tool calls this way.
    func extraContent(forToolCall id: String) -> Any? {
        guard case .openAIFields(_, let toolCalls) = self else {
            return nil
        }
        return toolCalls[id].flatMap { try? JSONSerialization.jsonObject(with: $0) }
    }

    /// Only the signatures on tool calls, which Gemini needs back even after the chat around
    /// them changes. Nil if there are none.
    var toolCallSignatures: ProviderReply? {
        guard case .openAIFields(_, let toolCalls) = self, !toolCalls.isEmpty else {
            return nil
        }
        return .openAIFields(message: Data("{}".utf8), toolCalls: toolCalls)
    }

    /// Whether this replaces the message's own text and tool calls.
    var isWholeReply: Bool {
        switch self {
        case .anthropicBlocks, .responseItems: return true
        case .openAIFields: return false
        }
    }

    /// Roughly how much this adds to a request.
    var byteCount: Int {
        switch self {
        case .anthropicBlocks(let data), .responseItems(let data): return data.count
        case .openAIFields(let message, let calls): return calls.values.reduce(message.count) { $0 + $1.count }
        }
    }
}

/// Collects the extra fields from a streamed OpenAI-format reply.
nonisolated struct OpenAIReplyFields {
    private var details: [[String: Any]] = []
    /// The text of the last detail, while more of it may come. Kept on its own so it grows in
    /// place: put back in the dictionary for each piece, all of it was copied every time.
    private var openText: (key: String, text: String)?
    private var reasoningContent = ""
    private var extraContent: [Int: Any] = [:]

    mutating func add(_ delta: [String: Any]) {
        for detail in delta["reasoning_details"] as? [[String: Any]] ?? [] {
            append(detail)
        }

        reasoningContent += delta["reasoning_content"] as? String ?? ""
    }

    mutating func add(extraContent value: Any?, toCallAt index: Int) {
        if let value, !(value is NSNull) {
            extraContent[index] = value
        }
    }

    /// Text arrives in pieces, with any signature in the last one. The pieces have to be
    /// rejoined, or the signature would only cover the end of the text.
    private mutating func append(_ detail: [String: Any]) {
        let key = (detail["type"] as? String).flatMap {
            ["reasoning.text": "text", "reasoning.summary": "summary"][$0]
        }

        guard let key, let open = openText, open.key == key, let last = details.last,
              last["type"] as? String == detail["type"] as? String,
              last["index"] as? Int == detail["index"] as? Int,
              // A signature marks the end of a block of thinking.
              last["signature"] as? String == nil else {
            closeText()
            details.append(detail)
            openText = key.map { (key: $0, text: detail[$0] as? String ?? "") }
            return
        }

        openText?.text += detail[key] as? String ?? ""

        for (name, value) in detail where name != key && !(value is NSNull) {
            details[details.count - 1][name] = value
        }
    }

    /// Puts the text that was being added to in its detail.
    private mutating func closeText() {
        // Not for a detail that never had any, like one with only a signature.
        if let openText, !openText.text.isEmpty, !details.isEmpty {
            details[details.count - 1][openText.key] = openText.text
        }

        openText = nil
    }

    /// Nil if there's nothing to send back.
    func reply(callIDs: [Int: String]) -> ProviderReply? {
        var message: [String: Any] = [:]
        var finished = self
        finished.closeText()

        if !details.isEmpty {
            message["reasoning_details"] = finished.details
        } else if !reasoningContent.isEmpty {
            message["reasoning_content"] = reasoningContent
        }

        var calls: [String: Data] = [:]

        for (index, value) in extraContent {
            if let id = callIDs[index] {
                calls[id] = ProviderReply.encode(value)
            }
        }

        guard !message.isEmpty || !calls.isEmpty, let data = ProviderReply.encode(message) else {
            return nil
        }

        return .openAIFields(message: data, toolCalls: calls)
    }
}
