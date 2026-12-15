import SwiftUI

/// What the project panel shows on a new tab: the panels that can be opened, then the
/// chat's latest tasks.
struct NewTabPage: View {
    let panels: [ProjectPanel]
    let changes: ProjectChangesSnapshot
    let taskList: ChatTaskList
    let open: (ProjectPanel) -> Void

    /// Finished tasks listed under the panels.
    private static let recentCount = 4

    /// While the agent works, what's running and what has finished since the message it's
    /// answering. Otherwise the last that finished, until they're cleared.
    private var recentTasks: [RecentTask] {
        let tasks = taskList.tasks
        let isWorking = !tasks.running.isEmpty
        let finished = isWorking ? tasks.finishedThisTurn : Array(tasks.finished.prefix(Self.recentCount))

        return tasks.running.map(RecentTask.running) + finished.map(RecentTask.finished)
    }

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Open")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.mayuSecondary)
                        .frame(height: 22, alignment: .leading)
                        .accessibilityAddTraits(.isHeader)

                    VStack(spacing: 8) {
                        ForEach(panels) { panel in
                            OpenTile(panel: panel, changes: changes, tasks: taskList.tasks) {
                                open(panel)
                            }
                        }
                    }

                    let recent = recentTasks

                    if panels.contains(.tasks), !recent.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(recent) { task in
                                RecentTaskRow(task: task) {
                                    open(.tasks)
                                }
                            }
                        }
                        .padding(.top, 6)
                    }
                }
                .frame(maxWidth: 560)
                .padding(.horizontal, 20)
                // Sits a little way down, like a new tab in a browser, but not on a short panel.
                .padding(.top, min(max(proxy.size.height * 0.14, 24), 140))
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

/// A panel to open: its icon and name, then how much has changed, what's running, or its
/// shortcut.
private struct OpenTile: View {
    let panel: ProjectPanel
    let changes: ProjectChangesSnapshot
    let tasks: ChatTasks
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: panel.systemImage)
                    .font(.system(size: 15))
                    .foregroundStyle(isHovered ? Color.primary : Color.mayuSecondary)
                    .frame(width: 20)

                Text(panel.rawValue)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)

                Spacer(minLength: 8)

                // Changes says how much has changed, and Tasks what's running. The others
                // show their shortcut under the pointer.
                if panel == .changes, changes.hasChanges {
                    ChangeCounts(additions: changes.additions, deletions: changes.deletions, isCompact: true)
                } else if panel == .tasks, !tasks.running.isEmpty {
                    HStack(spacing: 6) {
                        InlineSpinner()
                        Text("\(tasks.running.count) running")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.mayuSecondary)
                    }
                } else if let keys = panel.keys {
                    Text(keys)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color.mayuTertiary)
                        .opacity(isHovered ? 1 : 0)
                }
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isHovered ? Color.mayuFillStrong : Color.mayuFill)
            }
            .contentShape(.rect(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.mayuQuick, value: isHovered)
        .help(panel.help)
    }
}

/// A task under the panels: running, or finished.
private enum RecentTask: Identifiable {
    case running(ChatTasks.Running)
    case finished(ChatTasks.Finished)

    var id: String {
        switch self {
        case .running(let task): return "running-" + task.id
        case .finished(let task): return "finished-" + task.id
        }
    }
}

/// One line for a task: how it's going, what it is, and how long it took or has taken.
private struct RecentTaskRow: View {
    let task: RecentTask
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                status
                    .frame(width: 20)

                Text(title)
                    .font(isCommand ? .mayuCodeSmall : .system(size: 13))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 8)

                trailing
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 34)
            .background {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isHovered ? Color.mayuFill : .clear)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Show in Background tasks")
    }

    private var title: String {
        switch task {
        case .running(let task): return task.title
        case .finished(let task): return task.title
        }
    }

    private var isCommand: Bool {
        switch task {
        case .running(let task): return task.kind == .command
        case .finished(let task): return task.kind == .command
        }
    }

    @ViewBuilder
    private var status: some View {
        switch task {
        case .running:
            InlineSpinner()
        case .finished(let task):
            Image(systemName: task.status == .failed ? "xmark.circle" : "checkmark.circle")
                .font(.system(size: 13))
                .foregroundStyle(task.status == .failed ? Color.mayuRemoved : Color.mayuTertiary)
        }
    }

    @ViewBuilder
    private var trailing: some View {
        switch task {
        case .running(let task):
            if let startedAt = task.startedAt {
                // Counts up while it runs.
                TimelineView(.periodic(from: startedAt, by: 1)) { context in
                    Text(ElapsedTime.text(from: startedAt, to: context.date))
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundStyle(Color.mayuTertiary)
                        .fixedSize()
                }
            }
        case .finished(let task):
            if let label = task.status.label {
                Text(label)
                    .font(.system(size: 12))
                    .foregroundStyle(task.status == .failed ? Color.mayuRemoved : Color.mayuTertiary)
                    .fixedSize()
            } else if let duration = task.duration {
                Text(duration)
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(Color.mayuTertiary)
                    .fixedSize()
            }
        }
    }
}
