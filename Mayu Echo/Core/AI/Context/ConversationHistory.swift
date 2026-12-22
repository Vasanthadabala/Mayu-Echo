import Foundation

/// Turns the saved transcript into messages that are valid to send and fit the model's
/// context window. The transcript itself is never changed; this only affects each request.
nonisolated enum ConversationHistory {
    /// Marks the `.system` message that `/compact` adds. The transcript keeps everything
    /// before it, but requests send the summary instead.
    static let summaryMarker = "context_summary"

    static func isSummary(_ message: LLMMessage) -> Bool {
        message.role == .system && message.toolName == summaryMarker
    }

    // MARK: - Preparing

    /// The messages to send: the latest summary plus everything after it, made valid for
    /// strict APIs.
    ///
    /// - Parameter supportsImages: When false, each image is replaced with a note so the
    ///   model can say it can't see it.
    static func prepared(from transcript: [LLMMessage], supportsImages: Bool = true) -> [LLMMessage] {
        let messages = mergingConsecutiveUserMessages(
            repaired(activeMessages(in: transcript)).map(inliningTextAttachments)
        )

        return supportsImages ? messages : replacingImages(in: messages)
    }

    /// Every provider understands text, so files and command instructions become part of the
    /// message. Only images are left as attachments.
    private static func inliningTextAttachments(_ message: LLMMessage) -> LLMMessage {
        guard message.role == .user, let attachments = message.attachments, !attachments.isEmpty else {
            return message
        }

        var result = message
        var sections: [String] = []

        for attachment in attachments {
            guard let text = attachment.textContent else {
                continue
            }

            switch attachment.kind {
            case .text:
                sections.append("<attached_file name=\"\(attachment.name)\">\n\(text)\n</attached_file>")
            case .command:
                // The instructions already include whatever the user typed after the command.
                result.content = "I ran the \(attachment.name) command. Its instructions are:\n\n\(text)"
            case .image, .document:
                break
            }
        }

        result.content = (sections + [result.content]).filter { !$0.isEmpty }.joined(separator: "\n\n")

        let images = attachments.filter { $0.kind == .image }
        result.attachments = images.isEmpty ? nil : images
        return result
    }

    /// Replaces images with a note, so the model can tell the user it can't see them instead
    /// of making up what they show.
    static func replacingImages(in messages: [LLMMessage]) -> [LLMMessage] {
        messages.map { message in
            // Pictures that were drawn are on tool results, and aren't sent anyway.
            guard message.role == .user, let attachments = message.attachments, !attachments.isEmpty else {
                return message
            }

            var result = message
            let notes = attachments
                .filter { $0.kind == .image }
                .map { "[The user attached an image, \"\($0.name)\", but this model can't view images. Tell them so if it matters.]" }

            result.content = (notes + [message.content]).filter { !$0.isEmpty }.joined(separator: "\n\n")
            result.attachments = nil
            return result
        }
    }

    /// Everything still in the model's context, with older messages replaced by their summary.
    static func activeMessages(in transcript: [LLMMessage]) -> [LLMMessage] {
        guard let summaryIndex = transcript.lastIndex(where: isSummary) else {
            return transcript
        }

        let summary = LLMMessage(
            role: .user,
            content: """
            Our earlier conversation was summarized to save space. Continue from this summary:

            \(transcript[summaryIndex].content)
            """
        )

        return [summary] + transcript[transcript.index(after: summaryIndex)...]
    }

    /// Makes a transcript valid to send.
    ///
    /// Strict APIs reject the whole request if any tool call has no result, or any result has
    /// no call. Stopping the agent during a tool call leaves exactly that behind, so without
    /// this every later message in that chat would fail.
    static func repaired(_ messages: [LLMMessage]) -> [LLMMessage] {
        var result: [LLMMessage] = []
        var index = messages.startIndex

        while index < messages.endIndex {
            let message = messages[index]
            index += 1

            switch message.role {
            case .assistant:
                var cleaned = message
                cleaned.content = ReasoningText.split(message.content).answer

                guard let calls = message.toolCalls, !calls.isEmpty else {
                    if !cleaned.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        result.append(cleaned)
                    }
                    continue
                }

                var resultsByCallID: [String: LLMMessage] = [:]

                while index < messages.endIndex,
                      messages[index].role == .tool,
                      let callID = messages[index].toolCallID {
                    resultsByCallID[callID] = messages[index]
                    index += 1
                }

                cleaned.toolCalls = calls.map(withValidArguments)
                result.append(cleaned)

                for call in calls {
                    result.append(resultsByCallID[call.id] ?? LLMMessage(
                        role: .tool,
                        content: ToolOutcome.cancelledMessage,
                        toolCallID: call.id,
                        toolName: call.name
                    ))
                }

            case .tool:
                // Reaching here means no call asked for this result. A result without an ID
                // is a command the user ran with /terminal, which is useful to the model.
                // Anything else is left over from a deleted call.
                if message.toolCallID == nil {
                    result.append(LLMMessage(
                        id: message.id,
                        role: .user,
                        content: "I ran a terminal command. Here is the result:\n\n\(message.content)",
                        createdAt: message.createdAt
                    ))
                }

            case .user, .system:
                result.append(message)
            }
        }

        return result
    }

    /// A call cut off by the response limit has incomplete JSON, which some servers reject.
    private static func withValidArguments(_ call: ToolCallRequest) -> ToolCallRequest {
        let parsed = try? JSONSerialization.jsonObject(with: Data(call.argumentsJSON.utf8))

        return parsed is [String: Any]
            ? call
            : ToolCallRequest(id: call.id, name: call.name, argumentsJSON: "{}")
    }

    /// Several local chat templates fail unless user and assistant messages alternate.
    private static func mergingConsecutiveUserMessages(_ messages: [LLMMessage]) -> [LLMMessage] {
        var result: [LLMMessage] = []

        for message in messages {
            guard message.role == .user, let last = result.last, last.role == .user else {
                result.append(message)
                continue
            }

            var merged = message
            merged.content = last.content + "\n\n" + message.content

            let attachments = (last.attachments ?? []) + (message.attachments ?? [])
            merged.attachments = attachments.isEmpty ? nil : attachments
            result[result.count - 1] = merged
        }

        return result
    }

    // MARK: - Fitting

    private static let charactersPerToken = 4
    /// Roughly what providers charge for an image at the size we send.
    private static let tokensPerImage = 1_500
    private static let recentResultsToKeep = 4
    private static let shortenedResultLength = 400
    private static let removedNote = "[Earlier messages were removed to fit the context window.]"

    static func estimatedTokens(in text: String) -> Int {
        text.isEmpty ? 0 : (text.utf8.count + charactersPerToken - 1) / charactersPerToken
    }

    static func estimatedTokens(in message: LLMMessage) -> Int {
        // Includes the model's thinking. A whole reply is sent in place of the message's own
        // text and tool calls.
        if let reply = message.providerReply {
            return reply.byteCount / charactersPerToken
                + (reply.isWholeReply ? 0 : estimatedTokens(in: message.withoutProviderReply))
        }

        let callTokens = (message.toolCalls ?? []).reduce(0) {
            $0 + estimatedTokens(in: $1.name) + estimatedTokens(in: $1.argumentsJSON)
        }

        // Only the user's attachments are sent. Pictures that were drawn stay in the chat.
        let sentAttachments = message.role == .user ? message.attachments ?? [] : []
        let attachmentTokens = sentAttachments.reduce(0) { total, attachment in
            total + (attachment.kind == .image ? tokensPerImage : attachment.data.count / charactersPerToken)
        }

        return estimatedTokens(in: message.content) + callTokens + attachmentTokens
    }

    static func estimatedTokens(in messages: [LLMMessage]) -> Int {
        messages.reduce(0) { $0 + estimatedTokens(in: $1) }
    }

    /// How many tokens a request's messages may use, after leaving room for the reply.
    static func inputBudget(contextLength: Int, maxResponseTokens: Int) -> Int {
        TokenBudget(contextLength: contextLength, requestedReply: maxResponseTokens).input
    }

    /// Shrinks a request to fit, starting with what matters least:
    /// 1. old tool results and file contents, which the agent can read again;
    /// 2. whole turns, oldest first — never the current one;
    /// 3. tool results in the current turn, oldest first, keeping the most recent.
    ///
    /// Calls and their results are always kept or removed together, so the request stays valid.
    ///
    /// - Parameter currentTurnStart: Where the current turn's first message is in `messages`.
    ///   User messages after it joined that turn (a nudge to carry on, or something sent while
    ///   the agent worked), so they don't start a turn of their own. Nil if every user message
    ///   starts one.
    static func fitted(_ messages: [LLMMessage], tokenBudget: Int, currentTurnStart: Int? = nil) -> [LLMMessage] {
        guard estimatedTokens(in: messages) > tokenBudget else {
            return messages
        }

        // A model's thinking can only be sent back if nothing before it has changed. The chat
        // only gets longer, so from here on, every request in this turn leaves it out. Gemini's
        // signatures on tool calls are kept, because it turns down calls without them.
        var working = messages.map { message in
            var message = message
            message.providerReply = message.providerReply?.toolCallSignatures
            return message
        }
        let toolIndices = working.indices.filter { working[$0].role == .tool }

        for index in toolIndices.dropLast(recentResultsToKeep) {
            shortenToolResult(&working[index])
        }

        if let firstRecent = toolIndices.suffix(recentResultsToKeep).first {
            for index in working.indices where index < firstRecent {
                shortenToolArguments(&working[index])
            }
        }

        working = droppingOldestTurns(working, tokenBudget: tokenBudget, currentTurnStart: currentTurnStart)

        for index in working.indices.filter({ working[$0].role == .tool }).dropLast() {
            guard estimatedTokens(in: working) > tokenBudget else {
                break
            }

            shortenToolResult(&working[index])
        }

        return working
    }

    private static func shortenToolResult(_ message: inout LLMMessage) {
        // Only as far as it needs to look. Counting all of every old result, many times a turn,
        // took a while: they can be 100,000 characters each.
        let start = message.content.prefix(shortenedResultLength)

        guard start.endIndex < message.content.endIndex else {
            return
        }

        message.content = String(start)
            + "\n… [older result shortened to save context. Run the tool again if you need the rest.]"
    }

    /// Old edits repeat whole files in their arguments. The result has to stay valid JSON.
    private static func shortenToolArguments(_ message: inout LLMMessage) {
        guard let calls = message.toolCalls else {
            return
        }

        message.toolCalls = calls.map { call in
            // Never shorter in bytes than in characters, and bytes are already counted.
            guard call.argumentsJSON.utf8.count > shortenedResultLength,
                  var arguments = (try? JSONSerialization.jsonObject(
                      with: Data(call.argumentsJSON.utf8)
                  )) as? [String: Any] else {
                return call
            }

            for (key, value) in arguments {
                if let text = value as? String, text.count > shortenedResultLength {
                    arguments[key] = "[omitted to save context]"
                }
            }

            guard let data = try? JSONSerialization.data(withJSONObject: arguments) else {
                return call
            }

            return ToolCallRequest(
                id: call.id,
                name: call.name,
                argumentsJSON: String(decoding: data, as: UTF8.self)
            )
        }
    }

    private static func droppingOldestTurns(
        _ messages: [LLMMessage],
        tokenBudget: Int,
        currentTurnStart: Int?
    ) -> [LLMMessage] {
        let system = Array(messages.prefix { $0.role == .system })
        var conversation = Array(messages.dropFirst(system.count))
        var total = estimatedTokens(in: messages)
        var didDrop = false
        // The last place in `conversation` a turn can start. It moves as turns are dropped.
        var lastTurnStart = currentTurnStart.map { $0 - system.count }

        // A turn is a user message plus everything up to the next one.
        while total > tokenBudget,
              let nextTurn = conversation.indices.dropFirst().first(where: { conversation[$0].role == .user }),
              lastTurnStart.map({ nextTurn <= $0 }) ?? true {
            total -= estimatedTokens(in: Array(conversation[..<nextTurn]))
            conversation.removeSubrange(..<nextTurn)
            lastTurnStart = lastTurnStart.map { $0 - nextTurn }
            didDrop = true
        }

        if didDrop, let first = conversation.first {
            conversation[0].content = removedNote + "\n\n" + first.content
        }

        return system + conversation
    }

    // MARK: - Summarizing

    /// The request behind `/compact`. The conversation is sent as plain text in one message,
    /// so it works on every provider: some reject old tool calls when no tools are offered.
    static func summaryRequest(for transcript: [LLMMessage], tokenBudget: Int) -> [LLMMessage] {
        let lines = activeMessages(in: transcript).compactMap { message -> String? in
            switch message.role {
            case .user:
                return "USER: \(message.content)"
            case .assistant:
                let answer = ReasoningText.split(message.content).answer
                let calls = (message.toolCalls ?? []).map { "[\(ToolCallSummary(call: $0).title)]" }
                let text = ([answer] + calls).filter { !$0.isEmpty }.joined(separator: "\n")
                return text.isEmpty ? nil : "ASSISTANT: \(text)"
            case .tool:
                return "RESULT: \(message.content.prefix(shortenedResultLength))"
            case .system:
                return nil
            }
        }

        let instructions = """
        Summarize this conversation so it can continue without the original messages. Be specific and concise. Use these headings, leaving out any that are empty:
        ## Goal
        ## Decisions
        ## Work done (name every file that changed, and how)
        ## Current state
        ## Next steps
        Keep exact file paths, names, commands, and error messages. Do not add anything that isn't in the conversation.
        """

        // Leave out the oldest part if it doesn't all fit. The recent part matters most.
        let limit = max(2_000, (tokenBudget - estimatedTokens(in: instructions)) * charactersPerToken)
        let conversation = String(lines.joined(separator: "\n\n").suffix(limit))

        return [
            LLMMessage(role: .system, content: instructions),
            LLMMessage(role: .user, content: "Conversation to summarize:\n\n\(conversation)")
        ]
    }
}
