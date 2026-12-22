import AppKit
import SwiftUI

/// The chat's details, as a card beside the conversation: the project and its uncommitted
/// changes, what the agent may use, how full the context window is, what the agent made, and
/// what it's doing.
struct ChatDetailsPanel: View {
    let projectName: String?
    let projectPath: String?
    let hasInstructions: Bool
    @Binding var allowsCommands: Bool
    /// The message being written, which takes up some of the context window too.
    let draft: ComposerDraft
    /// Without the message being written.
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
        /// Opens one of the project's panels, such as Changes to review and commit.
        let openPanel: (ProjectPanel) -> Void
    }

    @AppStorage("mayu.details.contextExpanded.v1") private var isContextExpanded = false
    @AppStorage("mayu.details.outputsExpanded.v1") private var isOutputsExpanded = true
    @State private var showsAllOutputs = false
    @State private var projectMenu = PopUpMenuAnchor()
    /// Keeps the project row highlighted while its menu is open.
    @State private var isProjectMenuOpen = false

    /// Outputs listed before "Show all".
    private static let outputsShown = 6
    private static let topInset: CGFloat = 8
    private static let edgeInset: CGFloat = 10

    var body: some View {
        // The card is only as tall as what's in it, and scrolls once it reaches the bottom.
        GeometryReader { proxy in
            FittingScrollView(maxHeight: proxy.size.height - Self.topInset - Self.edgeInset) {
                sections
            }
            .scrollIndicators(.automatic)
            .detailsCard()
            .padding(.top, Self.topInset)
            .padding(.trailing, Self.edgeInset)
            .padding(.leading, 2)
        }
    }

    private var sections: some View {
        VStack(alignment: .leading, spacing: 0) {
            // A chat without a project has no project to show.
            if let projectName, let projectPath, let changes {
                projectSection(name: projectName, path: projectPath, changes: changes)
                CardDivider()
            }

            agentSection

            CardDivider()
            DraftObserver(draft: draft) { _ in
                contextSection(context.including(draft: draft.text))
            }

            // Nothing to list until the agent has made something.
            if !outputs.isEmpty {
                CardDivider()
                outputsSection
            }

            // Only while something runs. Once it's done, the conversation has the results.
            if let taskList, taskList.isActive {
                CardDivider()
                TasksSection(list: taskList) {
                    actions.openPanel(.tasks)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    // MARK: - Project

    /// The project, its branch, and how much has changed since the last commit. Clicking it
    /// lists what can be done with the project.
    private func projectSection(name: String, path: String, changes: ProjectChangesSnapshot) -> some View {
        let isRepository = changes.errorMessage == nil

        return VStack(alignment: .leading, spacing: 2) {
            DetailsHeading(title: isRepository ? "Changes" : "Project")

            Button {
                showProjectMenu(path: path, changes: changes)
            } label: {
                DetailsRow(systemImage: isRepository ? "arrow.triangle.branch" : "folder") {
                    Text(name)
                        .layoutPriority(1)

                    if let branch = changes.branch, !branch.isEmpty {
                        Text(" · ")
                            .foregroundStyle(Color.mayuTertiary)
                        Text(branch)
                    }
                } trailing: {
                    if changes.hasChanges {
                        ChangeCounts(
                            additions: changes.additions,
                            deletions: changes.deletions,
                            isCompact: true,
                            fontSize: 12.5
                        )
                        .layoutPriority(2)
                    } else if isRepository, changes.projectPath != nil {
                        Text("No changes")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.mayuTertiary)
                            .fixedSize()
                    }
                }
            }
            .buttonStyle(DetailsRowButtonStyle(isActive: isProjectMenuOpen))
            .background(PopUpMenuAnchorView(anchor: projectMenu))
            .help(projectHelp(path: path, changes: changes))
            .accessibilityLabel(name)
            .accessibilityValue(projectAccessibilityValue(changes))
        }
    }

    /// What can be done with the project, beside the card like a menu from the row.
    private func showProjectMenu(path: String, changes: ProjectChangesSnapshot) {
        let items: [PopUpMenuItem] = [
            .action("Review and Commit", systemImage: "plus.forwardslash.minus", isEnabled: changes.hasChanges) {
                actions.openPanel(.changes)
            },
            .separator,
            .action("Browse Files", systemImage: "folder") {
                actions.openPanel(.files)
            },
            .action("Open Terminal", systemImage: "apple.terminal") {
                actions.openPanel(.terminal)
            },
            .separator,
            .action("Show in Finder", systemImage: "arrow.up.forward.app") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            },
            .action("Copy Path", systemImage: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(path, forType: .string)
            }
        ]

        isProjectMenuOpen = true

        // On the next turn of the run loop, so the row is drawn highlighted before the menu
        // takes over until it closes.
        Task { @MainActor in
            // Out past the card's edge: the row is inset 14 points, plus a gap.
            projectMenu.show(items, placement: .leading(gap: 14 + 8))
            isProjectMenuOpen = false
        }
    }

    private func projectHelp(path: String, changes: ProjectChangesSnapshot) -> String {
        let place = Self.displayPath(path)

        guard changes.errorMessage == nil else {
            return "\(place) isn’t a Git repository"
        }

        return changes.hasChanges
            ? "\(place) · \(changes.fileCountDescription) changed. Click to review and commit (⇧⌘G)."
            : place
    }

    private func projectAccessibilityValue(_ changes: ProjectChangesSnapshot) -> String {
        let branch = changes.branch.map { "Branch \($0)" }
        let counts = changes.hasChanges
            ? "\(changes.additions) lines added, \(changes.deletions) removed"
            : nil
        return [branch, counts].compactMap(\.self).joined(separator: ", ")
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

    // MARK: - Agent

    /// What the agent works from and what it may do. The model is already under the message
    /// box, so it isn't repeated here.
    private var agentSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            DetailsHeading(title: "Agent")

            Button(action: actions.openInstructions) {
                DetailsRow(systemImage: "text.document") {
                    Text("Instructions")
                } trailing: {
                    Text(hasInstructions ? "Edit" : "Add")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color.mayuSecondary)
                }
            }
            .buttonStyle(DetailsRowButtonStyle())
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

    // MARK: - Context

    private func contextSection(_ context: ContextBreakdown) -> some View {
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

                Text(contextNote(context))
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

    private func contextNote(_ context: ContextBreakdown) -> String {
        let full = "When it’s full, the oldest messages are left out. Summarizing keeps what matters in less space."

        return context.overhead == nil
            ? "Instructions, project files and tools are counted once you send a message. " + full
            : full
    }

    private func percent(_ fraction: Double) -> String {
        ContextStatus.percent(fraction)
    }

    // MARK: - Outputs

    private var outputsSection: some View {
        // Newest first.
        let newest = Array(outputs.reversed())
        let shown = showsAllOutputs ? newest : Array(newest.prefix(Self.outputsShown))

        return VStack(alignment: .leading, spacing: 2) {
            DetailsDisclosure(title: "Outputs", isExpanded: $isOutputsExpanded) {
                Text("\(outputs.count)")
                    .monospacedDigit()
                    .foregroundStyle(Color.mayuTertiary)
            }

            if isOutputsExpanded {
                ForEach(shown) { output in
                    Button {
                        actions.openOutput(output)
                    } label: {
                        HStack(spacing: 10) {
                            OutputThumbnail(output: output, size: 18)

                            Text(output.name)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            Spacer(minLength: 8)

                            if case .file(_, _, true) = output.kind {
                                Text("New")
                                    .font(.mayuCaption)
                                    .foregroundStyle(Color.mayuTertiary)
                            }
                        }
                        .font(.system(size: 13.5))
                        .frame(minHeight: 30)
                        .contentShape(.rect)
                    }
                    .buttonStyle(DetailsRowButtonStyle())
                    .help(help(for: output))
                }

                if outputs.count > Self.outputsShown {
                    Button(showsAllOutputs ? "Show fewer" : "Show all \(outputs.count)") {
                        withAnimation(.mayuSmooth) {
                            showsAllOutputs.toggle()
                        }
                    }
                    .buttonStyle(.mayuText)
                    .font(.system(size: 12.5))
                    .padding(.leading, 28)
                    .frame(height: 26)
                }
            }
        }
    }

    private func help(for output: ChatOutput) -> String {
        switch output.kind {
        case .file(let path, _, _):
            let relative = projectPath.map { ProjectFileAccess.relativePath(path, projectRoot: $0) } ?? path
            return "Review the latest change to \(relative)"
        case .picture:
            return "Open in Preview"
        case .document(let attachment):
            return "Open \(attachment.name)"
        }
    }
}

// MARK: - Pieces

private extension View {
    /// A raised card on the canvas, like the message box.
    func detailsCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)

        return background(Color.mayuRaised, in: shape)
            .clipShape(shape)
            .overlay { shape.strokeBorder(Color.mayuHairline) }
            .shadow(color: .black.opacity(0.10), radius: 12, y: 4)
    }
}

private struct CardDivider: View {
    var body: some View {
        Hairline()
            .padding(.vertical, 10)
    }
}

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
            withAnimation(.mayuSmooth) {
                isExpanded.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                Text(title)
                DisclosureChevron(isExpanded: isExpanded)
                Spacer(minLength: 8)
                summary
            }
            .font(.system(size: 13, weight: .medium))
            .frame(height: 26)
        }
        .buttonStyle(.mayuText)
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

/// A row that does something when clicked, with a light background under the pointer.
private struct DetailsRowButtonStyle: ButtonStyle {
    /// Highlighted whatever the pointer does, such as while its menu is open.
    var isActive = false

    func makeBody(configuration: Configuration) -> some View {
        HoverRow(configuration: configuration, isActive: isActive)
    }

    private struct HoverRow: View {
        let configuration: Configuration
        let isActive: Bool
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .padding(.horizontal, 8)
                .background {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(
                            isActive
                                ? Color.mayuFillStrong
                                : (isHovered || configuration.isPressed ? Color.mayuFill : .clear)
                        )
                }
                .padding(.horizontal, -8)
                .contentShape(.rect)
                .onHover { isHovered = $0 }
                .animation(.mayuQuick, value: isHovered)
        }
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
        // Set aside, not used, so it's gray like the free space but darker.
        case .reply: return Color.mayuTertiary.opacity(0.5)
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

// MARK: - Output thumbnail

/// A picture the agent drew, small, or the icon of a file it wrote.
struct OutputThumbnail: View {
    let output: ChatOutput
    var size: CGFloat = 18

    var body: some View {
        Group {
            switch output.kind {
            case .picture(let attachment):
                PictureCopyView(attachment: attachment, copy: .icon) { image in
                    if let image {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: size, height: size)
                            .clipShape(.rect(cornerRadius: size * 0.24, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                                    .strokeBorder(Color.mayuHairline)
                            }
                    } else {
                        symbol("photo")
                    }
                }
            case .file(let path, _, _):
                symbol(FileIcon.symbol(forFileNamed: (path as NSString).lastPathComponent))
            case .document(let attachment):
                symbol(DocumentFiles.symbol(of: attachment) == "doc" ? "doc.richtext" : DocumentFiles.symbol(of: attachment))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 13))
            .foregroundStyle(Color.mayuSecondary)
    }
}
