import AppKit
import SwiftUI

/// Browses the project's files and previews them.
struct FilesPanel: View {
    let projectPath: String
    let bookmarkData: Data?
    @Environment(\.isEnabled) private var isEnabled
    @State private var filter = ""
    @State private var allFiles: [MentionCandidate] = []
    @State private var expandedPaths: Set<String> = []
    @State private var selectedPath: String?
    /// The contents of the root and each open folder, listed off the main thread. The tree is
    /// drawn from this, so opening a folder doesn't list every open folder again on the main
    /// thread.
    @State private var childrenByPath: [String: [ProjectFileNode]] = [:]
    @State private var listingTask: Task<Void, Never>?

    private var matches: [MentionCandidate]? {
        let query = filter.trimmingCharacters(in: .whitespaces)
        return query.isEmpty
            ? nil
            : MentionCandidate.ranked(allFiles, query: query, limit: 60).filter { $0.kind == .file }
    }

    var body: some View {
        // Not a `VSplitView`, which can put its content off screen when the window is resized.
        GeometryReader { proxy in
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.mayuSecondary)

                    TextField("Find a file", text: $filter)
                        .textFieldStyle(.plain)
                        .font(.mayuLabel)

                    if !filter.isEmpty {
                        IconButton("Clear", systemImage: "xmark", size: 20) { filter = "" }
                    }
                }
                .padding(.horizontal, 14)
                .frame(height: 38)

                Hairline()

                fileList
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                if let selectedPath {
                    Hairline()

                    FilePreview(
                        path: selectedPath,
                        projectPath: projectPath,
                        bookmarkData: bookmarkData,
                        close: { self.selectedPath = nil }
                    )
                    .frame(height: proxy.size.height * 0.56)
                }
            }
        }
        .task(id: projectPath) {
            reloadTree()

            let path = projectPath
            let bookmark = bookmarkData

            allFiles = await Task.detached(priority: .utility) {
                MentionCandidate.all(projectPath: path, bookmarkData: bookmark)
            }.value
        }
        // The inspector hides this panel by disabling it rather than removing it, so this is
        // when it's shown again. Files made meanwhile (often by the agent) should be there.
        .onChange(of: isEnabled) {
            if isEnabled {
                reloadTree()
            }
        }
        // Opening a folder lists it fresh, along with the others that are open.
        .onChange(of: expandedPaths) {
            reloadTree()
        }
    }

    /// Lists the root and every open folder of this project off the main thread.
    private func reloadTree() {
        let bookmark = bookmarkData
        let paths = [projectPath] + expandedPaths.filter { $0.hasPrefix(projectPath) }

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
                                isSelected: path == selectedPath,
                                select: { selectedPath = path }
                            )
                        }
                    }
                    .padding(6)
                }
            }
        } else {
            ScrollView {
                LazyVStack(spacing: 1) {
                    FileTreeLevel(
                        directoryPath: projectPath,
                        depth: 0,
                        childrenByPath: childrenByPath,
                        expandedPaths: $expandedPaths,
                        selectedPath: $selectedPath
                    )
                }
                .padding(6)
            }
        }
    }
}

/// One folder's contents, including those of any folders open inside it. A folder that hasn't
/// been listed yet shows nothing until it has.
private struct FileTreeLevel: View {
    let directoryPath: String
    let depth: Int
    let childrenByPath: [String: [ProjectFileNode]]
    @Binding var expandedPaths: Set<String>
    @Binding var selectedPath: String?

    var body: some View {
        ForEach(childrenByPath[directoryPath] ?? []) { node in
            let isExpanded = expandedPaths.contains(node.path)

            FileRow(
                node: node,
                depth: depth,
                isExpanded: isExpanded,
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

private enum FileIcon {
    static func symbol(for node: ProjectFileNode) -> String {
        guard !node.isDirectory else {
            return "folder"
        }

        switch (node.name as NSString).pathExtension.lowercased() {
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

private struct FilePreview: View {
    let path: String
    let projectPath: String
    let bookmarkData: Data?
    let close: () -> Void
    @State private var content: Content = .loading

    /// The whole preview is one `Text` that isn't wrapped, so anything bigger is slow to lay out.
    private nonisolated static let maximumBytes = 256_000
    /// A minified file can be one enormous line, which would make one enormously wide row.
    private nonisolated static let maximumLineLength = 2_000

    private enum Content: Equatable {
        case loading
        /// The file's text, and the same with very long lines cut short to show.
        case text(String, shown: String)
        case unavailable
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Hairline()

            switch content {
            case .loading:
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

            case .text(_, let shown):
                ScrollView([.vertical, .horizontal]) {
                    HighlightedCode(code: shown, language: (path as NSString).pathExtension)
                        .padding(14)
                }
                .defaultScrollAnchor(.topLeading)
                // Start each file at the top.
                .id(path)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            case .unavailable:
                ContentUnavailableView(
                    "No preview",
                    systemImage: "eye.slash",
                    description: Text("This file is too large or isn’t text.")
                )
            }
        }
        .background { Color.mayuCode }
        .task(id: path) { await load() }
    }

    private var header: some View {
        HStack(spacing: 2) {
            Text(ProjectFileAccess.relativePath(path, projectRoot: projectPath))
                .font(.mayuCodeSmall)
                .foregroundStyle(Color.mayuSecondary)
                .lineLimit(1)
                .truncationMode(.head)
                .help(path)

            Spacer(minLength: 8)

            if case .text(let text, _) = content {
                CopyButton(title: "Copy contents", size: 24) { text }
            }

            IconButton("Open in its default app", systemImage: "arrow.up.forward.app", size: 24) {
                NSWorkspace.shared.open(URL(fileURLWithPath: path))
            }

            IconButton("Close preview", systemImage: "xmark", size: 24, action: close)
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(height: 36)
    }

    private func load() async {
        let path = path
        let bookmark = bookmarkData
        content = .loading

        let loaded = await Task.detached(priority: .userInitiated) {
            ProjectFileAccess.readTextContent(atPath: path, bookmarkData: bookmark, maxBytes: Self.maximumBytes)
                .map { (text: $0, shown: Self.clippingLongLines($0)) }
        }.value

        // The user may have chosen another file in the meantime.
        if !Task.isCancelled {
            content = loaded.map { Content.text($0.text, shown: $0.shown) } ?? .unavailable
        }
    }

    private nonisolated static func clippingLongLines(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n")

        guard lines.contains(where: { $0.count > maximumLineLength }) else {
            return text
        }

        return lines
            .map { $0.count > maximumLineLength ? String($0.prefix(maximumLineLength)) + "…" : $0 }
            .joined(separator: "\n")
    }
}
