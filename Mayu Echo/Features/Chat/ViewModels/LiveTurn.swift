import Observation

/// What changes many times a second while the agent works: the reply being written, an edit's
/// content as the model writes it, and a running command's output.
///
/// Kept apart from `ChatSessionViewModel`, whose every change redraws the whole chat screen:
/// the conversation, the message box and the panels. Views that show one of these read it from
/// here, and only they are redrawn as it changes.
@MainActor
@Observable
final class LiveTurn {
    /// A reply as it streams in. The chat's own copy of the message catches up when the reply
    /// first has words, and when it ends.
    struct Reply: Equatable {
        let messageID: LLMMessage.ID
        var content: String
        var reasoning: String?
    }

    var reply: Reply?
    /// A file edit's content growing as the model writes it, before its proposal card appears.
    var editPreview: ChatSessionViewModel.LiveEditPreview?
    /// The latest part of the running command's output.
    var commandOutput = ""

    /// The message with the text that has streamed into it so far.
    func current(_ message: LLMMessage) -> LLMMessage {
        guard let reply, reply.messageID == message.id else {
            return message
        }

        var message = message
        message.content = reply.content
        message.reasoning = reply.reasoning
        return message
    }
}
