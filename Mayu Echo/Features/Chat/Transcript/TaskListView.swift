import SwiftUI

/// The agent's task list, as the conversation shows it.
struct TaskListContent: Equatable {
    let todos: [AgentTodo]
    /// What the plan is, in a sentence, shown above the steps.
    var summary: String?
    /// Whether the agent is working, so the step it's on pulses.
    let isWorking: Bool
    /// Under the step it's on, what's happening in it, like "5 helper agents working".
    var progress: String?
}

/// Where the task list goes in the conversation: just above whatever shows what the agent is
/// doing now, like the step that's running or the reply it's writing. Once it's done, at the end.
nonisolated enum TaskListPlacement: Equatable, Sendable {
    /// Inside the newest group of steps, above the step that's running.
    case inGroup(String)
    /// Above this item, the reply being written.
    case before(String)
    /// Under this item, the last one.
    case after(String)

    /// Nil when there's nothing to put it next to.
    static func placement(in items: [TranscriptItem], isGenerating: Bool) -> TaskListPlacement? {
        guard let last = items.last else {
            return nil
        }

        guard isGenerating else {
            return .after(last.id)
        }

        switch last {
        case .activity(let group):
            return .inGroup(group.id)
        case .message(let message) where message.role == .assistant:
            return .before(last.id)
        case .message, .terminal, .images:
            return .after(last.id)
        }
    }
}

/// The agent's task list, one step to a line, straight in the conversation. Each step's mark
/// says how far it's got.
struct TaskListView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let content: TaskListContent

    private var todos: [AgentTodo] {
        content.todos
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let summary = content.summary {
                Text(summary)
                    .font(.system(size: 14))
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 6)
            }

            ForEach(todos) { todo in
                row(todo)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(reduceMotion ? nil : .mayuSmooth, value: todos)
        .animation(reduceMotion ? nil : .mayuSmooth, value: content.progress)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Tasks, \(todos.count { $0.status == .completed }) of \(todos.count) done")
    }

    private func row(_ todo: AgentTodo) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol(for: todo.status))
                .font(.system(size: 14, weight: todo.status == .inProgress ? .semibold : .regular))
                .foregroundStyle(todo.status == .inProgress ? Color.primary : Color.mayuTertiary)
                .symbolEffect(.pulse, isActive: todo.status == .inProgress && content.isWorking && !reduceMotion)
                // The same column as the steps' icons, so the text lines up with theirs.
                .frame(width: 16)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 5) {
                // Only the step it's on stands out. Done and to-do are both quiet; their marks
                // tell them apart.
                Text(todo.content)
                    .font(.system(size: 13.5))
                    .foregroundStyle(todo.status == .inProgress ? Color.primary : Color.mayuTertiary)
                    .fixedSize(horizontal: false, vertical: true)

                if todo.status == .inProgress, content.isWorking, let progress = content.progress {
                    Text(progress)
                        .font(.system(size: 12.5))
                        .monospacedDigit()
                        .foregroundStyle(Color.mayuSecondary)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                        .transition(.opacity)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(accessibilityStatus(todo.status))
    }

    private func symbol(for status: AgentTodo.Status) -> String {
        switch status {
        case .completed: return "checkmark.circle.fill"
        case .inProgress: return "ellipsis.circle"
        case .pending: return "circle.dashed"
        }
    }

    private func accessibilityStatus(_ status: AgentTodo.Status) -> String {
        switch status {
        case .completed: return "Done"
        case .inProgress: return "In progress"
        case .pending: return "To do"
        }
    }
}
