import SwiftUI

enum ProjectPanel: String, CaseIterable, Identifiable {
    case changes = "Changes"
    case files = "Files"

    var id: String { rawValue }
}

/// The panel beside the conversation: uncommitted changes, project files, or a single edit.
struct ProjectInspector: View {
    @Binding var panel: ProjectPanel
    @Binding var reviewedEdit: LLMMessage?
    let projectPath: String
    let bookmarkData: Data?
    @ObservedObject var changes: ProjectChangesViewModel
    /// Writes a commit message for a diff, or nil when the model is busy.
    let generateCommitMessage: ((String) async throws -> String)?
    let close: () -> Void

    /// Files is only built once it's first shown, since it reads the whole project.
    @State private var hasShownFiles = false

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
        }
    }

    private var tabs: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("Panel", selection: $panel) {
                    ForEach(ProjectPanel.allCases) { panel in
                        Text(panel.rawValue).tag(panel)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()

                Spacer()

                IconButton("Close panel", systemImage: "xmark", action: close)
            }
            .padding(.leading, 14)
            .padding(.trailing, 10)
            .frame(height: 48)

            Hairline()

            ZStack {
                ChangesPanel(changes: changes, generateCommitMessage: generateCommitMessage)
                    .modifier(Concealed(isConcealed: panel != .changes))

                if hasShownFiles {
                    FilesPanel(projectPath: projectPath, bookmarkData: bookmarkData)
                        .modifier(Concealed(isConcealed: panel != .files))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// Hides a view without removing it, so it keeps its state: not drawn, clickable, focusable,
/// or read by VoiceOver.
private struct Concealed: ViewModifier {
    let isConcealed: Bool

    func body(content: Content) -> some View {
        content
            .opacity(isConcealed ? 0 : 1)
            .allowsHitTesting(!isConcealed)
            .disabled(isConcealed)
            .accessibilityHidden(isConcealed)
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
