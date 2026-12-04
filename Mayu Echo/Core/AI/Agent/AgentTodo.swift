import Foundation

/// One step in the agent's own task list, shown live above the composer.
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
        for message in messages.reversed() {
            guard let calls = message.toolCalls else {
                continue
            }

            for call in calls.reversed() where call.name == toolName {
                if let todos = parse(argumentsJSON: call.argumentsJSON) {
                    return todos
                }
            }
        }

        return []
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
