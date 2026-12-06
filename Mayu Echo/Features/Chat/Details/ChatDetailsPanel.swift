import AppKit
import SwiftData
import SwiftUI

/// The chat's details beside the conversation: the project it works in, how
/// full the context window is, what the agent made, and the project's uncommitted changes.
struct ChatDetailsPanel: View {
    let projectName: String?
    let projectPath: String?
    let branch: String?
    let hasInstructions: Bool
    @Binding var allowsCommands: Bool
    let context: ContextBreakdown
    let canSummarize: Bool
    let outputs: [ChatOutput]
    /// Nil outside a project.
    let changes: ProjectChangesSnapshot?
    /// What this chat's agent is doing.
    var taskList: ChatTaskList?
    let actions: Actions

    struct Actions {
        let openInstructions: () -> Void
        let summarize: () -> Void
        let openOutput: (ChatOutput) -> Void
        let reviewChanges: () -> Void
    }

    @AppStorage("mayu.details.contextExpanded.v1") private var isContextExpanded = false
    @AppStorage("mayu.details.outputsExpanded.v1") private var isOutputsExpanded = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                // A chat without a project has no environment to show.
                if let projectName, let projectPath {
                    environment(projectName: projectName, projectPath: projectPath)
                    DetailsDivider()
                }

                contextSection

                DetailsDivider()
                outputsSection

                if let changes {
                    DetailsDivider()
                    changesSection(changes)
                }

                if let taskList {
                    DetailsDivider()
                    TasksSection(list: taskList)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 20)
        }
        .scrollIndicators(.automatic)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: - Environment

    /// The model is already under the message box, so it isn't repeated here.
    private func environment(projectName: String, projectPath: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            DetailsHeading(title: "Environment")

            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: projectPath)])
            } label: {
                DetailsRow(systemImage: "folder") {
                    Text(projectName)
                        .layoutPriority(1)
                    Text(" · \(Self.displayPath(projectPath))")
                        .foregroundStyle(Color.mayuSecondary)
                }
            }
            .buttonStyle(DetailsRowButtonStyle())
            .help("Show \(projectName) in Finder")

            if let branch {
                DetailsRow(systemImage: "arrow.triangle.branch") {
                    Text(branch)
                }
                .help("The project’s Git branch")
            }

            DetailsRow(systemImage: "text.document") {
                Text("Instructions")
            } trailing: {
                DetailsLink(title: hasInstructions ? "Edit" : "Add", action: actions.openInstructions)
            }
            .help("Your instructions for every chat. A project can also have an AGENTS.md file.")

            DetailsRow(systemImage: "terminal") {
                Text("Terminal commands")
            } trailing: {
                Toggle("Terminal commands", isOn: $allowsCommands)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
            }
            .help("Let the agent suggest terminal commands. Each one still asks first unless Settings allow it.")
        }
    }

    /// The path with the home folder shortened to ~. The sandbox's home is the app's
    /// container, so the real one comes from the user database.
    static func displayPath(_ path: String) -> String {
        guard let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else {
            return path
        }

        let home = String(cString: directory)
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    // MARK: - Context

    private var contextSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            DetailsDisclosure(title: "Context", isExpanded: $isContextExpanded) {
                if !isContextExpanded {
                    HStack(spacing: 8) {
                        Text(percent(context.fraction))
                            .monospacedDigit()
                            .foregroundStyle(Color.mayuSecondary)
                        ContextMeter(fraction: context.fraction)
                            .frame(width: 26, height: 5)
                    }
                }
            }

            if isContextExpanded {
                HStack(alignment: .firstTextBaseline) {
                    Text("\(percent(context.fraction)) used")
                    Spacer(minLength: 8)
                    Text("\(ContextBreakdown.shortCount(context.used)) / \(ContextBreakdown.shortCount(context.contextLength))")
                        .monospacedDigit()
                        .foregroundStyle(Color.mayuSecondary)
                }
                .font(.system(size: 13))

                ContextBar(breakdown: context)
                    .frame(height: 5)
                    .padding(.bottom, 6)

                ForEach(context.parts) { part in
                    HStack(spacing: 9) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(ContextBar.color(for: part))
                            .frame(width: 9, height: 9)

                        Text(part.rawValue)
                            .lineLimit(1)

                        Spacer(minLength: 8)

                        Text(ContextBreakdown.shortCount(context.tokens(for: part)))
                            .monospacedDigit()
                            .foregroundStyle(Color.mayuSecondary)

                        Text(percent(context.fraction(for: part)))
                            .monospacedDigit()
                            .foregroundStyle(Color.mayuSecondary)
                            .frame(width: 44, alignment: .trailing)
                    }
                    .font(.system(size: 12.5))
                    .frame(height: 22)
                }

                Text(contextNote)
                    .font(.mayuCaption)
                    .foregroundStyle(Color.mayuSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)

                Button("Summarize to Free Up Space", action: actions.summarize)
                    .buttonStyle(.mayuSecondary)
                    .disabled(!canSummarize)
                    .padding(.top, 2)
            }
        }
    }

    private var contextNote: String {
        let full = "When it’s full, the oldest messages are left out. Summarizing keeps what matters in less space."

        return context.overhead == nil
            ? "Instructions, project files and tools are counted once you send a message. " + full
            : full
    }

    private func percent(_ fraction: Double) -> String {
        fraction.formatted(.percent.precision(.fractionLength(fraction > 0 && fraction < 0.01 ? 1 : 0)))
    }

    // MARK: - Outputs

    private var outputsSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            DetailsDisclosure(title: "Outputs", isExpanded: $isOutputsExpanded) {
                if !isOutputsExpanded, !outputs.isEmpty {
                    Text("\(outputs.count)")
                        .monospacedDigit()
                        .foregroundStyle(Color.mayuSecondary)
                }
            }

            if isOutputsExpanded {
                if outputs.isEmpty {
                    Text("Files the agent writes and pictures it draws show up here.")
                        .font(.mayuCaption)
                        .foregroundStyle(Color.mayuSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 4)
                }

                ForEach(outputs) { output in
                    Button {
                        actions.openOutput(output)
                    } label: {
                        DetailsRow(systemImage: icon(for: output)) {
                            Text(output.name)
                        } trailing: {
                            if case .file(_, _, true) = output.kind {
                                Text("New")
                                    .font(.mayuCaption)
                                    .foregroundStyle(Color.mayuSecondary)
                            }
                        }
                    }
                    .buttonStyle(DetailsRowButtonStyle())
                    .help(help(for: output))
                }
            }
        }
    }

    private func icon(for output: ChatOutput) -> String {
        switch output.kind {
        case .file: return "text.document"
        case .picture: return "photo"
        }
    }

    private func help(for output: ChatOutput) -> String {
        switch output.kind {
        case .file(let path, _, _):
            let relative = projectPath.map { ProjectFileAccess.relativePath(path, projectRoot: $0) } ?? path
            return "Review the latest change to \(relative)"
        case .picture:
            return "Open in Preview"
        }
    }

    // MARK: - Changes

    private func changesSection(_ changes: ProjectChangesSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            DetailsHeading(title: "Changes")

            if changes.hasChanges {
                Button(action: actions.reviewChanges) {
                    DetailsRow(systemImage: "plus.forwardslash.minus") {
                        ChangeCounts(additions: changes.additions, deletions: changes.deletions, isCompact: true)
                            .fixedSize()
                            .layoutPriority(1)
                        Text(" · \(changes.changeCount) \(changes.changeCount == 1 ? "file" : "files")")
                            .foregroundStyle(Color.mayuSecondary)
                            .fixedSize()
                    } trailing: {
                        Text("Review")
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 9)
                            .frame(height: 24)
                            .background(Color.mayuFill, in: .rect(cornerRadius: MayuMetrics.smallRadius))
                    }
                }
                .buttonStyle(DetailsRowButtonStyle())
                .help("Review and commit the uncommitted changes (⇧⌘G)")
            } else {
                DetailsRow(systemImage: "checkmark.circle") {
                    Text(changes.errorMessage == nil ? "No uncommitted changes" : "Not a Git repository")
                        .foregroundStyle(Color.mayuSecondary)
                }
            }
        }
    }
}

// MARK: - Pieces

private struct DetailsHeading: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(Color.mayuSecondary)
            .frame(height: 26, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A heading that opens and closes its section. What it shows when closed goes at the end.
private struct DetailsDisclosure<Summary: View>: View {
    let title: String
    @Binding var isExpanded: Bool
    @ViewBuilder let summary: Summary

    var body: some View {
        Button {
            withAnimation(.easeOut(duration: 0.15)) {
                isExpanded.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .foregroundStyle(Color.mayuSecondary)
                DisclosureChevron(isExpanded: isExpanded)
                Spacer(minLength: 8)
                summary
            }
            .font(.system(size: 13, weight: .medium))
            .frame(height: 26)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
        .accessibilityAddTraits(.isHeader)
    }
}

private struct DetailsRow<Title: View, Trailing: View>: View {
    let systemImage: String
    @ViewBuilder let title: Title
    @ViewBuilder let trailing: Trailing

    init(systemImage: String, @ViewBuilder title: () -> Title, @ViewBuilder trailing: () -> Trailing) {
        self.systemImage = systemImage
        self.title = title()
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 13))
                .foregroundStyle(Color.mayuSecondary)
                .frame(width: 18)

            HStack(spacing: 0) {
                title
            }
            .lineLimit(1)
            .truncationMode(.middle)

            Spacer(minLength: 8)

            trailing
        }
        .font(.system(size: 13.5))
        .frame(minHeight: 30)
        .contentShape(.rect)
    }
}

extension DetailsRow where Trailing == EmptyView {
    init(systemImage: String, @ViewBuilder title: () -> Title) {
        self.init(systemImage: systemImage, title: title) { EmptyView() }
    }
}

/// A row that does something when clicked, with a light background under the pointer.
private struct DetailsRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HoverRow(configuration: configuration)
    }

    private struct HoverRow: View {
        let configuration: Configuration
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .padding(.horizontal, 6)
                .background {
                    RoundedRectangle(cornerRadius: MayuMetrics.smallRadius, style: .continuous)
                        .fill(isHovered || configuration.isPressed ? Color.mayuFill : .clear)
                }
                .padding(.horizontal, -6)
                .onHover { isHovered = $0 }
        }
    }
}

/// An action at the end of a row, underlined, such as "Save" and "Add".
private struct DetailsLink: View {
    let title: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: 13))
            .foregroundStyle(isHovered ? Color.primary : Color.mayuSecondary)
            .underline(isHovered)
            .onHover { isHovered = $0 }
    }
}

private struct DetailsDivider: View {
    var body: some View {
        Hairline()
            .padding(.vertical, 12)
    }
}

/// How full the context window is, as a short bar.
private struct ContextMeter: View {
    let fraction: Double

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.mayuFillStrong)
                Capsule()
                    .fill(fraction >= 0.85 ? Color.mayuCaution : ContextBar.color(for: .messages))
                    .frame(width: max(proxy.size.width * fraction, fraction > 0 ? 3 : 0))
            }
        }
        .accessibilityHidden(true)
    }
}

/// The context window split into its parts, in the same colours as the list under it.
private struct ContextBar: View {
    let breakdown: ContextBreakdown

    static func color(for part: ContextBreakdown.Part) -> Color {
        switch part {
        case .messages: return Color(nsColor: .systemBlue)
        case .instructions: return Color(nsColor: .systemOrange)
        case .tools: return Color(nsColor: .systemTeal)
        case .reply: return Color(nsColor: .systemPurple)
        case .free: return Color.mayuFillStrong
        }
    }

    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 1.5) {
                ForEach(breakdown.parts) { part in
                    let share = breakdown.fraction(for: part)

                    if share > 0 {
                        Rectangle()
                            .fill(Self.color(for: part))
                            .frame(width: max(proxy.size.width * share - 1.5, 2))
                    }
                }
            }
            .frame(width: proxy.size.width, alignment: .leading)
            .clipShape(Capsule())
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Pane picker

/// What the side panel offers before one is chosen: a list of panes.
struct PanePicker: View {
    let changes: ProjectChangesSnapshot
    let open: (ProjectPanel) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(ProjectPanel.allCases) { panel in
                Button {
                    open(panel)
                } label: {
                    DetailsRow(systemImage: panel.systemImage) {
                        Text(panel.rawValue)
                            .fixedSize()
                            .layoutPriority(1)

                        if panel == .changes, changes.hasChanges {
                            ChangeCounts(additions: changes.additions, deletions: changes.deletions, isCompact: true)
                                .padding(.leading, 8)
                        }
                    } trailing: {
                        Text(panel.keys)
                            .font(.system(size: 12))
                            .foregroundStyle(Color.mayuTertiary)
                    }
                    .padding(.horizontal, 10)
                }
                .buttonStyle(DetailsRowButtonStyle())
            }
        }
        .frame(width: 280)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
