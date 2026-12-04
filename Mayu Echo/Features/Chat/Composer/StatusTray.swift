import SwiftUI

/// Everything that needs attention, in one place attached to the top of the message box.
/// It's hidden when there's nothing to show.
struct StatusTray: View {
    @ObservedObject var viewModel: ChatSessionViewModel
    let changes: ProjectChangesSnapshot
    let reviewChanges: () -> Void
    let editQueuedPrompt: (QueuedPrompt) -> Void

    /// Lines the tray's bottom edge up with the straight part of the message box's top edge.
    private static let inset = MayuMetrics.panelRadius

    var body: some View {
        Group(subviews: rows) { rows in
            if !rows.isEmpty {
                let shape = UnevenRoundedRectangle(
                    topLeadingRadius: 14,
                    topTrailingRadius: 14,
                    style: .continuous
                )

                VStack(spacing: 0) {
                    ForEach(rows) { row in
                        if row.id != rows.first?.id {
                            Hairline()
                        }

                        row
                    }
                }
                .background(Color.mayuSurface, in: shape)
                .clipShape(shape)
                .overlay { shape.strokeBorder(Color.mayuHairline) }
                // Tucks the bottom line under the message box's own outline.
                .padding(.bottom, -1)
                .padding(.horizontal, Self.inset)
            }
        }
    }

    @ViewBuilder
    private var rows: some View {
        if let error = viewModel.turnError {
            TrayMessage(text: error, isError: true, dismiss: viewModel.dismissError) {
                Button("Try Again", action: viewModel.retry)
                    .buttonStyle(.mayuSecondary)
            }
        }

        if let notice = viewModel.notice {
            TrayMessage(text: notice, isError: false, dismiss: { viewModel.notice = nil }) {
                EmptyView()
            }
        }

        if viewModel.isCompacting {
            TrayRow {
                InlineSpinner()
                Text("Summarizing the conversation…")
                Spacer(minLength: 0)
            }
        }

        if let command = viewModel.liveCommand {
            LiveCommandRow(command: command, stop: viewModel.cancel)
        }

        // Once everything is done, the list goes away.
        if viewModel.todos.contains(where: { $0.status != .completed }) {
            TodoRow(todos: viewModel.todos, isGenerating: viewModel.isGenerating)
        }

        if viewModel.canBuildPlan {
            TrayRow {
                Image(systemName: "list.bullet.clipboard")
                    .foregroundStyle(Color.mayuSecondary)
                    .frame(width: 16)
                Text("Reply to change the plan, or build it when you’re ready.")
                    .foregroundStyle(Color.mayuSecondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button("Build", action: viewModel.buildPlan)
                    .buttonStyle(.mayuPrimary)
            }
        }

        if !viewModel.queuedPrompts.isEmpty {
            QueueRow(
                prompts: viewModel.queuedPrompts,
                isGenerating: viewModel.isGenerating,
                sendNow: viewModel.sendQueuedPromptNow,
                edit: editQueuedPrompt,
                remove: viewModel.removeQueuedPrompt
            )
        }

        if changes.hasChanges {
            TrayRow {
                Image(systemName: "plus.forwardslash.minus")
                    .foregroundStyle(Color.mayuSecondary)
                    .frame(width: 16)
                Text(changes.fileCountDescription)
                ChangeCounts(additions: changes.additions, deletions: changes.deletions)
                Spacer(minLength: 8)
                Button("Review", action: reviewChanges)
                    .buttonStyle(.mayuQuiet)
            }
        }
    }
}

private struct TrayRow<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 8) {
            content
        }
        .font(.mayuLabel)
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 5)
        .frame(minHeight: 38)
    }
}

private struct TrayMessage<Actions: View>: View {
    let text: String
    let isError: Bool
    let dismiss: () -> Void
    @ViewBuilder let actions: Actions

    var body: some View {
        TrayRow {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "info.circle")
                .foregroundStyle(isError ? Color.mayuRemoved : Color.mayuSecondary)
                .frame(width: 16)

            Text(text)
                .lineLimit(5)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 3)

            actions
            IconButton("Dismiss", systemImage: "xmark", size: 24, action: dismiss)
        }
    }
}

/// The agent's task list. Collapsed, it shows progress and the current step.
private struct TodoRow: View {
    let todos: [AgentTodo]
    let isGenerating: Bool
    @State private var isExpanded = false

    private var completedCount: Int {
        todos.count { $0.status == .completed }
    }

    private var currentStep: String {
        (todos.first { $0.status == .inProgress } ?? todos.first { $0.status == .pending })?.content ?? ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) {
                    isExpanded.toggle()
                }
            } label: {
                TrayRow {
                    ProgressRing(progress: Double(completedCount) / Double(max(todos.count, 1)))
                        .frame(width: 14, height: 14)
                        .frame(width: 16)

                    Text(isExpanded ? "Tasks" : currentStep)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    Text("\(completedCount) of \(todos.count)")
                        .foregroundStyle(Color.mayuSecondary)
                        .monospacedDigit()

                    DisclosureChevron(isExpanded: isExpanded)
                        .frame(width: 24)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Tasks, \(completedCount) of \(todos.count) done. Now: \(currentStep)")

            if isExpanded {
                FittingScrollView(maxHeight: 200) {
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(todos) { todo in
                            row(todo)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
                }
            }
        }
    }

    private func row(_ todo: AgentTodo) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol(for: todo.status))
                .font(.system(size: 12))
                .foregroundStyle(todo.status == .inProgress ? Color.primary : Color.mayuSecondary)
                .symbolEffect(.pulse, isActive: todo.status == .inProgress && isGenerating)
                .frame(width: 16)

            Text(todo.content)
                .font(.system(size: 13, weight: todo.status == .inProgress ? .medium : .regular))
                .foregroundStyle(todo.status == .completed ? Color.mayuSecondary : Color.primary)
                .strikethrough(todo.status == .completed)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func symbol(for status: AgentTodo.Status) -> String {
        switch status {
        case .completed: return "checkmark.circle.fill"
        case .inProgress: return "circle.dotted.circle"
        case .pending: return "circle"
        }
    }
}

private struct QueueRow: View {
    let prompts: [QueuedPrompt]
    let isGenerating: Bool
    let sendNow: (QueuedPrompt) -> Void
    let edit: (QueuedPrompt) -> Void
    let remove: (QueuedPrompt) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(prompts) { prompt in
                TrayRow {
                    Image(systemName: prompt.attachments.isEmpty ? "clock" : "paperclip")
                        .foregroundStyle(Color.mayuSecondary)
                        .frame(width: 16)

                    Text(prompt.text.isEmpty ? "Attachments" : prompt.text)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if prompt.id == prompts.first?.id {
                        Text(isGenerating ? "Next" : "Waiting")
                            .font(.mayuCaption)
                            .foregroundStyle(Color.mayuTertiary)
                    }

                    IconButton(
                        isGenerating ? "Stop the agent and send this now" : "Send now",
                        systemImage: "arrow.up",
                        size: 24
                    ) {
                        sendNow(prompt)
                    }
                    IconButton("Edit", systemImage: "pencil", size: 24) { edit(prompt) }
                    IconButton("Remove", systemImage: "xmark", size: 24) { remove(prompt) }
                }
            }
        }
    }
}

/// A running command and the latest part of its output.
private struct LiveCommandRow: View {
    let command: ChatSessionViewModel.LiveCommand
    let stop: () -> Void

    private static let bottomID = "live-command-bottom"

    var body: some View {
        VStack(spacing: 0) {
            TrayRow {
                InlineSpinner()

                Text(command.command)
                    .font(.mayuCodeText)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 8)

                Button("Stop", action: stop)
                    .buttonStyle(.mayuSecondary)
            }

            if !command.output.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(command.output)
                                .font(.mayuCodeSmall)
                                .lineSpacing(3)
                                .foregroundStyle(Color.mayuSecondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)

                            Color.clear
                                .frame(height: 1)
                                .id(Self.bottomID)
                        }
                    }
                    .frame(height: 120)
                    .background { Color.mayuCode }
                    .onAppear { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
                    .onChange(of: command.output) {
                        proxy.scrollTo(Self.bottomID, anchor: .bottom)
                    }
                }
            }
        }
    }
}

struct ProgressRing: View {
    let progress: Double
    var color = Color.primary

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.mayuFillStrong, lineWidth: 2)

            Circle()
                .trim(from: 0, to: min(max(progress, 0), 1))
                .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .padding(1)
        .accessibilityHidden(true)
    }
}
