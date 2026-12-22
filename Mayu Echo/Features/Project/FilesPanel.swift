import AppKit
import SwiftUI

/// Browses the project's files and edits them.
struct FilesPanel: View {
    let projectPath: String
    let bookmarkData: Data?
    /// The project's uncommitted files. When they change, a file was probably made, moved or
    /// deleted (often by the agent), so the list and the files to find are read again.
    var changedPaths: [String] = []
    /// Writes code in the editor with the chat's model. Nil without one.
    var codeAssistant: CodeAssistant?
    /// Holds the open file and folders, so they're still there after the panel was hidden.
    @ObservedObject var state: ProjectPanelState
    /// Not observed: only the editor's own view shows what it's doing, and this one was redrawn
    /// each time the cursor moved.
    let editor: CodeEditorController
    @ObservedObject private var drafts = EditorDrafts.shared
    @Environment(\.isEnabled) private var isEnabled
    @State private var filter = ""
    @State private var allFiles: [MentionCandidate] = []
    /// The project `allFiles` is for. Nil until something is looked for: listing every file in a
    /// project takes a while, and most of the time nothing is.
    @State private var listedProjectPath: String?
    /// Goes up when `allFiles` changes. Its count wouldn't notice a renamed file.
    @State private var filesVersion = 0
    /// The contents of the root and each open folder, listed off the main thread. The tree is
    /// drawn from this, so opening a folder doesn't list every open folder again on the main
    /// thread.
    @State private var childrenByPath: [String: [ProjectFileNode]] = [:]
    @State private var listingTask: Task<Void, Never>?

    /// The files matching what's typed in "Find a file"; nil when nothing is typed. Worked out
    /// when the text or the files change, not in `body`, which would rank thousands of files
    /// again each time the panel is redrawn.
    @State private var matches: [MentionCandidate]?

    private var selectedPath: String? {
        state.selectedPath
    }

    private var isEditorExpanded: Bool {
        state.isEditorExpanded
    }

    private var query: String {
        filter.trimmingCharacters(in: .whitespaces)
    }

    /// The files matching `query`, best first.
    nonisolated static func matches(in files: [MentionCandidate], query: String) -> [MentionCandidate] {
        // Files only, before the limit, so folders don't take the places of files.
        MentionCandidate.ranked(files.filter { $0.kind == .file }, query: query, limit: 60)
    }

    var body: some View {
        // Not a `VSplitView`, which can put its content off screen when the window is resized.
        GeometryReader { proxy in
            VStack(spacing: 0) {
                if !(isEditorExpanded && selectedPath != nil) {
                    findField
                    Hairline()
                }

                if !(isEditorExpanded && selectedPath != nil) {
                    fileList
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }

                if let selectedPath {
                    Hairline()

                    FileEditor(
                        editor: editor,
                        path: selectedPath,
                        projectPath: projectPath,
                        bookmarkData: bookmarkData,
                        assistant: codeAssistant,
                        isExpanded: $state.isEditorExpanded,
                        close: {
                            editor.close()
                            state.selectedPath = nil
                        }
                    )
                    .frame(height: isEditorExpanded ? nil : proxy.size.height * 0.62)
                    .frame(maxHeight: isEditorExpanded ? .infinity : nil)
                }
            }
        }
        // A file from another project can't stay open.
        .onChange(of: projectPath) {
            allFiles = []
            listedProjectPath = nil
            matches = nil

            if let selectedPath, !selectedPath.hasPrefix(projectPath + "/") {
                editor.close()
                state.selectedPath = nil
            }
        }
        .task(id: projectPath) {
            reloadTree()

            if !query.isEmpty {
                await reloadFilesToFind()
            }
        }
        .task(id: changedPaths) {
            // Not when it first appears: the task above has just done it. Nor while it's hidden:
            // it looks again when it's shown.
            guard isEnabled, childrenByPath[projectPath] != nil else {
                return
            }

            reloadTree()

            if !query.isEmpty {
                await reloadFilesToFind()
            }
        }
        // The inspector hides this panel by disabling it rather than removing it, so this is
        // when it's shown again. Files made meanwhile (often by the agent) should be there.
        .onChange(of: isEnabled) {
            if isEnabled {
                reloadTree()

                if !query.isEmpty {
                    Task { await reloadFilesToFind() }
                }
            }
        }
        // While it's showing, look again every few seconds. Without Git there are no changed
        // paths to say that the agent made or deleted a file.
        .task(id: isEnabled) {
            while isEnabled, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))

                if !Task.isCancelled, NSApp.isActive {
                    reloadTree()

                    // The whole project, so only while something is being looked for.
                    if !query.isEmpty {
                        await reloadFilesToFind()
                    }
                }
            }
        }
        // Starting to look for a file, the list may be from a while ago.
        .task(id: query.isEmpty) {
            if !query.isEmpty {
                await reloadFilesToFind()
            }
        }
        .task(id: FindKey(query: query, files: filesVersion)) {
            let query = query

            // The tree stays until there are files to look through.
            guard !query.isEmpty, listedProjectPath == projectPath else {
                matches = nil
                return
            }

            let files = allFiles
            let found = await Task.detached(priority: .userInitiated) {
                Self.matches(in: files, query: query)
            }.value

            if !Task.isCancelled {
                matches = found
            }
        }
        // Opening a folder lists it fresh, along with the others that are open.
        .onChange(of: state.expandedPaths) {
            reloadTree()
        }
    }

    private var findField: some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.system(size: 12))
                .foregroundStyle(Color.mayuSecondary)

            TextField("Find a file", text: $filter)
                .textFieldStyle(.plain)
                .font(.mayuLabel)

            if !query.isEmpty, listedProjectPath != projectPath {
                ProgressView()
                    .controlSize(.mini)
                    .accessibilityLabel("Listing files")
            }

            if !filter.isEmpty {
                IconButton("Clear", systemImage: "xmark", size: 20) { filter = "" }
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 38)
    }

    /// Files are found by name in projects up to this size.
    private nonisolated static let findLimit = 30_000

    /// Every file in the project, for "Find a file".
    private func reloadFilesToFind() async {
        let path = projectPath
        let bookmark = bookmarkData

        let files = await Task.detached(priority: .utility) {
            MentionCandidate.all(projectPath: path, bookmarkData: bookmark, limit: Self.findLimit)
        }.value

        if !Task.isCancelled, path == projectPath, files != allFiles || listedProjectPath != path {
            allFiles = files
            listedProjectPath = path
            filesVersion += 1
        }
    }

    /// Lists the root and every open folder of this project off the main thread.
    private func reloadTree() {
        let bookmark = bookmarkData
        let paths = [projectPath] + state.expandedPaths.filter { $0.hasPrefix(projectPath) }

        // A newer listing replaces an older one that's still running.
        listingTask?.cancel()
        listingTask = Task {
            let listed = await Task.detached(priority: .userInitiated) {
                // One security scope for all of them, rather than resolving the bookmark for each.
                ProjectFileAccess.withSecurityScope(bookmarkData: bookmark) {
                    paths.map { ($0, ProjectFileAccess.children(of: $0, bookmarkData: nil)) }
                }
            }.value

            guard !Task.isCancelled else {
                return
            }

            // Only real changes, so an unchanged tree isn't redrawn.
            for (path, nodes) in listed where childrenByPath[path] != nodes {
                childrenByPath[path] = nodes
            }
        }
    }

    @ViewBuilder
    private var fileList: some View {
        if let matches {
            if matches.isEmpty {
                ContentUnavailableView.search(text: filter)
                    .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(matches, id: \.path) { match in
                            let path = (projectPath as NSString).appendingPathComponent(match.path)

                            FileRow(
                                node: ProjectFileNode(id: path, name: match.name, path: path, isDirectory: false),
                                detail: (match.path as NSString).deletingLastPathComponent,
                                isEdited: drafts.editedPaths.contains(path),
                                isSelected: path == selectedPath,
                                select: { state.selectedPath = path }
                            )
                        }
                    }
                    .padding(6)
                }
            }
        } else if let root = childrenByPath[projectPath], root.isEmpty {
            ContentUnavailableView(
                "No files",
                systemImage: "folder",
                description: Text("Files in this project appear here.")
            )
            .frame(maxHeight: .infinity)
        } else if childrenByPath[projectPath] == nil {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel("Loading files")
        } else {
            ScrollView {
                LazyVStack(spacing: 1) {
                    FileTreeLevel(
                        directoryPath: projectPath,
                        depth: 0,
                        childrenByPath: childrenByPath,
                        editedPaths: drafts.editedPaths,
                        expandedPaths: $state.expandedPaths,
                        selectedPath: $state.selectedPath
                    )
                }
                .padding(6)
            }
        }
    }
}

/// What "Find a file" is looking for, and in which version of the project's files.
private struct FindKey: Equatable {
    let query: String
    let files: Int
}

/// One folder's contents, including those of any folders open inside it. A folder that hasn't
/// been listed yet shows nothing until it has.
private struct FileTreeLevel: View {
    let directoryPath: String
    let depth: Int
    let childrenByPath: [String: [ProjectFileNode]]
    /// Files with unsaved changes in the editor.
    let editedPaths: Set<String>
    @Binding var expandedPaths: Set<String>
    @Binding var selectedPath: String?

    var body: some View {
        ForEach(childrenByPath[directoryPath] ?? []) { node in
            let isExpanded = expandedPaths.contains(node.path)

            FileRow(
                node: node,
                depth: depth,
                isExpanded: isExpanded,
                isEdited: editedPaths.contains(node.path),
                isSelected: node.path == selectedPath
            ) {
                if !node.isDirectory {
                    selectedPath = node.path
                } else if expandedPaths.remove(node.path) == nil {
                    expandedPaths.insert(node.path)
                }
            }

            if node.isDirectory, isExpanded {
                FileTreeLevel(
                    directoryPath: node.path,
                    depth: depth + 1,
                    childrenByPath: childrenByPath,
                    editedPaths: editedPaths,
                    expandedPaths: $expandedPaths,
                    selectedPath: $selectedPath
                )
            }
        }
    }
}

private struct FileRow: View {
    let node: ProjectFileNode
    var depth = 0
    var detail: String?
    var isExpanded = false
    /// It has unsaved changes in the editor.
    var isEdited = false
    let isSelected: Bool
    let select: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: select) {
            HStack(spacing: 6) {
                DisclosureChevron(isExpanded: isExpanded)
                    .opacity(node.isDirectory ? 1 : 0)
                    .frame(width: 10)

                Image(systemName: FileIcon.symbol(for: node))
                    .font(.system(size: 12))
                    .foregroundStyle(Color.mayuSecondary)
                    .frame(width: 18)

                Text(node.name)
                    .font(.mayuLabel)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)

                if let detail {
                    Text(detail)
                        .font(.mayuCaption)
                        .foregroundStyle(Color.mayuTertiary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }

                Spacer(minLength: 0)

                if isEdited {
                    Circle()
                        .fill(Color.mayuSecondary)
                        .frame(width: 6, height: 6)
                        .help("Unsaved changes")
                        .accessibilityLabel("Unsaved changes")
                }
            }
            .padding(.leading, CGFloat(depth) * 16 + 6)
            .padding(.trailing, 8)
            .frame(height: 26)
            .background(
                isSelected ? Color.mayuFillStrong : (isHovered ? .mayuFill : .clear),
                in: .rect(cornerRadius: 6)
            )
            .contentShape(.rect)
        }
        .help(node.path)
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu {
            Button("Open") {
                NSWorkspace.shared.open(URL(fileURLWithPath: node.path))
            }
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: node.path)])
            }

            Divider()

            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(node.path, forType: .string)
            }
        }
    }
}

enum FileIcon {
    static func symbol(for node: ProjectFileNode) -> String {
        node.isDirectory ? "folder" : symbol(forFileNamed: node.name)
    }

    static func symbol(forFileNamed name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "swift":
            return "swift"
        case "js", "ts", "tsx", "jsx", "py", "rb", "go", "rs", "c", "cpp", "h", "hpp", "java", "kt", "sh":
            return "chevron.left.forwardslash.chevron.right"
        case "json", "yml", "yaml", "plist", "xml", "toml":
            return "curlybraces"
        case "md", "txt":
            return "doc.text"
        case "png", "jpg", "jpeg", "gif", "svg", "heic", "webp":
            return "photo"
        default:
            return "doc"
        }
    }
}
