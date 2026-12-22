import SwiftUI

enum ProjectPanel: String, CaseIterable, Identifiable {
    case changes = "Changes"
    case files = "Files"
    case terminal = "Terminal"
    case tasks = "Background tasks"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .changes: return "plus.forwardslash.minus"
        case .files: return "folder"
        case .terminal: return "apple.terminal"
        case .tasks: return "rhombus"
        }
    }

    /// Nil for one without a shortcut.
    var keys: String? {
        switch self {
        case .changes: return "⇧⌘G"
        case .files: return "⇧⌘E"
        case .terminal: return "⌘J"
        case .tasks: return nil
        }
    }

    /// Its name, with its shortcut if it has one.
    var help: String {
        keys.map { "\(rawValue) (\($0))" } ?? rawValue
    }

    /// Only Background tasks works without a project.
    static func available(hasProject: Bool) -> [ProjectPanel] {
        hasProject ? allCases : [.tasks]
    }
}

/// The panel beside the conversation: uncommitted changes, project files, a terminal, the
/// chat's tasks, or a single edit. Each is a tab, and a new tab offers them. A chat without a
/// project only has Tasks.
struct ProjectInspector: View {
    /// Nil shows a new tab.
    @Binding var panel: ProjectPanel?
    /// The panels open as tabs, in the order they were opened.
    @Binding var openPanels: [ProjectPanel]
    @Binding var reviewedEdit: LLMMessage?
    /// Whether the panel takes the whole window, covering the conversation.
    @Binding var isExpanded: Bool
    /// Nil for a chat without a project.
    let projectPath: String?
    let bookmarkData: Data?
    @ObservedObject var changes: ProjectChangesViewModel
    let taskList: ChatTaskList
    let clearFinishedTasks: () -> Void
    /// Undoes one part of an edit the agent made, and keeps the rest.
    let undoPart: (LineDiff.Hunk, [LineDiff.Hunk], LLMMessage) -> Void
    /// Writes a commit message for a diff, or nil when the model is busy.
    let generateCommitMessage: ((String) async throws -> String)?
    /// Writes code in the file editor with the chat's model.
    let codeAssistant: CodeAssistant?
    let close: () -> Void

    /// Files is only built once it's first shown, since it reads the whole project.
    @State private var hasShownFiles = false
    @State private var hasShownTerminal = false
    /// The window keeps each project's terminal, so its shell carries on while this panel
    /// is hidden. The shell only starts once the terminal is shown, which needs a project.
    @EnvironmentObject private var terminals: TerminalSessions
    /// Likewise the commit message, the open file and the open folders.
    @EnvironmentObject private var panelStates: ProjectPanelStates

    init(
        panel: Binding<ProjectPanel?>,
        openPanels: Binding<[ProjectPanel]>,
        reviewedEdit: Binding<LLMMessage?>,
        isExpanded: Binding<Bool>,
        projectPath: String?,
        bookmarkData: Data?,
        changes: ProjectChangesViewModel,
        taskList: ChatTaskList,
        clearFinishedTasks: @escaping () -> Void,
        undoPart: @escaping (LineDiff.Hunk, [LineDiff.Hunk], LLMMessage) -> Void = { _, _, _ in },
        generateCommitMessage: ((String) async throws -> String)?,
        codeAssistant: CodeAssistant? = nil,
        close: @escaping () -> Void
    ) {
        _panel = panel
        _openPanels = openPanels
        _reviewedEdit = reviewedEdit
        _isExpanded = isExpanded
        self.projectPath = projectPath
        self.bookmarkData = bookmarkData
        self.changes = changes
        self.taskList = taskList
        self.clearFinishedTasks = clearFinishedTasks
        self.undoPart = undoPart
        self.generateCommitMessage = generateCommitMessage
        self.codeAssistant = codeAssistant
        self.close = close
    }

    private var availablePanels: [ProjectPanel] {
        ProjectPanel.available(hasProject: projectPath != nil)
    }

    /// The open tabs this chat can show. A chat without a project skips the project's tabs.
    private var shownTabs: [ProjectPanel] {
        openPanels.filter(availablePanels.contains)
    }

    var body: some View {
        // The tabs stay alive underneath an opened edit, and each tab stays alive while the
        // other is shown. Otherwise switching would throw away a half-written commit message,
        // the open folders, and the selected file.
        ZStack {
            tabs
                .modifier(Concealed(isConcealed: reviewedEdit != nil))

            if let reviewedEdit {
                EditReviewPanel(
                    edit: reviewedEdit,
                    projectPath: projectPath,
                    undoPart: undoPart
                ) {
                    self.reviewedEdit = nil
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onChange(of: panel, initial: true) {
            if panel == .files {
                hasShownFiles = true
            }

            if panel == .terminal {
                hasShownTerminal = true
            }

            releaseHiddenFocus()
        }
        .onChange(of: reviewedEdit?.id) { releaseHiddenFocus() }
    }

    /// Takes the keyboard away from an editor or terminal that was just hidden. Hiding a view
    /// doesn't, so what the user typed next went into a file, or a shell, they couldn't see.
    private func releaseHiddenFocus() {
        guard let window = NSApp.keyWindow,
              let view = window.firstResponder as? NSView else {
            return
        }

        let isTabHidden: Bool

        if view is ShellTerminalView {
            isTabHidden = panel != .terminal
        } else if view.enclosingScrollView?.documentView is CodeTextView {
            // The file's text, or its Find bar.
            isTabHidden = panel != .files
        } else {
            return
        }

        if isTabHidden || reviewedEdit != nil {
            window.makeFirstResponder(nil)
        }
    }

    private var tabs: some View {
        VStack(spacing: 0) {
            tabBar

            Hairline()

            ZStack {
                // Above the hidden panels, whose scroll views would otherwise take their clicks.
                if panel == nil {
                    NewTabPage(
                        panels: availablePanels,
                        changes: changes.snapshot,
                        taskList: taskList,
                        open: open
                    )
                    .background(Color.mayuSurface)
                    .zIndex(2)
                }

                if panel == .tasks {
                    TasksPanel(list: taskList)
                        .background(Color.mayuSurface)
                        .zIndex(2)
                }

                if let projectPath {
                    let state = panelStates.state(projectPath: projectPath)

                    ChangesPanel(changes: changes, state: state, generateCommitMessage: generateCommitMessage)
                        .modifier(Concealed(isConcealed: panel != .changes))

                    if hasShownFiles {
                        FilesPanel(
                            projectPath: projectPath,
                            bookmarkData: bookmarkData,
                            changedPaths: changes.snapshot.files.map(\.path),
                            codeAssistant: codeAssistant,
                            state: state,
                            editor: state.editor
                        )
                            .modifier(Concealed(isConcealed: panel != .files))
                    }

                    if hasShownTerminal {
                        TerminalPanel(
                            session: terminals.session(projectPath: projectPath, bookmarkData: bookmarkData),
                            isShown: panel == .terminal
                        )
                            .modifier(Concealed(isConcealed: panel != .terminal))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private static let newTabTitle = "New tab"

    /// The open tabs, then a new tab when it's shown, then the panel's own buttons.
    private var tabBar: some View {
        HStack(spacing: 4) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(shownTabs) { item in
                            PanelTab(
                                title: item.rawValue,
                                systemImage: item.systemImage,
                                help: item.help,
                                isSelected: item == panel,
                                select: { panel = item },
                                close: { closeTab(item) }
                            )
                            .id(item.rawValue)
                        }

                        if panel == nil {
                            PanelTab(
                                title: Self.newTabTitle,
                                systemImage: "plus",
                                help: "Open \(ListFormatter.localizedString(byJoining: availablePanels.map(\.rawValue)))",
                                isSelected: true,
                                select: {},
                                close: closeNewTab
                            )
                            .id(Self.newTabTitle)
                        }
                    }
                    .padding(.vertical, 1)
                }
                .fixedSize(horizontal: false, vertical: true)
                // With more tabs than fit, the open one stays in view.
                .onChange(of: panel, initial: true) {
                    withAnimation(.mayuSmooth) {
                        proxy.scrollTo(panel?.rawValue ?? Self.newTabTitle)
                    }
                }
            }

            if panel != nil {
                IconButton("New tab", systemImage: "plus", size: 26) {
                    panel = nil
                }
            }

            Spacer(minLength: 4)

            if panel == .tasks {
                IconButton("Clear finished tasks", systemImage: "trash", size: 26, action: clearFinishedTasks)
                    .disabled(taskList.tasks.finished.isEmpty)

                Rectangle()
                    .fill(Color.mayuHairline)
                    .frame(width: 1, height: 16)
                    .padding(.horizontal, 2)
            }

            IconButton(
                isExpanded ? "Show the conversation" : "Expand",
                systemImage: isExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                size: 26
            ) {
                isExpanded.toggle()
            }

            IconButton("Close panel", systemImage: "xmark", size: 26, action: close)
        }
        .padding(.leading, 10)
        .padding(.trailing, 10)
        .frame(height: 46)
    }

    /// Goes back to the last tab, or closes the panel if there isn't one.
    private func closeNewTab() {
        if let last = shownTabs.last {
            panel = last
        } else {
            close()
        }
    }

    private func open(_ item: ProjectPanel) {
        if !openPanels.contains(item) {
            openPanels.append(item)
        }

        panel = item
    }

    /// Shows the tab next to it, or the list of panels if it was the last.
    private func closeTab(_ item: ProjectPanel) {
        guard let index = shownTabs.firstIndex(of: item) else {
            return
        }

        openPanels.removeAll { $0 == item }

        if panel == item {
            let remaining = shownTabs
            panel = remaining.isEmpty ? nil : remaining[min(index, remaining.count - 1)]
        }
    }
}

/// A tab in the header: its icon and name, and a close button.
private struct PanelTab: View {
    let title: String
    let systemImage: String
    let help: String
    let isSelected: Bool
    let select: () -> Void
    let close: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 4) {
            Button(action: select) {
                HStack(spacing: 6) {
                    Image(systemName: systemImage)
                        .font(.system(size: 12, weight: .medium))
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(isSelected || isHovered ? Color.primary : Color.mayuSecondary)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help(help)
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Color.mayuSecondary)
                    .frame(width: 18, height: 18)
                    .background(isHovered ? Color.mayuFill : .clear, in: .rect(cornerRadius: 5))
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .opacity(isSelected || isHovered ? 1 : 0)
            .help("Close \(title)")
            .accessibilityLabel("Close \(title)")
        }
        // Snug, so Changes, Files and Terminal fit beside the buttons at the panel's usual width.
        .padding(.leading, 10)
        .padding(.trailing, 5)
        .frame(height: 30)
        .background {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(isSelected ? Color.mayuFillStrong : (isHovered ? Color.mayuFill : .clear))
        }
        .onHover { isHovered = $0 }
        .animation(.mayuQuick, value: isHovered)
    }
}

/// Hides a view without removing it, so it keeps its state: not drawn, clickable, or read by
/// VoiceOver. An AppKit view that has the keyboard keeps it (see `releaseHiddenFocus`).
///
/// A hidden view is also put below the others. Its AppKit views, like a scroll view, still
/// catch clicks while they're on top, even when SwiftUI is told to let them through.
private struct Concealed: ViewModifier {
    let isConcealed: Bool

    func body(content: Content) -> some View {
        content
            .opacity(isConcealed ? 0 : 1)
            .allowsHitTesting(!isConcealed)
            .disabled(isConcealed)
            .accessibilityHidden(isConcealed)
            .zIndex(isConcealed ? 0 : 1)
    }
}

/// One edit the agent made, opened from the conversation.
private struct EditReviewPanel: View {
    let edit: LLMMessage
    let projectPath: String?
    let undoPart: (LineDiff.Hunk, [LineDiff.Hunk], LLMMessage) -> Void
    let close: () -> Void
    @State private var loaded: LoadedDiff?

    /// An edit's diff, kept with the edit it was worked out from. Another edit can be opened
    /// while the last one's parts are still showing, and undoing one of those has to change the
    /// edit it belongs to.
    private struct LoadedDiff {
        let edit: LLMMessage
        let lines: [ProjectDiffLine]
        let additions: Int
        let deletions: Int
        /// Each part of an edit to an existing file, which can be undone on its own.
        let parts: [DiffPart]
    }

    /// The diff to show. While this edit's own is being worked out after undoing a part, the one
    /// from before stays, but another edit's doesn't.
    private var diff: LoadedDiff? {
        loaded?.edit.id == edit.id ? loaded : nil
    }

    private nonisolated static let lineLimit = 4_000

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                IconButton("Back", systemImage: "chevron.left", action: close)

                VStack(alignment: .leading, spacing: 1) {
                    Text(edit.diffPath.map { ($0 as NSString).lastPathComponent } ?? "Edit")
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)

                    if let path = edit.diffPath {
                        Text(projectPath.map { ProjectFileAccess.relativePath(path, projectRoot: $0) } ?? path)
                            .font(.mayuCaption)
                            .foregroundStyle(Color.mayuSecondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }

                Spacer(minLength: 8)

                if let tag {
                    Tag(text: tag)
                }

                if let diff {
                    ChangeCounts(additions: diff.additions, deletions: diff.deletions)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 48)

            Hairline()

            if let movedFrom = edit.diffMovedFromPath {
                // A move changes no lines, so there's no diff to show.
                Text("Moved from \(projectPath.map { ProjectFileAccess.relativePath(movedFrom, projectRoot: $0) } ?? movedFrom). Its contents didn’t change.")
                    .font(.mayuLabel)
                    .foregroundStyle(Color.mayuSecondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(14)
            } else if let diff, diff.parts.count > 1 {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(diff.parts) { part in
                            AppliedHunkSection(part: part) {
                                undoPart(part.hunk, diff.parts.map(\.hunk), diff.edit)
                            }
                            // Its lines have just changed, and the new ones are on their way.
                            .disabled(diff.edit.diffProposedContent != edit.diffProposedContent)
                        }
                    }
                }
            } else if let diff {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        DiffRows(lines: diff.lines)
                    }
                    .padding(.vertical, 4)
                }
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: edit) {
            let edit = edit

            let next = await Task.detached(priority: .userInitiated) { () -> LoadedDiff in
                let diff = LineDiff.lines(
                    from: edit.diffOriginalContent,
                    to: edit.diffProposedContent ?? "",
                    limit: Self.lineLimit
                )
                var parts: [LineDiff.Hunk] = []

                // Parts only for an edit to a file that was there before and is still there.
                if edit.diffMovedFromPath == nil, let original = edit.diffOriginalContent,
                   let proposed = edit.diffProposedContent {
                    parts = LineDiff.hunks(from: original, to: proposed)
                }

                return LoadedDiff(
                    edit: edit,
                    lines: diff,
                    additions: diff.count { $0.kind == .added },
                    deletions: diff.count { $0.kind == .removed },
                    parts: parts.count <= 60 ? parts.map(DiffPart.init) : []
                )
            }.value

            if !Task.isCancelled {
                loaded = next
            }
        }
    }

    private var tag: String? {
        if edit.diffMovedFromPath != nil {
            return "Moved"
        }

        if edit.diffProposedContent == nil {
            return "Deleted"
        }

        return edit.diffOriginalContent == nil ? "New file" : nil
    }
}

/// One part of an edit the agent made, with a button that puts just that part back. Not in a
/// stack of its own, so that the lazy one around it only makes the rows on screen.
private struct AppliedHunkSection: View {
    let part: DiffPart
    let undo: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(part.hunk.title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Color.mayuSecondary)

            Spacer()

            Button("Undo", action: undo)
                .buttonStyle(.mayuQuiet)
                .controlSize(.small)
                .help("Put this part back as it was, and keep the rest of the edit")
                .accessibilityLabel("Undo \(part.hunk.title)")
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .frame(height: 30)
        .background { Color.mayuFill }

        Color.clear.frame(height: 4)
        DiffRows(lines: part.lines)
        Color.clear.frame(height: 4)
    }
}
