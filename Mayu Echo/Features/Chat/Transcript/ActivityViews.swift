import SwiftUI

/// How a tool call turned out, worked out from its result text.
nonisolated enum ToolActivityStatus: Equatable, Sendable {
    case succeeded
    case rejected
    case cancelled
    case undone
    case failed

    init(message: LLMMessage) {
        let content = message.content

        if content.hasPrefix(ToolOutcome.rejectedPrefix) {
            self = .rejected
        } else if content == ToolOutcome.cancelledMessage
            || content.hasPrefix("Terminal command was stopped by the user") {
            self = .cancelled
        } else if content.hasPrefix("The user undid") {
            self = .undone
        } else if content.hasPrefix("Error")
            || content.hasPrefix("Terminal command was stopped because")
            || (content.hasPrefix("Terminal command finished")
                && !content.hasPrefix("Terminal command finished with exit code 0 ")) {
            self = .failed
        } else {
            self = .succeeded
        }
    }

    var label: String? {
        switch self {
        case .succeeded: return nil
        case .rejected: return "Rejected"
        case .cancelled: return "Stopped"
        case .undone: return "Undone"
        case .failed: return "Failed"
        }
    }
}

/// Steps the agent took in a row. A long list becomes a summary, and its numbers go up as the
/// agent works. File changes and failures always stay visible.
struct ActivityGroupView: View, Equatable {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let group: ActivityGroup
    /// The agent is still adding to this group.
    let isActive: Bool
    let pendingApprovalIDs: Set<String>
    /// The agent's task list, for the group it's working in. It goes above the step that's
    /// running, so what's happening now stays at the bottom.
    var taskList: TaskListContent?
    /// While helper agents are at work, how many haven't reported yet. Nil otherwise.
    var workingHelpers: Int?
    let openReview: (LLMMessage) -> Void
    let undoEdit: (LLMMessage) -> Void
    @State private var isExpanded = false

    var body: some View {
        let layout = ActivityLayout(
            group: group,
            isActive: isActive,
            isExpanded: isExpanded,
            pendingApprovalIDs: pendingApprovalIDs
        )
        let indent: CGFloat = layout.hasSummary ? 22 : 0
        // Only when it's shown: it reads every step's arguments, which hold whole files for edits.
        let summary = layout.hasSummary ? group.summary : ""

        VStack(alignment: .leading, spacing: 1) {
            if layout.hasSummary {
                Button {
                    withAnimation(.mayuSmooth) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "list.bullet")
                            .font(.system(size: 11.5))
                            .frame(width: 16)

                        Text(summary)
                            .font(.mayuLabel)
                            // Digits that are all the same width don't nudge the rest along.
                            .monospacedDigit()
                            .lineLimit(1)
                            .contentTransition(reduceMotion ? .identity : .numericText())

                        DisclosureChevron(isExpanded: isExpanded)
                    }
                    .frame(height: 26)
                }
                .buttonStyle(.mayuText)
                .accessibilityHint(isExpanded ? "Hides the steps" : "Shows every step")
            }

            // Steps that are done, then the task list, then the ones still to come.
            let firstLive = isActive && taskList != nil
                ? layout.steps.firstIndex { $0.result == nil } ?? layout.steps.endIndex
                : layout.steps.endIndex

            ForEach(layout.steps[..<firstLive]) { step in
                stepRow(step, indent: indent)
            }

            if let taskList {
                TaskListView(content: taskList)
                    .padding(.vertical, 8)
                    .transition(.opacity)
            }

            // What's happening now lines up with the task list above it, not with the
            // finished steps under the summary.
            let liveIndent = taskList == nil ? indent : 0

            ForEach(layout.steps[firstLive...]) { step in
                stepRow(step, indent: liveIndent)
            }

            if let current = layout.current {
                CurrentActivityRow(current: current, workingHelpers: workingHelpers)
                    .padding(.leading, liveIndent)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(reduceMotion ? nil : .mayuSmooth, value: summary)
    }

    private func stepRow(_ step: ActivityStep, indent: CGFloat) -> some View {
        ActivityRow(
            step: step,
            state: state(of: step),
            workingHelpers: workingHelpers,
            openReview: openReview,
            undoEdit: undoEdit
        )
        .padding(.leading, indent)
    }

    private func state(of step: ActivityStep) -> ActivityRow.State {
        if let result = step.result {
            return .finished(ToolActivityStatus(message: result))
        }

        guard isActive else {
            // For example, the app quit partway through.
            return .finished(.cancelled)
        }

        // If something earlier needs approval, the agent is waiting for that.
        let firstUnfinished = group.steps.first { $0.result == nil }
        return firstUnfinished?.id == step.id ? .running : .queued
    }
}

/// What the agent is doing now. The same row is used for every step, and for thinking, so
/// nothing appears or disappears in between.
private struct CurrentActivityRow: View {
    let current: ActivityLayout.Current
    var workingHelpers: Int?

    private var title: String {
        switch current {
        case .step(let step):
            if let title = ToolCallSummary.workingHelpersTitle(call: step.call, working: workingHelpers) {
                return title
            }

            return ToolCallSummary(call: step.call).activeTitle
                .trimmingCharacters(in: CharacterSet(charactersIn: "…"))
        case .thinking:
            return "Thinking"
        }
    }

    var body: some View {
        LiveStatusRow(title: title)
    }
}

/// A spinner, what the agent is doing, and for how long and how many tokens. Its spinner is in
/// the same column as the steps' and the task list's icons.
struct LiveStatusRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let title: String

    var body: some View {
        HStack(spacing: 7) {
            InlineSpinner()

            Text(title)
                .font(.mayuLabel)
                .foregroundStyle(Color.mayuSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .contentTransition(reduceMotion ? .identity : .opacity)

            TurnProgressLabel()
        }
        .frame(height: 26)
        .animation(reduceMotion ? nil : .mayuSmooth, value: title)
        .accessibilityElement(children: .combine)
    }
}

struct ActivityRow: View {
    enum State: Equatable {
        case queued
        case running
        case finished(ToolActivityStatus)
    }

    let step: ActivityStep
    let state: State
    var workingHelpers: Int?
    let openReview: (LLMMessage) -> Void
    let undoEdit: (LLMMessage) -> Void
    @SwiftUI.State private var isHovered = false
    @SwiftUI.State private var isExpanded = false
    @SwiftUI.State private var counts: LineDiff.Counts?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button(action: select) {
                    HStack(spacing: 7) {
                        icon
                            .font(.system(size: 11.5))
                            .foregroundStyle(isFailed ? Color.mayuRemoved : Color.mayuSecondary)
                            .frame(width: 16)

                        Text(title)
                            .font(.mayuLabel)
                            .foregroundStyle(step.isEdit || state == .running ? Color.primary : Color.mayuSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        if let counts {
                            ChangeCounts(additions: counts.additions, deletions: counts.deletions)
                        }

                        if let label {
                            Tag(text: label, color: isFailed ? .mayuRemoved : .mayuSecondary)
                        }

                        if step.result != nil {
                            DisclosureChevron(isExpanded: isExpanded)
                                .opacity(isHovered || isExpanded ? 1 : 0)
                        }
                    }
                    .frame(height: 26)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                // Not disabled, because that would fade the step the agent is working on.
                .allowsHitTesting(step.result != nil)
                // The title too: it's cut short in the middle when it's long.
                .help(step.isEdit ? "Review this change: \(title)" : (step.result == nil ? title : "Show the result: \(title)"))

                // A file the agent created has no earlier version to undo to. Restoring the
                // checkpoint removes it instead.
                if let result = step.result, step.isEdit, result.diffOriginalContent != nil {
                    IconButton("Undo this change", systemImage: "arrow.uturn.backward", size: 22) {
                        undoEdit(result)
                    }
                    .opacity(isHovered ? 1 : 0)
                }

                Spacer(minLength: 0)
            }
            .contentShape(.rect)
            .onHover { isHovered = $0 }

            if isExpanded, let result = step.result {
                Group {
                    if step.call.name == SubAgents.toolName {
                        // The helpers' reports are Markdown, like a reply.
                        FittingScrollView(maxHeight: 420) {
                            MarkdownView(text: result.content)
                                .padding(14)
                        }
                    } else {
                        CommandOutputView(text: result.content)
                    }
                }
                .mayuCard(fill: .mayuCode, radius: 10)
                .padding(.leading, 23)
                .padding(.bottom, 6)
            }
        }
        // The path is there once a change has been made, and gone again once it's undone.
        // Undoing one part of it changes what it proposed, so that counts again too.
        .task(id: ChangeKey(path: step.result?.diffPath, proposed: step.result?.diffProposedContent)) {
            await countChanges()
        }
    }

    private struct ChangeKey: Equatable {
        let path: String?
        let proposed: String?
    }

    private func select() {
        guard let result = step.result else {
            return
        }

        if step.isEdit {
            openReview(result)
        } else {
            withAnimation(.mayuQuick) {
                isExpanded.toggle()
            }
        }
    }

    private func countChanges() async {
        // A move changes no lines. A delete removes them all.
        guard let result = step.result, result.diffPath != nil, result.diffMovedFromPath == nil else {
            counts = nil
            return
        }

        let original = result.diffOriginalContent
        let proposed = result.diffProposedContent ?? ""

        counts = await Task.detached(priority: .utility) {
            LineDiff.counts(from: original, to: proposed)
        }.value
    }

    private var isFailed: Bool {
        state == .finished(.failed)
    }

    private var title: String {
        let summary = ToolCallSummary(call: step.call)

        // Don't say something is happening, or has happened, unless that's true. A step that's
        // waiting its turn hasn't started, and a rejected one never will.
        switch state {
        case .finished(.succeeded), .finished(.undone):
            // A picture names the model that drew it, which may not be the one first chosen.
            return ToolCallSummary.drawnTitle(call: step.call, result: step.result) ?? summary.title
        case .running:
            if let title = ToolCallSummary.workingHelpersTitle(call: step.call, working: workingHelpers) {
                return title
            }

            return summary.activeTitle.trimmingCharacters(in: CharacterSet(charactersIn: "…"))
        case .queued, .finished:
            return summary.requestTitle
        }
    }

    private var label: String? {
        switch state {
        case .finished(let status): return status.label
        case .queued, .running: return nil
        }
    }

    @ViewBuilder
    private var icon: some View {
        switch state {
        case .running: InlineSpinner()
        case .queued: Image(systemName: "circle.dotted")
        case .finished(.rejected), .finished(.cancelled): Image(systemName: "xmark")
        case .finished(.failed): Image(systemName: "exclamationmark.triangle")
        case .finished(.undone): Image(systemName: "arrow.uturn.backward")
        case .finished(.succeeded): Image(systemName: toolIcon)
        }
    }

    private var toolIcon: String {
        switch step.call.name {
        case "read_file": return "doc.text"
        case "list_directory": return "folder"
        case "find_files", "search_files", "semantic_search": return "magnifyingglass"
        case "edit_file", "str_replace": return "pencil"
        case "delete_file": return "trash"
        case "move_file": return "arrowshape.turn.up.right"
        case "run_terminal_command": return "terminal"
        case AgentTodoList.toolName: return "checklist"
        case UserQuestions.toolName: return "questionmark.bubble"
        case DocumentTools.toolName: return "doc.richtext"
        case WebAccess.searchToolName, WebAccess.fetchToolName: return "globe"
        case SubAgents.toolName: return "person.2"
        case ImageGeneration.toolName: return "photo"
        case BackgroundCommandTools.readToolName, BackgroundCommandTools.stopToolName: return "terminal"
        default:
            return ExternalToolSpec.isExternal(step.call.name) ? "puzzlepiece.extension" : "wrench.and.screwdriver"
        }
    }
}

// Compares only what it shows; see `UserMessageView`'s comparison.
extension ActivityGroupView {
    static func == (lhs: ActivityGroupView, rhs: ActivityGroupView) -> Bool {
        lhs.group == rhs.group
            && lhs.isActive == rhs.isActive
            && lhs.pendingApprovalIDs == rhs.pendingApprovalIDs
            && lhs.taskList == rhs.taskList
            && lhs.workingHelpers == rhs.workingHelpers
    }
}
