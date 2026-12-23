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
    static func placement(
        in items: [TranscriptItem],
        isGenerating: Bool,
        isWaitingForUser: Bool = false
    ) -> TaskListPlacement? {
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
            // Above "Thinking" while the reply has no words yet. Once it has, the working row
            // under it shows what the agent is doing, so the list goes just above that.
            return WorkingRow.isShown(after: items, isGenerating: isGenerating, isWaitingForUser: isWaitingForUser)
                ? .after(last.id)
                : .before(last.id)
        case .message, .terminal, .images:
            return .after(last.id)
        }
    }
}

/// The row at the end of the conversation that says the agent is working, with how long and
/// how many tokens. It fills the gaps where nothing else says so: after the reply has words
/// but the agent carries on, like while it writes its next step's arguments.
nonisolated enum WorkingRow {
    /// Whether it's shown: the agent is busy, isn't waiting for the user, and nothing at the
    /// end already shows that it's working.
    static func isShown(after items: [TranscriptItem], isGenerating: Bool, isWaitingForUser: Bool) -> Bool {
        guard isGenerating, !isWaitingForUser, let last = items.last else {
            return false
        }

        switch last {
        case .activity:
            // Its own row says what's happening: the step that's running, or "Thinking".
            return false
        case .message(let message) where message.role == .assistant:
            // A reply without words yet shows "Thinking" itself.
            return hasAnswer(message)
        case .message, .terminal, .images:
            return true
        }
    }

    /// Whether the reply has words to show, not only thinking or blank lines.
    static func hasAnswer(_ message: LLMMessage) -> Bool {
        ReasoningText.hasAnswer(message.content)
    }
}

/// The steps the conversation has shown as not done yet. A step's check mark draws itself only
/// if the user saw it unfinished, not when a chat opens with steps already done. Kept outside the
/// list because the list is made again each time it moves down the conversation, which is often
/// just as a step is finished.
@MainActor
final class UnfinishedSteps {
    private var shown: Set<String> = []

    /// Whether this step is done now, and was last shown as not done.
    func hasJustFinished(_ todo: AgentTodo) -> Bool {
        todo.status == .completed && shown.contains(todo.content)
    }

    /// Call once the step is on screen.
    func note(_ todo: AgentTodo) {
        if todo.status == .completed {
            shown.remove(todo.content)
        } else {
            shown.insert(todo.content)
        }
    }
}

extension EnvironmentValues {
    @Entry var unfinishedSteps: UnfinishedSteps?
}

/// The agent's task list, one step to a line, straight in the conversation. Each step's mark
/// says how far it's got.
struct TaskListView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.unfinishedSteps) private var unfinishedSteps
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
            mark(todo)
                .font(.system(size: 14, weight: todo.status == .inProgress ? .semibold : .regular))
                .foregroundStyle(todo.status == .inProgress ? Color.primary : Color.mayuTertiary)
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
        .onChange(of: todo, initial: true) { unfinishedSteps?.note(todo) }
    }

    @ViewBuilder
    private func mark(_ todo: AgentTodo) -> some View {
        switch todo.status {
        case .completed:
            DrawnMark(
                "checkmark.circle.fill",
                circle: "circle.fill",
                draws: unfinishedSteps?.hasJustFinished(todo) == true,
                pops: true,
                delay: 0.1
            )
        case .inProgress:
            Image(systemName: "ellipsis.circle")
                .symbolEffect(.pulse, isActive: content.isWorking && !reduceMotion)
        case .pending:
            Image(systemName: "circle.dashed")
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
