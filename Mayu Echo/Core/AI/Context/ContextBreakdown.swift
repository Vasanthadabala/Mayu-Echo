import Foundation

/// What fills the model's context window, for the Context section of a chat's details and
/// the ring under the message box.
nonisolated struct ContextBreakdown: Equatable, Sendable {
    enum Part: String, CaseIterable, Identifiable, Sendable {
        case messages = "Messages"
        case instructions = "Instructions & project"
        case tools = "Tools"
        case reply = "Kept for the reply"
        case free = "Free space"

        var id: String { rawValue }
    }

    /// The system prompt and tool descriptions of the last request. Nil until a message has
    /// been sent in this chat.
    var overhead: RequestOverhead?
    /// The conversation, and what's being written once `including(draft:)` has added it.
    var messages: Int
    /// Room the reply needs, which messages can't use.
    var replyReserve: Int
    var contextLength: Int

    /// The same with the message being written, which will take up room too.
    func including(draft: String) -> ContextBreakdown {
        var breakdown = self
        breakdown.messages += ConversationHistory.estimatedTokens(in: draft)
        return breakdown
    }

    var used: Int {
        messages + (overhead?.instructions ?? 0) + (overhead?.tools ?? 0)
    }

    var free: Int {
        max(0, contextLength - used - replyReserve)
    }

    var fraction: Double {
        share(of: used)
    }

    /// The parts that are known, in the order they're listed.
    var parts: [Part] {
        Part.allCases.filter { part in
            switch part {
            case .instructions: return overhead != nil
            case .tools: return (overhead?.tools ?? 0) > 0
            case .messages, .reply, .free: return true
            }
        }
    }

    func tokens(for part: Part) -> Int {
        switch part {
        case .messages: return messages
        case .instructions: return overhead?.instructions ?? 0
        case .tools: return overhead?.tools ?? 0
        case .reply: return min(replyReserve, max(0, contextLength - used))
        case .free: return free
        }
    }

    func fraction(for part: Part) -> Double {
        share(of: tokens(for: part))
    }

    private func share(of tokens: Int) -> Double {
        contextLength > 0 ? min(max(Double(tokens) / Double(contextLength), 0), 1) : 0
    }

    /// "13.8K", or "512" for small numbers.
    static func shortCount(_ tokens: Int) -> String {
        guard tokens >= 1_000 else {
            return "\(tokens)"
        }

        let thousands = Double(tokens) / 1_000

        if thousands >= 1_000 {
            return (thousands / 1_000).formatted(.number.precision(.fractionLength(0...1))) + "M"
        }

        let digits = thousands >= 100 ? 0...0 : 0...1
        return thousands.formatted(.number.precision(.fractionLength(digits))) + "K"
    }
}

/// The part of a request that isn't the conversation: the system prompt with the project's
/// files and rules, and the tool descriptions.
nonisolated struct RequestOverhead: Equatable, Sendable {
    var instructions: Int
    var tools: Int

    static func of(
        requestMessages: [LLMMessage],
        toolAccess: AgentToolAccess,
        images: Bool,
        web: Bool = false,
        agents: Bool = false,
        external: [ExternalToolSpec] = []
    ) -> RequestOverhead {
        let instructions = ConversationHistory.estimatedTokens(in: requestMessages.filter { $0.role == .system })
        let schemas = ProjectAgentTools.toolSchemas(for: toolAccess, images: images, web: web, agents: agents, external: external)
        let tools = schemas.isEmpty
            ? 0
            : (try? JSONSerialization.data(withJSONObject: schemas))
                .map { ConversationHistory.estimatedTokens(in: String(decoding: $0, as: UTF8.self)) } ?? 0

        return RequestOverhead(instructions: instructions, tools: tools)
    }
}

/// Files the agent wrote, pictures it drew and documents it made in a chat.
nonisolated struct ChatOutput: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// The latest edit, which Review opens.
        case file(path: String, latestEdit: LLMMessage, isNew: Bool)
        case picture(MessageAttachment)
        case document(MessageAttachment)
    }

    let id: String
    let kind: Kind

    var name: String {
        switch kind {
        case .file(let path, _, _): return (path as NSString).lastPathComponent
        case .picture(let attachment), .document(let attachment): return attachment.name
        }
    }

    /// In the order they were first made. A file edited several times is listed once, a file
    /// that was moved is listed where it is now, and a file that was deleted isn't listed.
    static func outputs(in messages: [LLMMessage]) -> [ChatOutput] {
        var outputs: [ChatOutput] = []

        for message in messages where message.role == .tool {
            if let path = message.diffPath {
                let index = outputs.firstIndex { $0.id == message.diffMovedFromPath ?? path }
                var isNew = message.diffOriginalContent == nil

                if let index, case .file(_, _, true) = outputs[index].kind {
                    isNew = true
                }

                let output = ChatOutput(id: path, kind: .file(path: path, latestEdit: message, isNew: isNew))

                switch (index, message.diffProposedContent) {
                case (let index?, nil): outputs.remove(at: index)
                case (let index?, _): outputs[index] = output
                case (nil, nil): break
                case (nil, _): outputs.append(output)
                }
            }

            if message.toolName == ImageGeneration.toolName {
                for image in (message.attachments ?? []) where image.kind == .image {
                    outputs.append(ChatOutput(id: image.id.uuidString, kind: .picture(image)))
                }
            }

            for document in (message.attachments ?? []) where message.role == .tool && document.kind == .document {
                outputs.append(ChatOutput(id: document.id.uuidString, kind: .document(document)))
            }
        }

        return outputs
    }
}
