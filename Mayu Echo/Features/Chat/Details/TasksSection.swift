import SwiftUI

/// What the Tasks section shows, and how to stop the work.
struct ChatTaskList {
    let tasks: ChatTasks
    /// Messages waiting to be sent when the agent finishes.
    let queuedCount: Int
    let stop: () -> Void
}

/// The selected chat's work, like Claude's background tasks: what's running, with its time
/// and a stop button, and the commands that finished. Each row opens to show more.
struct TasksSection: View {
    let list: ChatTaskList

    @State private var expandedIDs: Set<String> = []
    @State private var showsFinished = false

    private var tasks: ChatTasks { list.tasks }
    private static let finishedShown = 50

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Tasks")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.mayuSecondary)
                .frame(height: 26, alignment: .leading)
                .accessibilityAddTraits(.isHeader)

            if tasks.isEmpty, list.queuedCount == 0 {
                Text("When the agent works in this chat, it shows up here.")
                    .font(.mayuCaption)
                    .foregroundStyle(Color.mayuSecondary)
            }

            if !tasks.running.isEmpty {
                GroupLabel(title: "Running", count: tasks.running.count)

                VStack(spacing: 6) {
                    ForEach(tasks.running) { task in
                        RunningTaskCard(task: task, isExpanded: expansion(of: task.id), stop: list.stop)
                    }
                }
            }

            if list.queuedCount > 0 {
                Label(
                    list.queuedCount == 1 ? "1 message waiting" : "\(list.queuedCount) messages waiting",
                    systemImage: "clock"
                )
                .font(.system(size: 12))
                .foregroundStyle(Color.mayuTertiary)
                .padding(.leading, 2)
            }

            if !tasks.finished.isEmpty {
                finishedGroup
                    .padding(.top, tasks.running.isEmpty ? 0 : 6)
            }
        }
    }

    private var finishedGroup: some View {
        VStack(alignment: .leading, spacing: 2) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) {
                    showsFinished.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    DisclosureChevron(isExpanded: showsFinished)
                        .frame(width: 10)

                    Text("Finished")
                        .foregroundStyle(Color.mayuSecondary)

                    Text("\(tasks.finished.count)")
                        .foregroundStyle(Color.mayuTertiary)
                        .monospacedDigit()

                    if tasks.failedCount > 0 {
                        Text("·")
                            .foregroundStyle(Color.mayuTertiary)
                        Text("\(tasks.failedCount) failed")
                            .foregroundStyle(Color.mayuRemoved)
                    }

                    Spacer(minLength: 0)
                }
                .font(.system(size: 12.5))
                .frame(height: 24)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(showsFinished ? "Expanded" : "Collapsed")

            if showsFinished {
                ForEach(tasks.finished.prefix(Self.finishedShown)) { task in
                    FinishedTaskRow(task: task, isExpanded: expansion(of: task.id))
                }

                if tasks.finished.count > Self.finishedShown {
                    Text("and \(tasks.finished.count - Self.finishedShown) earlier")
                        .font(.mayuCaption)
                        .foregroundStyle(Color.mayuTertiary)
                        .padding(.leading, 16)
                }
            }
        }
    }

    private func expansion(of id: String) -> Binding<Bool> {
        Binding {
            expandedIDs.contains(id)
        } set: { isExpanded in
            withAnimation(.easeOut(duration: 0.15)) {
                if isExpanded {
                    expandedIDs.insert(id)
                } else {
                    expandedIDs.remove(id)
                }
            }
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
        .font(.system(size: 12.5))
        .accessibilityElement(children: .combine)
    }
}

private struct RunningTaskCard: View {
    let task: ChatTasks.Running
    @Binding var isExpanded: Bool
    let stop: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Button {
                    isExpanded.toggle()
                } label: {
                    HStack(spacing: 8) {
                        DisclosureChevron(isExpanded: isExpanded)
                            .frame(width: 10)

                        Text(task.title)
                            .font(task.kind == .command ? .mayuCodeSmall : .system(size: 13))
                            .foregroundStyle(Color.mayuInk)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 6)

                        trailing
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(task.title)
                .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")

                IconButton("Stop", systemImage: "stop.fill", size: 22, action: stop)
            }
            .padding(.leading, 10)
            .padding(.trailing, 5)
            .frame(minHeight: 36)

            if isExpanded {
                Hairline()

                Group {
                    switch task.kind {
                    case .agent:
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(task.details.enumerated()), id: \.offset) { index, line in
                                Text(line)
                                    .font(.system(size: 12))
                                    .foregroundStyle(index == 0 && task.needsApproval ? Color.mayuCaution : Color.mayuSecondary)
                                    .lineLimit(2)
                            }
                        }
                    case .command:
                        CommandDetails(command: task.title, output: task.output ?? "", emptyText: "No output yet")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .transition(.opacity)
            }
        }
        .background(Color.mayuFill, in: .rect(cornerRadius: 8, style: .continuous))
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
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(Color.mayuTertiary)
                    .fixedSize()
            }
        }
    }
}

private struct FinishedTaskRow: View {
    let task: ChatTasks.Finished
    @Binding var isExpanded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 8) {
                    DisclosureChevron(isExpanded: isExpanded)
                        .frame(width: 10)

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
            .buttonStyle(.plain)
            .accessibilityLabel(task.title)
            .accessibilityValue([task.status.label, task.duration].compactMap(\.self).joined(separator: ", "))

            if isExpanded {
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
