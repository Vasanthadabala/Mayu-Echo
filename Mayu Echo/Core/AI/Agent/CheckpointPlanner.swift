import Foundation

/// Puts one file back to how it was at a checkpoint.
nonisolated struct FileRestoration: Identifiable, Hashable, Sendable {
    let path: String
    /// The content to put back, or nil if the agent created the file, in which case
    /// restoring removes it.
    let targetContent: String?
    /// What the agent last wrote. If the file on disk no longer matches, someone else has
    /// changed it since and restoring would destroy their work.
    let expectedContent: String
    /// True when the file was changed by something else *between* the agent's edits. The
    /// older content doesn't include that change, so restoring would lose it.
    let hasOutsideChanges: Bool

    var id: String { path }
}

/// What restoring a checkpoint would do, worked out up front so the user can decide.
nonisolated struct CheckpointPreview: Identifiable, Sendable {
    let messageID: LLMMessage.ID
    let restorable: [FileRestoration]
    /// Files left alone because they changed outside the agent.
    let conflicts: [FileRestoration]
    /// Commands can change anything, and their effects can't be undone.
    let ranCommands: Bool

    var id: LLMMessage.ID { messageID }
}

nonisolated enum CheckpointPlanner {
    private struct FileHistory {
        let original: String?
        var latest: String
        var hasOutsideChanges = false
    }

    /// Works out how to undo every agent edit recorded in `messages`. Several edits to one
    /// file collapse into a single restoration, back to its content before the first one.
    static func restorations(undoing messages: some Sequence<LLMMessage>) -> [FileRestoration] {
        var histories: [String: FileHistory] = [:]
        var orderedPaths: [String] = []

        for message in messages {
            guard message.role == .tool,
                  let path = message.diffPath,
                  let proposed = message.diffProposedContent else {
                continue
            }

            if var history = histories[path] {
                // Each edit should start exactly where the previous one ended.
                if message.diffOriginalContent != history.latest {
                    history.hasOutsideChanges = true
                }

                history.latest = proposed
                histories[path] = history
            } else {
                histories[path] = FileHistory(original: message.diffOriginalContent, latest: proposed)
                orderedPaths.append(path)
            }
        }

        return orderedPaths.compactMap { path in
            guard let history = histories[path],
                  history.original != history.latest else {
                return nil
            }

            return FileRestoration(
                path: path,
                targetContent: history.original,
                expectedContent: history.latest,
                hasOutsideChanges: history.hasOutsideChanges
            )
        }
    }

    static func ranCommands(in messages: some Sequence<LLMMessage>) -> Bool {
        messages.contains { message in
            // Manual `/terminal` commands are tool messages that don't name a tool.
            message.role == .tool
                && (message.toolName == "run_terminal_command" || message.toolName == nil)
                && !message.content.hasPrefix(ToolOutcome.rejectedPrefix)
        }
    }
}

/// Wording shared by the code that writes tool results and the UI that reads them.
nonisolated enum ToolOutcome {
    static let rejectedPrefix = "The user rejected"
    static let cancelledMessage = "Cancelled: the user stopped this before it finished. It may not have run."
}
