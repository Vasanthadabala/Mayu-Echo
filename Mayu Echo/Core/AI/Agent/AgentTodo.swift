import Foundation

/// One step in the agent's own task list, shown live in the conversation, above what the agent
/// is doing now.
nonisolated struct AgentTodo: Identifiable, Hashable, Sendable {
    enum Status: String, Sendable {
        case pending
        case inProgress = "in_progress"
        case completed
    }

    let id: Int
    let content: String
    let status: Status
}

/// The list isn't stored separately: the latest `update_todos` call in the transcript *is*
/// the list. That means it survives relaunches and rolls back with checkpoints for free.
nonisolated enum AgentTodoList {
    static let toolName = "update_todos"
    static let maximumItems = 30

    /// Reads the todos out of one `update_todos` call. Returns nil when the arguments don't
    /// contain a list at all, which is different from an intentionally empty list.
    static func parse(argumentsJSON: String) -> [AgentTodo]? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) as? [String: Any],
              let rawItems = object["todos"] as? [Any] else {
            return nil
        }

        let parsed: [(content: String, status: AgentTodo.Status)] = rawItems.compactMap { raw in
            // Small models sometimes send bare strings instead of objects.
            if let text = raw as? String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : (trimmed, .pending)
            }

            guard let item = raw as? [String: Any],
                  let content = (item["content"] ?? item["title"] ?? item["task"]) as? String else {
                return nil
            }

            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : (trimmed, status(from: item["status"] as? String))
        }

        return parsed.prefix(maximumItems).enumerated().map { index, item in
            AgentTodo(id: index, content: item.content, status: item.status)
        }
    }

    /// The current list for a conversation, or an empty array if the agent hasn't made one.
    static func latest(in messages: [LLMMessage]) -> [AgentTodo] {
        for (index, message) in messages.enumerated().reversed() {
            guard let calls = message.toolCalls else {
                continue
            }

            for call in calls.reversed() where call.name == toolName {
                if let todos = parse(argumentsJSON: call.argumentsJSON) {
                    return hasAnswer(after: index, in: messages) ? finishingLastStep(todos) : todos
                }
            }
        }

        return []
    }

    /// Whether the agent replied in words after the list's last update. Writing the answer is
    /// the last step, but models rarely spend another call ticking it off first.
    private static func hasAnswer(after index: Int, in messages: [LLMMessage]) -> Bool {
        messages[(index + 1)...].contains { message in
            message.role == .assistant
                && (message.toolCalls ?? []).isEmpty
                && !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Marks the one step that's left as done. With more left, the agent stopped early, so
    /// they're shown as they are.
    static func finishingLastStep(_ todos: [AgentTodo]) -> [AgentTodo] {
        let unfinished = todos.filter { $0.status != .completed }

        guard unfinished.count == 1, let last = unfinished.first else {
            return todos
        }

        return todos.map { todo in
            todo.id == last.id ? AgentTodo(id: todo.id, content: todo.content, status: .completed) : todo
        }
    }

    /// The sentence that says what the whole plan is, if the agent wrote one: "I'll map the
    /// codebase, scan it in parallel, verify what's found, and write a report."
    static func summary(argumentsJSON: String) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) as? [String: Any],
              let text = (object["summary"] ?? object["plan"] ?? object["description"]) as? String else {
            return nil
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The summary of the current list. The agent writes it with the first list and may leave
    /// it out of later updates, so it's the newest one written since the user's last message
    /// before the list's latest update. One from an earlier request doesn't carry over.
    static func latestSummary(in messages: [LLMMessage]) -> String? {
        var hasSeenList = false

        for message in messages.reversed() {
            if message.role == .user, hasSeenList {
                return nil
            }

            for call in (message.toolCalls ?? []).reversed() where call.name == toolName {
                hasSeenList = true

                if let summary = summary(argumentsJSON: call.argumentsJSON) {
                    return summary
                }
            }
        }

        return nil
    }

    /// The text sent back to the model after it updates the list.
    static func resultText(argumentsJSON: String) -> String {
        guard let todos = parse(argumentsJSON: argumentsJSON) else {
            return "Error: 'update_todos' requires a 'todos' array of {\"content\", \"status\"} objects."
        }

        let completed = todos.count { $0.status == .completed }
        return "Task list updated: \(completed) of \(todos.count) done."
    }

    private static func status(from rawValue: String?) -> AgentTodo.Status {
        switch rawValue?.lowercased().replacingOccurrences(of: "-", with: "_") {
        case "completed", "complete", "done":
            return .completed
        case "in_progress", "active", "doing":
            return .inProgress
        default:
            return .pending
        }
    }
}
