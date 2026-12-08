import Foundation

/// Puts one file back to how it was at a checkpoint.
nonisolated struct FileRestoration: Identifiable, Hashable, Sendable {
    let path: String
    /// The content to put back, or nil if the agent created the file, in which case
    /// restoring removes it.
    let targetContent: String?
    /// What the agent last wrote, or nil if it deleted the file. If what's on disk no longer
    /// matches, someone else has changed it since and restoring would destroy their work.
    let expectedContent: String?
    /// True when the file was changed by something else *between* the agent's edits. The
    /// older content doesn't include that change, so restoring would lose it.
    let hasOutsideChanges: Bool
    /// Where the agent moved the file to, if it did. Restoring moves it back from there.
    var movedTo: String? = nil

    var id: String { path }

    /// Where the file is now, which is the name the user knows it by.
    var location: String { movedTo ?? path }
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
    /// What the agent did at one path. Nil content means no file there.
    private struct FileHistory {
        let original: String?
        var latest: String?
        var hasOutsideChanges = false
    }

    /// Works out how to undo every agent edit, delete, and move recorded in `messages`.
    /// Several changes to one file collapse into a single restoration, back to how it was
    /// before the first one.
    static func restorations(undoing messages: some Sequence<LLMMessage>) -> [FileRestoration] {
        var histories: [String: FileHistory] = [:]
        var orderedPaths: [String] = []
        /// Where a moved file is now, and where it was at the checkpoint. Only kept while
        /// nothing else has used the old path, so the file can simply be moved back. Without
        /// it each path is put right by itself: the new one emptied, the old one written again.
        var origins: [String: String] = [:]

        func record(_ path: String, from before: String?, to after: String?, changedOutside: Bool = false) {
            guard var history = histories[path] else {
                histories[path] = FileHistory(original: before, latest: after, hasOutsideChanges: changedOutside)
                orderedPaths.append(path)
                return
            }

            // Each change should start exactly where the previous one ended.
            if before != history.latest || changedOutside {
                history.hasOutsideChanges = true
            }

            history.latest = after
            histories[path] = history
            // Whatever was moved away from here has had its old place used again.
            origins = origins.filter { $0.value != path }
        }

        for message in messages {
            guard message.role == .tool, let path = message.diffPath else {
                continue
            }

            guard let source = message.diffMovedFromPath else {
                record(path, from: message.diffOriginalContent, to: message.diffProposedContent)

                if message.diffProposedContent == nil {
                    origins[path] = nil
                }

                continue
            }

            // A move is the file leaving one path and arriving at another.
            let arrivesSomewhereNew = histories[path] == nil
            record(source, from: message.diffOriginalContent, to: nil)
            let origin = origins.removeValue(forKey: source) ?? source
            record(
                path,
                from: nil,
                to: message.diffProposedContent,
                changedOutside: histories[source]?.hasOutsideChanges == true
            )
            origins[path] = arrivesSomewhereNew ? origin : nil
        }

        /// Files to move back: where each was at the checkpoint, and where it is now. A file
        /// the agent made and then moved isn't one. It's just removed from where it is.
        var movedTo: [String: String] = [:]

        for (current, origin) in origins where histories[current]?.latest != nil && histories[origin]?.original != nil {
            movedTo[origin] = current
        }

        let arrivals = Set(movedTo.values)

        return orderedPaths.compactMap { path in
            // Where a moved file is now is put right along with where it came from.
            guard let history = histories[path], !arrivals.contains(path) else {
                return nil
            }

            if let current = movedTo[path], let arrived = histories[current] {
                return FileRestoration(
                    path: path,
                    targetContent: history.original,
                    expectedContent: arrived.latest,
                    hasOutsideChanges: history.hasOutsideChanges || arrived.hasOutsideChanges,
                    movedTo: current
                )
            }

            guard history.original != history.latest else {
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
