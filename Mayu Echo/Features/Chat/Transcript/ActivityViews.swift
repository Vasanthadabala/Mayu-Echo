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
                    withAnimation(.easeOut(duration: 0.15)) {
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
                    .foregroundStyle(Color.mayuSecondary)
                    .frame(height: 26)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityHint(isExpanded ? "Hides the steps" : "Shows every step")
            }

            ForEach(layout.steps) { step in
                ActivityRow(
                    step: step,
                    state: state(of: step),
                    openReview: openReview,
                    undoEdit: undoEdit
                )
                .padding(.leading, indent)
            }

            if let current = layout.current {
                CurrentActivityRow(current: current)
                    .padding(.leading, indent)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: summary)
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let current: ActivityLayout.Current

    private var title: String {
        switch current {
        case .step(let step):
            return ToolCallSummary(call: step.call).activeTitle
                .trimmingCharacters(in: CharacterSet(charactersIn: "…"))
        case .thinking:
            return "Thinking"
        }
    }

    var body: some View {
        HStack(spacing: 7) {
            InlineSpinner()
                .frame(width: 16)

            Text(title)
                .font(.mayuLabel)
                .foregroundStyle(Color.mayuSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .contentTransition(reduceMotion ? .identity : .opacity)

            TurnProgressLabel()
        }
        .frame(height: 26)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: title)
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
                .help(step.isEdit ? "Review this change" : (step.result == nil ? "" : "Show the result"))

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
                CommandOutputView(text: result.content)
                    .mayuCard(fill: .mayuCode, radius: 10)
                    .padding(.leading, 23)
                    .padding(.bottom, 6)
            }
        }
        .task(id: step.result?.diffProposedContent) { await countChanges() }
    }

    private func select() {
        guard let result = step.result else {
            return
        }

        if step.isEdit {
            openReview(result)
        } else {
            withAnimation(.easeOut(duration: 0.12)) {
                isExpanded.toggle()
            }
        }
    }

    private func countChanges() async {
        guard let result = step.result, let proposed = result.diffProposedContent else {
            counts = nil
            return
        }

        let original = result.diffOriginalContent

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
            return summary.title
        case .running:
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
        case "find_files", "search_files": return "magnifyingglass"
        case "edit_file", "str_replace": return "pencil"
        case "run_terminal_command": return "terminal"
        case AgentTodoList.toolName: return "checklist"
        default: return "wrench.and.screwdriver"
        }
    }
}

// Compares only what it shows; see `UserMessageView`'s comparison.
extension ActivityGroupView {
    static func == (lhs: ActivityGroupView, rhs: ActivityGroupView) -> Bool {
        lhs.group == rhs.group
            && lhs.isActive == rhs.isActive
            && lhs.pendingApprovalIDs == rhs.pendingApprovalIDs
    }
}
