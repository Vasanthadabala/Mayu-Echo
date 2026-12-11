import SwiftUI

/// What the Background tasks section shows, and how to stop the work.
struct ChatTaskList {
    let tasks: ChatTasks
    /// Messages waiting to be sent when the agent finishes.
    let queuedCount: Int
    /// Stops everything: the agent, its helpers and commands, and what runs in the background.
    let stop: () -> Void
    /// Stops one task. A background command stops on its own; anything else stops the agent.
    var stopTask: (ChatTasks.Running) -> Void = { _ in }

    /// Whether anything is running or waiting. The section is only shown then.
    var isActive: Bool {
        !tasks.running.isEmpty || queuedCount > 0
    }
}

/// What's running in the chat, like Claude's background tasks: one line each, with how long
/// it has taken and a stop button. Then what has finished since the message it's answering.
/// The heading opens the Background tasks panel, which lists everything.
struct TasksSection: View {
    let list: ChatTaskList
    let openPanel: () -> Void

    @State private var expandedIDs: Set<String> = []
    @State private var showsAll = false
    @State private var isHeadingHovered = false

    /// Rows shown before "Show more".
    private static let shownCount = 4

    private var tasks: ChatTasks { list.tasks }

    var body: some View {
        let running = showsAll ? tasks.running : Array(tasks.running.prefix(Self.shownCount))

        VStack(alignment: .leading, spacing: 2) {
            Button(action: openPanel) {
                Text("Background tasks")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isHeadingHovered ? Color.primary : Color.mayuSecondary)
                    .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .onHover { isHeadingHovered = $0 }
            .help("Show running and finished tasks in a tab")
            .accessibilityHint("Opens the Background tasks panel")
            .accessibilityAddTraits(.isHeader)

            ForEach(running) { task in
                BackgroundTaskRow(task: task, isExpanded: expansion(of: task.id, in: $expandedIDs), stop: { list.stopTask(task) })
            }

            if tasks.running.count > Self.shownCount {
                Button(showsAll ? "Show less" : "Show more") {
                    withAnimation(.mayuSmooth) {
                        showsAll.toggle()
                    }
                }
                .buttonStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(Color.mayuSecondary)
                .frame(height: 28)
            }

            QueuedLabel(count: list.queuedCount)
                .padding(.top, 4)

            if !tasks.finishedThisTurn.isEmpty {
                // Just the list here. The Background tasks panel opens each one.
                FinishedGroup(tasks: tasks.finishedThisTurn, expandedIDs: $expandedIDs, opensRows: false)
                    .padding(.top, 2)
            }
        }
    }
}

/// The chat's work, like Claude's background tasks: what's running, with its time and a stop
/// button, then what has finished. Each row opens to show more.
struct TasksPanel: View {
    let list: ChatTaskList

    @State private var expandedIDs: Set<String> = []

    private var tasks: ChatTasks { list.tasks }

    var body: some View {
        if tasks.isEmpty, list.queuedCount == 0 {
            ContentUnavailableView(
                "No background tasks",
                systemImage: ProjectPanel.tasks.systemImage,
                description: Text("When the agent works in this chat, what it runs shows up here.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                TasksPanelContent(list: list, expandedIDs: $expandedIDs)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

/// What the Background tasks panel lists: what's running, then what's waiting and what has
/// finished. Running and finished rows look alike, each opening to show more.
struct TasksPanelContent: View {
    let list: ChatTaskList
    @Binding var expandedIDs: Set<String>

    private var tasks: ChatTasks { list.tasks }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !tasks.running.isEmpty {
                HStack {
                    GroupLabel(title: "Running", count: tasks.running.count)

                    Spacer(minLength: 8)

                    StopAllButton(stop: list.stop)
                }

                VStack(alignment: .leading, spacing: 2) {
                    ForEach(tasks.running) { task in
                        BackgroundTaskRow(
                            task: task,
                            isExpanded: expansion(of: task.id, in: $expandedIDs),
                            isInPanel: true,
                            stop: { list.stopTask(task) }
                        )
                    }
                }
            }

            QueuedLabel(count: list.queuedCount)

            if !tasks.finished.isEmpty {
                FinishedGroup(tasks: tasks.finished, expandedIDs: $expandedIDs)
                    .padding(.top, tasks.running.isEmpty ? 0 : 14)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// "Finished 11 ›", which opens to list them.
private struct FinishedGroup: View {
    let tasks: [ChatTasks.Finished]
    @Binding var expandedIDs: Set<String>
    /// Whether each row opens to show its output or report. In the details card, they don't.
    var opensRows = true
    @State private var isExpanded = false

    private static let shownCount = 50

    private var failedCount: Int {
        tasks.count { $0.status == .failed }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Button {
                withAnimation(.mayuSmooth) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Text("Finished")
                        .foregroundStyle(Color.mayuSecondary)

                    Text("\(tasks.count)")
                        .foregroundStyle(Color.mayuTertiary)
                        .monospacedDigit()

                    DisclosureChevron(isExpanded: isExpanded)
                        .padding(.leading, 2)

                    if failedCount > 0 {
                        Text("·")
                            .foregroundStyle(Color.mayuTertiary)
                        Text("\(failedCount) failed")
                            .foregroundStyle(Color.mayuRemoved)
                    }

                    Spacer(minLength: 0)
                }
                .font(.system(size: 13))
                .frame(height: 26)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")

            if isExpanded {
                ForEach(tasks.prefix(Self.shownCount)) { task in
                    FinishedTaskRow(task: task, isExpanded: expansion(of: task.id, in: $expandedIDs), opens: opensRows)
                }

                if tasks.count > Self.shownCount {
                    Text("and \(tasks.count - Self.shownCount) earlier")
                        .font(.mayuCaption)
                        .foregroundStyle(Color.mayuTertiary)
                        .padding(.leading, opensRows ? 16 : 0)
                }
            }
        }
    }
}

/// Whether one task's row is open, kept in a set of the open ones.
@MainActor
private func expansion(of id: String, in expandedIDs: Binding<Set<String>>) -> Binding<Bool> {
    Binding {
        expandedIDs.wrappedValue.contains(id)
    } set: { isExpanded in
        withAnimation(.mayuSmooth) {
            if isExpanded {
                expandedIDs.wrappedValue.insert(id)
            } else {
                expandedIDs.wrappedValue.remove(id)
            }
        }
    }
}

/// "2 messages waiting", or nothing.
private struct QueuedLabel: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Label(count == 1 ? "1 message waiting" : "\(count) messages waiting", systemImage: "clock")
                .font(.system(size: 12))
                .foregroundStyle(Color.mayuTertiary)
                .padding(.leading, 2)
        }
    }
}

/// "Running 1".
private struct GroupLabel: View {
    let title: String
    let count: Int

    var body: some View {
        HStack(spacing: 5) {
            Text(title)
                .foregroundStyle(Color.mayuSecondary)
            Text("\(count)")
                .foregroundStyle(Color.mayuTertiary)
                .monospacedDigit()
        }
        .font(.system(size: 13))
        .padding(.leading, 2)
        .accessibilityElement(children: .combine)
    }
}

/// Stops the agent, along with the helpers and commands it started.
private struct StopAllButton: View {
    let stop: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button("Stop all tasks", action: stop)
            .buttonStyle(.plain)
            .font(.system(size: 13))
            .foregroundStyle(isHovered ? Color.primary : Color.mayuSecondary)
            .onHover { isHovered = $0 }
            .help("Stop the agent, its helpers and its commands (⌘.)")
    }
}

/// One piece of running work on a line: what it is, how long it has taken, and a stop button.
/// Clicking it shows what it's doing.
private struct BackgroundTaskRow: View {
    let task: ChatTasks.Running
    @Binding var isExpanded: Bool
    /// In the Background tasks panel, it looks like a finished row, with a chevron before its
    /// name. In the details card, it has an icon instead.
    var isInPanel = false
    let stop: () -> Void
    @State private var isHovered = false

    var body: some View {
        if isInPanel {
            panelRow
        } else {
            line
        }
    }

    private var line: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    isExpanded.toggle()
                } label: {
                    HStack(spacing: 9) {
                        BackgroundTaskIcon(kind: task.kind)
                        title
                        Spacer(minLength: 6)
                        trailing
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help(task.title)
                .accessibilityLabel(task.title)
                .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")

                stopButton
            }
            .padding(.leading, 6)
            .padding(.trailing, 2)
            .frame(minHeight: 30)
            .background(
                isHovered || isExpanded ? Color.mayuFill : .clear,
                in: .rect(cornerRadius: MayuMetrics.smallRadius, style: .continuous)
            )
            .padding(.horizontal, -6)
            .onHover { isHovered = $0 }
            .animation(.mayuQuick, value: isHovered)

            if isExpanded {
                details
                    // Under the title, past the icon.
                    .padding(.leading, 27)
                    .padding(.top, 4)
                    .padding(.bottom, 8)
                    .transition(.opacity)
            }
        }
    }

    private var panelRow: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    isExpanded.toggle()
                } label: {
                    HStack(spacing: 8) {
                        DisclosureChevron(isExpanded: isExpanded)
                            .frame(width: 10)

                        title

                        Spacer(minLength: 6)

                        trailing
                    }
                    .frame(minHeight: 26)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help(task.title)
                .accessibilityLabel(task.title)
                .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")

                stopButton
            }

            if isExpanded {
                details
                    .padding(10)
                    .background(Color.mayuFill, in: .rect(cornerRadius: 8, style: .continuous))
                    .padding(.leading, 18)
                    .padding(.bottom, 4)
                    .transition(.opacity)
            }
        }
    }

    private var title: some View {
        Text(task.title)
            .font(task.kind == .command ? .mayuCodeSmall : .system(size: isInPanel ? 12.5 : 13))
            .foregroundStyle(isInPanel ? Color.mayuInk : Color.primary)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private var stopButton: some View {
        IconButton(
            task.id.hasPrefix(ChatTasks.backgroundTaskPrefix) ? "Stop this command" : "Stop the agent's work (⌘.)",
            systemImage: "stop.fill",
            size: 20,
            action: stop
        )
    }

    @ViewBuilder
    private var details: some View {
        Group {
            switch task.kind {
            case .agent:
                VStack(alignment: .leading, spacing: 4) {
                    if task.details.isEmpty {
                        Text("No details yet")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.mayuTertiary)
                    }

                    ForEach(Array(task.details.enumerated()), id: \.offset) { index, line in
                        Text(line)
                            .font(.system(size: 12))
                            .foregroundStyle(index == 0 && task.needsApproval ? Color.mayuCaution : Color.mayuSecondary)
                            .lineLimit(2)
                    }
                }
            case .command:
                RunningCommandDetails(task: task)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var trailing: some View {
        if task.needsApproval {
            Text("Needs approval")
                .font(.system(size: 12))
                .foregroundStyle(Color.mayuCaution)
                .fixedSize()
        } else if let startedAt = task.startedAt {
            // Counts up while it runs.
            TimelineView(.periodic(from: startedAt, by: 1)) { context in
                Text(ElapsedTime.text(from: startedAt, to: context.date))
                    .font(.system(size: isInPanel ? 12 : 12.5))
                    .monospacedDigit()
                    .foregroundStyle(Color.mayuTertiary)
                    .fixedSize()
            }
        }
    }
}

/// A helper agent's mark, two diamonds, or a command's.
private struct BackgroundTaskIcon: View {
    let kind: ChatTasks.Running.Kind

    var body: some View {
        Group {
            switch kind {
            case .agent:
                ZStack {
                    Image(systemName: "rhombus")
                        .offset(x: -2.5)
                    Image(systemName: "rhombus")
                        .offset(x: 2.5)
                }
                .font(.system(size: 9.5, weight: .semibold))
            case .command:
                Image(systemName: "terminal")
                    .font(.system(size: 11.5))
            }
        }
        .foregroundStyle(Color.mayuSecondary)
        .frame(width: 18)
        .accessibilityHidden(true)
    }
}

private struct FinishedTaskRow: View {
    let task: ChatTasks.Finished
    @Binding var isExpanded: Bool
    /// Whether it opens to show the output or report, with a chevron before its name.
    var opens = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if opens {
                    Button {
                        isExpanded.toggle()
                    } label: {
                        line
                    }
                    .buttonStyle(.plain)
                } else {
                    line
                        .help(task.title)
                        .accessibilityElement(children: .ignore)
                }
            }
            .accessibilityLabel(task.title)
            .accessibilityValue([task.status.label, task.duration].compactMap(\.self).joined(separator: ", "))

            if opens, isExpanded {
                Group {
                    switch task.kind {
                    case .command:
                        CommandDetails(command: task.title, output: task.output, emptyText: "No output")
                    case .agent:
                        ReportDetails(report: task.output)
                    }
                }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.mayuFill, in: .rect(cornerRadius: 8, style: .continuous))
                    .padding(.leading, 18)
                    .padding(.bottom, 4)
                    .transition(.opacity)
            }
        }
    }

    /// Its name, then how it ended or how long it took.
    private var line: some View {
        HStack(spacing: 8) {
            if opens {
                DisclosureChevron(isExpanded: isExpanded)
                    .frame(width: 10)
            }

            Text(task.title)
                .font(task.kind == .command ? .mayuCodeSmall : .system(size: 12.5))
                .foregroundStyle(task.status == .succeeded ? Color.mayuInk : Color.mayuSecondary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 6)

            if let label = task.status.label {
                Text(label)
                    .foregroundStyle(task.status == .failed ? Color.mayuRemoved : Color.mayuTertiary)
                    .fixedSize()
            } else if let duration = task.duration {
                Text(duration)
                    .monospacedDigit()
                    .foregroundStyle(Color.mayuTertiary)
                    .fixedSize()
            }
        }
        .font(.system(size: 12))
        .frame(minHeight: 26)
        .contentShape(.rect)
    }
}

/// What a helper agent found, as it reported it.
private struct ReportDetails: View {
    let report: String

    private static let lineCount = 40

    var body: some View {
        let lines = report.split(separator: "\n", omittingEmptySubsequences: false)
        let shown = lines.count > Self.lineCount
            ? lines.prefix(Self.lineCount).joined(separator: "\n") + "\n…"
            : report

        Text(shown.isEmpty ? "No report" : shown)
            .font(.system(size: 12))
            .foregroundStyle(shown.isEmpty ? Color.mayuTertiary : Color.mayuSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }
}

/// The command and the end of what it printed.
/// A running command's output. The agent's command follows it from `LiveTurn`, so its output
/// arriving redraws only this, not the chat screen. Background commands bring their own.
private struct RunningCommandDetails: View {
    let task: ChatTasks.Running
    @Environment(LiveTurn.self) private var live: LiveTurn?

    var body: some View {
        let isAgentCommand = !task.id.hasPrefix(ChatTasks.backgroundTaskPrefix)
        let output = isAgentCommand ? live?.commandOutput ?? task.output : task.output

        CommandDetails(command: task.title, output: output ?? "", emptyText: "No output yet")
    }
}

private struct CommandDetails: View {
    let command: String
    let output: String
    let emptyText: String

    private static let lineCount = 14

    private var shownOutput: String {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = trimmed.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.count > Self.lineCount ? lines.suffix(Self.lineCount).joined(separator: "\n") : trimmed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("$ \(command)")
                .font(.mayuCodeSmall)
                .foregroundStyle(Color.mayuSecondary)
                .lineLimit(8)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            let shown = shownOutput

            if shown.isEmpty {
                Text(emptyText)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.mayuTertiary)
            } else {
                Text(shown)
                    .font(.mayuCodeSmall)
                    .foregroundStyle(Color.mayuSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }
}
