import Foundation

nonisolated struct LLMMessage: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var role: Role
    var content: String
    var createdAt: Date
    /// Set on an assistant message that is requesting one or more tool calls.
    var toolCalls: [ToolCallRequest]?
    /// Set on a `.tool` role message: which call this is the result of.
    var toolCallID: String?
    /// Set on a `.tool` role message: the tool that produced this result, for display.
    var toolName: String?
    /// Set on a successful edit_file/str_replace `.tool` result: the file's content before
    /// the edit, so the UI can offer a "Review" affordance after the fact. Display-only —
    /// never sent back to the model.
    var diffOriginalContent: String?
    /// Set alongside `diffOriginalContent`: the file's content after the edit.
    var diffProposedContent: String?
    /// Set alongside `diffOriginalContent`: the absolute path of the edited file, for display.
    var diffPath: String?
    /// Images, files, and slash-command instructions sent with a user message.
    var attachments: [MessageAttachment]?
    /// The model's thinking, when the provider streams it separately from the answer.
    /// Display-only, except for servers that need it back (see `RequestAdjustment`).
    var reasoning: String?
    /// The reply as the provider sent it. Models that think need it back, unchanged, with
    /// the results of the tools they called. It's only kept while the agent is working, and
    /// never saved: it stops being valid once anything before it changes.
    var providerReply: ProviderReply?

    init(
        id: UUID = UUID(),
        role: Role,
        content: String,
        createdAt: Date = Date(),
        toolCalls: [ToolCallRequest]? = nil,
        toolCallID: String? = nil,
        toolName: String? = nil,
        diffOriginalContent: String? = nil,
        diffProposedContent: String? = nil,
        diffPath: String? = nil,
        attachments: [MessageAttachment]? = nil,
        reasoning: String? = nil
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.createdAt = createdAt
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
        self.toolName = toolName
        self.diffOriginalContent = diffOriginalContent
        self.diffProposedContent = diffProposedContent
        self.diffPath = diffPath
        self.attachments = attachments
        self.reasoning = reasoning
    }

    var withoutProviderReply: LLMMessage {
        var message = self
        message.providerReply = nil
        return message
    }

    enum Role: String, Codable, Hashable, Sendable {
        case system
        case user
        case assistant
        case tool
    }
}
