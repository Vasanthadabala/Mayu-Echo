import SwiftUI

enum ProjectPanel: String, CaseIterable, Identifiable {
    case changes = "Changes"
    case files = "Files"
    case terminal = "Terminal"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .changes: return "plus.forwardslash.minus"
        case .files: return "folder"
        case .terminal: return "apple.terminal"
        }
    }

    var keys: String {
        switch self {
        case .changes: return "⇧⌘G"
        case .files: return "⇧⌘E"
        case .terminal: return "⌘J"
        }
    }
}

/// The panel beside the conversation: uncommitted changes, project files, or a single edit.
struct ProjectInspector: View {
    /// Nil shows the list of panels to choose from.
    @Binding var panel: ProjectPanel?
    /// The panels open as tabs, in the order they were opened.
    @Binding var openPanels: [ProjectPanel]
    @Binding var reviewedEdit: LLMMessage?
    let projectPath: String
    let bookmarkData: Data?
    @ObservedObject var changes: ProjectChangesViewModel
    /// Writes a commit message for a diff, or nil when the model is busy.
    let generateCommitMessage: ((String) async throws -> String)?
    let close: () -> Void

    /// Files is only built once it's first shown, since it reads the whole project.
    @State private var hasShownFiles = false
    @State private var hasShownTerminal = false
    @StateObject private var terminal: TerminalSession

    init(
        panel: Binding<ProjectPanel?>,
        openPanels: Binding<[ProjectPanel]>,
        reviewedEdit: Binding<LLMMessage?>,
        projectPath: String,
        bookmarkData: Data?,
        changes: ProjectChangesViewModel,
        generateCommitMessage: ((String) async throws -> String)?,
        close: @escaping () -> Void
    ) {
        _panel = panel
        _openPanels = openPanels
        _reviewedEdit = reviewedEdit
        self.projectPath = projectPath
        self.bookmarkData = bookmarkData
        self.changes = changes
        self.generateCommitMessage = generateCommitMessage
        self.close = close
        _terminal = StateObject(wrappedValue: TerminalSession(projectPath: projectPath, bookmarkData: bookmarkData))
    }

    var body: some View {
        // The tabs stay alive underneath an opened edit, and each tab stays alive while the
        // other is shown. Otherwise switching would throw away a half-written commit message,
        // the open folders, and the selected file.
        ZStack {
            tabs
                .modifier(Concealed(isConcealed: reviewedEdit != nil))

            if let reviewedEdit {
                EditReviewPanel(edit: reviewedEdit, projectPath: projectPath) {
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
        }
    }

    private var tabs: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if openPanels.isEmpty {
                    Text("Panels")
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.leading, 6)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(openPanels) { item in
                                PanelTab(
                                    panel: item,
                                    isSelected: item == panel,
                                    select: { panel = item },
                                    close: { closeTab(item) }
                                )
                            }
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)

                    IconButton("Open a panel", systemImage: "plus", size: 26) {
                        panel = nil
                    }
                }

                Spacer(minLength: 4)

                IconButton("Close panel", systemImage: "xmark", action: close)
            }
            .padding(.leading, 8)
            .padding(.trailing, 10)
            .frame(height: 48)

            Hairline()

            ZStack {
                if panel == nil {
                    PanePicker(changes: changes.snapshot, open: open)
                        .background(Color.mayuSurface)
                        // Above the hidden panels, whose scroll views would otherwise take
                        // its clicks.
                        .zIndex(2)
                }

                ChangesPanel(changes: changes, generateCommitMessage: generateCommitMessage)
                    .modifier(Concealed(isConcealed: panel != .changes))

                if hasShownFiles {
                    FilesPanel(projectPath: projectPath, bookmarkData: bookmarkData)
                        .modifier(Concealed(isConcealed: panel != .files))
                }

                if hasShownTerminal {
                    TerminalPanel(session: terminal)
                        .modifier(Concealed(isConcealed: panel != .terminal))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func open(_ item: ProjectPanel) {
        if !openPanels.contains(item) {
            openPanels.append(item)
        }

        panel = item
    }

    /// Shows the tab next to it, or the list of panels if it was the last.
    private func closeTab(_ item: ProjectPanel) {
        guard let index = openPanels.firstIndex(of: item) else {
            return
        }

        openPanels.remove(at: index)

        if panel == item {
            panel = openPanels.isEmpty ? nil : openPanels[min(index, openPanels.count - 1)]
        }
    }
}

/// An open panel in the header: its icon and name, and a close button.
private struct PanelTab: View {
    let panel: ProjectPanel
    let isSelected: Bool
    let select: () -> Void
    let close: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 6) {
            Button(action: select) {
                HStack(spacing: 6) {
                    Image(systemName: panel.systemImage)
                        .font(.system(size: 12))
                    Text(panel.rawValue)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(isSelected || isHovered ? Color.primary : Color.mayuSecondary)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("\(panel.rawValue) (\(panel.keys))")
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Color.mayuSecondary)
                    .frame(width: 18, height: 18)
                    .background(isSelected ? Color.mayuFill : .clear, in: .rect(cornerRadius: 5))
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .opacity(isSelected || isHovered ? 1 : 0)
            .help("Close \(panel.rawValue)")
            .accessibilityLabel("Close \(panel.rawValue)")
        }
        .padding(.leading, 10)
        .padding(.trailing, 5)
        .frame(height: 30)
        .background {
            RoundedRectangle(cornerRadius: MayuMetrics.smallRadius, style: .continuous)
                .fill(isSelected ? Color.mayuFillStrong : (isHovered ? Color.mayuFill : .clear))
        }
        .overlay {
            if isSelected {
                RoundedRectangle(cornerRadius: MayuMetrics.smallRadius, style: .continuous)
                    .strokeBorder(Color.mayuOutline)
            }
        }
        .onHover { isHovered = $0 }
    }
}

/// Hides a view without removing it, so it keeps its state: not drawn, clickable, focusable,
/// or read by VoiceOver.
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
    let projectPath: String
    let close: () -> Void
    @State private var lines: [ProjectDiffLine]?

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
                        Text(ProjectFileAccess.relativePath(path, projectRoot: projectPath))
                            .font(.mayuCaption)
                            .foregroundStyle(Color.mayuSecondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }

                Spacer(minLength: 8)

                if edit.diffOriginalContent == nil {
                    Tag(text: "New file")
                }

                if let lines {
                    ChangeCounts(
                        additions: lines.count { $0.kind == .added },
                        deletions: lines.count { $0.kind == .removed }
                    )
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 48)

            Hairline()

            if let lines {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        DiffRows(lines: lines)
                    }
                    .padding(.vertical, 4)
                }
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: edit.id) {
            let edit = edit

            lines = await Task.detached(priority: .userInitiated) {
                LineDiff.lines(
                    from: edit.diffOriginalContent,
                    to: edit.diffProposedContent ?? "",
                    limit: Self.lineLimit
                )
            }.value
        }
    }
}
