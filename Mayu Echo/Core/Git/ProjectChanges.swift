import AppKit
import Combine
import Foundation

nonisolated struct ProjectChangesSnapshot: Equatable, Sendable {
    var projectPath: String?
    var files: [ProjectChangedFile] = []
    var branch: String?
    var errorMessage: String?

    static let empty = ProjectChangesSnapshot()

    var hasChanges: Bool {
        !files.isEmpty
    }

    var changeCount: Int {
        files.count
    }

    var additions: Int {
        files.reduce(0) { $0 + $1.additions }
    }

    var deletions: Int {
        files.reduce(0) { $0 + $1.deletions }
    }

    var stagedCount: Int {
        files.count { $0.isStaged }
    }

    var fileCountDescription: String {
        "\(changeCount) \(changeCount == 1 ? "file" : "files") changed"
    }
}

nonisolated struct ProjectChangedFile: Identifiable, Equatable, Sendable {
    let id: String
    let path: String
    let status: String
    /// Some or all of this file's changes will be in the next commit.
    let isStaged: Bool
    /// Some or all of this file's changes are not staged.
    let hasUnstagedChanges: Bool
    let additions: Int
    let deletions: Int
    let diffLines: [ProjectDiffLine]

    init(
        path: String,
        status: String,
        isStaged: Bool = false,
        hasUnstagedChanges: Bool = true,
        additions: Int,
        deletions: Int,
        diffLines: [ProjectDiffLine]
    ) {
        self.id = path
        self.path = path
        self.status = status
        self.isStaged = isStaged
        self.hasUnstagedChanges = hasUnstagedChanges
        self.additions = additions
        self.deletions = deletions
        self.diffLines = diffLines
    }
}

nonisolated struct ProjectDiffLine: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case context
        case added
        case removed
        case hunk
        case note
    }

    /// The line's position in its file's diff. Random IDs would make every refresh look
    /// like a change and redraw the whole panel.
    let id: Int
    let oldLine: Int?
    let newLine: Int?
    let content: String
    let kind: Kind

    init(id: Int = 0, oldLine: Int?, newLine: Int?, content: String, kind: Kind) {
        self.id = id
        self.oldLine = oldLine
        self.newLine = newLine
        self.content = content
        self.kind = kind
    }
}

@MainActor
final class ProjectChangesViewModel: ObservableObject {
    @Published private(set) var snapshot = ProjectChangesSnapshot.empty
    /// Not published: nothing shows it, and publishing it twice per poll redrew the whole chat
    /// screen every few seconds.
    private var isLoading = false
    @Published private(set) var isCommitting = false
    /// The result of the last git action, shown in the panel.
    @Published var actionMessage: String?

    private var projectPath: String?
    private var bookmarkData: Data?
    private var refreshTask: Task<Void, Never>?
    private var pollingTask: Task<Void, Never>?

    deinit {
        refreshTask?.cancel()
        pollingTask?.cancel()
    }

    func configure(projectPath: String?, bookmarkData: Data?) {
        self.bookmarkData = bookmarkData

        guard self.projectPath != projectPath else {
            return
        }

        self.projectPath = projectPath
        refreshTask?.cancel()
        pollingTask?.cancel()
        actionMessage = nil

        guard let projectPath else {
            snapshot = .empty
            isLoading = false
            return
        }

        snapshot = ProjectChangesSnapshot(projectPath: projectPath)
        startPolling()
    }

    func refresh() {
        guard let projectPath else {
            snapshot = .empty
            isLoading = false
            return
        }

        let bookmark = bookmarkData
        refreshTask?.cancel()
        isLoading = true

        refreshTask = Task { [weak self] in
            let nextSnapshot = await Task.detached(priority: .utility) {
                ProjectGitChangeLoader.loadSnapshot(projectPath: projectPath, bookmarkData: bookmark)
            }.value

            guard !Task.isCancelled, let self else {
                return
            }

            // Only publish real changes, so an idle panel doesn't redraw every few seconds.
            if self.snapshot != nextSnapshot {
                self.snapshot = nextSnapshot
            }

            self.isLoading = false
        }
    }

    private func startPolling() {
        refresh()

        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))

                guard !Task.isCancelled, let self else {
                    return
                }

                // A slow refresh in a large repository must be allowed to finish. Git runs several
                // processes per poll, so don't poll while the app is in the background; the next
                // poll after it's back catches up.
                if !self.isLoading, NSApplication.shared.isActive {
                    self.refresh()
                }
            }
        }
    }

    /// `git add -A` — stages every change. Non-destructive.
    func stageAll() {
        runAction([["add", "-A", "--", "."]])
    }

    func stage(_ file: ProjectChangedFile) {
        runAction([["add", "-A", "--", file.path]])
    }

    /// Takes a file out of the next commit. The file itself doesn't change.
    func unstage(_ file: ProjectChangedFile) {
        guard let projectPath else {
            return
        }

        let bookmark = bookmarkData

        Task { [weak self] in
            let hasCommits = await Task.detached(priority: .userInitiated) {
                GitClient.hasCommits(projectPath, bookmarkData: bookmark)
            }.value

            // `restore --staged` compares with the last commit, so it fails in a new repository.
            self?.runAction([
                hasCommits
                    ? ["restore", "--staged", "--", file.path]
                    : ["rm", "--cached", "--quiet", "--", file.path]
            ])
        }
    }

    /// `git restore .` — DISCARDS all uncommitted edits to tracked files. Untracked files are
    /// deliberately left alone (no `git clean`), so this can't delete work git never saw.
    /// Callers must confirm with the user first.
    func revertAllTrackedChanges() {
        runAction([["restore", "--staged", "--worktree", "--", "."]])
    }

    /// Commits the staged changes. If nothing is staged, stages everything first; the commit
    /// button says so.
    ///
    /// - Returns: Whether the commit succeeded, so the caller knows to clear the message.
    func commit(message: String) async -> Bool {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let projectPath, !trimmed.isEmpty, !isCommitting else {
            return false
        }

        let stagesEverything = snapshot.stagedCount == 0
        let commands = (stagesEverything ? [["add", "-A", "--", "."]] : []) + [["commit", "-m", trimmed]]

        isCommitting = true
        let failure = await Self.run(commands, in: projectPath, bookmarkData: bookmarkData)
        isCommitting = false

        // The user may have switched projects while a slow commit hook was running.
        if self.projectPath == projectPath {
            actionMessage = failure ?? "Committed."
            refresh()
        }

        return failure == nil
    }

    /// The changes the next commit would include, for writing a commit message.
    func diffForCommitMessage() async -> String {
        guard let projectPath else {
            return ""
        }

        let bookmark = bookmarkData
        let stagedOnly = snapshot.stagedCount > 0
        let untracked = snapshot.files
            .filter { $0.status == "??" }
            .map { "New file: \($0.path)" }
            .joined(separator: "\n")

        return await Task.detached(priority: .userInitiated) {
            if stagedOnly {
                return GitClient.output(
                    ["diff", "--cached", "--no-ext-diff"],
                    in: projectPath,
                    bookmarkData: bookmark
                ) ?? ""
            }

            let diff = GitClient.workingTreeDiff(projectPath, bookmarkData: bookmark) ?? ""
            return [diff, untracked].filter { !$0.isEmpty }.joined(separator: "\n\n")
        }.value
    }

    private func runAction(_ commands: [[String]]) {
        guard let projectPath else {
            return
        }

        Task { [weak self] in
            let failure = await Self.run(commands, in: projectPath, bookmarkData: self?.bookmarkData)

            guard let self, self.projectPath == projectPath else {
                return
            }

            self.actionMessage = failure
            self.refresh()
        }
    }

    /// Runs commands in order and stops at the first failure, returning its message.
    private static func run(
        _ commands: [[String]],
        in projectPath: String,
        bookmarkData: Data?
    ) async -> String? {
        await Task.detached(priority: .userInitiated) {
            for command in commands {
                // The user asked for these, and a commit's hooks (tests, linters) can take a
                // while, so allow much longer than the usual git time limit.
                let result = GitClient.run(command, in: projectPath, bookmarkData: bookmarkData, timeout: 900)

                if !result.succeeded {
                    return result.failureMessage
                }
            }

            return nil
        }.value
    }
}

/// Reads a project's uncommitted changes. Always runs the same few git commands however many
/// files have changed, because this repeats every few seconds.
nonisolated enum ProjectGitChangeLoader {
    struct StatusEntry: Equatable, Sendable {
        let path: String
        let status: String
        let isStaged: Bool
        let hasUnstagedChanges: Bool
    }

    /// One file's diff lines, cut off at `maximumLinesPerFile`, with counts for the whole diff.
    struct FileDiff: Equatable, Sendable {
        var lines: [ProjectDiffLine] = []
        var additions = 0
        var deletions = 0
    }

    /// Keeps a huge diff (like a regenerated lockfile) from freezing the panel.
    private static let maximumLinesPerFile = 1_500

    /// New files whose text is shown. The rest are still listed, but reading every one on each
    /// poll is too slow when a whole new folder (like an unignored build folder) appears.
    private static let maximumUntrackedPreviews = 50

    static func loadSnapshot(projectPath: String, bookmarkData: Data?) -> ProjectChangesSnapshot {
        // Resolving the bookmark is slow, and this runs every few seconds, so open the folder
        // once for the whole snapshot. Everything inside passes no bookmark.
        ProjectFileAccess.withSecurityScope(bookmarkData: bookmarkData) {
            loadSnapshotInScope(projectPath: projectPath)
        }
    }

    /// Caller must already hold the project's security scope.
    private static func loadSnapshotInScope(projectPath: String) -> ProjectChangesSnapshot {
        guard ProjectFileAccess.kind(atPath: projectPath, bookmarkData: nil) == .directory else {
            return ProjectChangesSnapshot(
                projectPath: projectPath,
                errorMessage: "Project folder not found"
            )
        }

        guard DeveloperToolPaths.gitExecutable != nil else {
            return ProjectChangesSnapshot(
                projectPath: projectPath,
                errorMessage: "Git isn't installed"
            )
        }

        func git(_ arguments: [String]) -> String {
            GitClient.output(arguments, in: projectPath, bookmarkData: nil) ?? ""
        }

        guard GitClient.isRepository(projectPath, bookmarkData: nil) else {
            return ProjectChangesSnapshot(
                projectPath: projectPath,
                errorMessage: "No git repository found"
            )
        }

        // Status paths start at the repository's root, but the project may be a folder inside
        // it. Remove that prefix so every path here is relative to the project.
        let prefix = git(["rev-parse", "--show-prefix"]).trimmingCharacters(in: .newlines)
        let entries = parseStatus(
            git(["status", "--porcelain=v1", "-z", "--untracked-files=all", "--", "."]),
            removingPrefix: prefix
        )
        let diffs = entries.isEmpty
            ? [:]
            : parseDiff(
                GitClient.workingTreeDiff(projectPath, bookmarkData: nil) ?? "",
                maximumLinesPerFile: maximumLinesPerFile
            )
        var untrackedCount = 0

        let files = entries.map { entry -> ProjectChangedFile in
            let diff: FileDiff

            if entry.status == "??" {
                untrackedCount += 1
                diff = untrackedCount <= maximumUntrackedPreviews
                    ? untrackedFilePreview(path: entry.path, projectPath: projectPath)
                    : FileDiff(lines: [note("New file. Not previewed, because there are many new files.")])
            } else {
                diff = diffs[entry.path] ?? FileDiff(lines: [note("No text changes to show.")])
            }

            return ProjectChangedFile(
                path: entry.path,
                status: entry.status,
                isStaged: entry.isStaged,
                hasUnstagedChanges: entry.hasUnstagedChanges,
                additions: diff.additions,
                deletions: diff.deletions,
                diffLines: diff.lines
            )
        }

        let branch = git(["branch", "--show-current"]).trimmingCharacters(in: .whitespacesAndNewlines)

        return ProjectChangesSnapshot(
            projectPath: projectPath,
            files: files,
            branch: branch.isEmpty ? nil : branch
        )
    }

    /// Parses `git status --porcelain=v1 -z`. Entries end with a NUL character, so any file
    /// name works, even one with spaces, quotes, or " -> ".
    static func parseStatus(_ output: String, removingPrefix prefix: String = "") -> [StatusEntry] {
        var entries: [StatusEntry] = []
        var fields = output.split(separator: "\0", omittingEmptySubsequences: true)[...]

        while let field = fields.popFirst() {
            guard field.count >= 4 else {
                continue
            }

            let index = field[field.startIndex]
            let worktree = field[field.index(after: field.startIndex)]
            var path = String(field.dropFirst(3))

            // A rename or copy has a second field holding the old path.
            if index == "R" || index == "C" || worktree == "R" || worktree == "C" {
                _ = fields.popFirst()
            }

            if !prefix.isEmpty, path.hasPrefix(prefix) {
                path.removeFirst(prefix.count)
            }

            let isUntracked = index == "?"

            entries.append(StatusEntry(
                path: path,
                status: String([index, worktree]).trimmingCharacters(in: .whitespaces),
                isStaged: !isUntracked && index != " ",
                hasUnstagedChanges: isUntracked || worktree != " "
            ))
        }

        return entries
    }

    /// Splits one combined diff into lines for each file, keyed by path.
    static func parseDiff(_ diff: String) -> [String: [ProjectDiffLine]] {
        parseDiff(diff, maximumLinesPerFile: .max).mapValues(\.lines)
    }

    /// Like `parseDiff(_:)`, but stops keeping a file's lines past `maximumLinesPerFile`, adding
    /// a note in their place. They're still counted, so the totals stay right.
    static func parseDiff(_ diff: String, maximumLinesPerFile: Int) -> [String: FileDiff] {
        var files: [String: FileDiff] = [:]
        var file = FileDiff()
        var lineCount = 0
        var oldPath: String?
        var newPath: String?
        var oldLine = 0
        var newLine = 0
        // How many lines are left in the current hunk. Counting them is the only reliable way
        // to tell a header from content: deleting the line "-- note" shows up as "--- note",
        // which looks just like a file header.
        var oldRemaining = 0
        var newRemaining = 0

        func finishFile() {
            if let path = newPath ?? oldPath, lineCount > 0 {
                if lineCount > maximumLinesPerFile {
                    file.lines.append(moreLinesNote(lineCount - maximumLinesPerFile, id: maximumLinesPerFile))
                }

                files[path] = file
            }

            file = FileDiff()
            lineCount = 0
            oldPath = nil
            newPath = nil
        }

        // The content is only built for lines that are kept.
        func append(_ content: @autoclosure () -> String, _ kind: ProjectDiffLine.Kind, old: Int? = nil, new: Int? = nil) {
            switch kind {
            case .added: file.additions += 1
            case .removed: file.deletions += 1
            case .context, .hunk, .note: break
            }

            lineCount += 1

            guard lineCount <= maximumLinesPerFile else {
                return
            }

            file.lines.append(ProjectDiffLine(
                id: file.lines.count,
                oldLine: old,
                newLine: new,
                content: content(),
                kind: kind
            ))
        }

        // Split only on "\n". Swift treats "\r\n" as one character, so splitting by Character
        // wouldn't split files with Windows line endings at all.
        for rawLine in diff.components(separatedBy: "\n") {
            let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine

            if oldRemaining > 0 || newRemaining > 0 {
                switch line.first {
                case "+":
                    append(String(line.dropFirst()), .added, new: newLine)
                    newLine += 1
                    newRemaining -= 1
                case "-":
                    append(String(line.dropFirst()), .removed, old: oldLine)
                    oldLine += 1
                    oldRemaining -= 1
                case "\\":
                    append(String(line.dropFirst(2)), .note)
                default:
                    append(String(line.dropFirst()), .context, old: oldLine, new: newLine)
                    oldLine += 1
                    newLine += 1
                    oldRemaining -= 1
                    newRemaining -= 1
                }
            } else if line.hasPrefix("diff --git ") {
                finishFile()
            } else if line.hasPrefix("--- ") {
                oldPath = headerPath(line, sidePrefix: "a/")
            } else if line.hasPrefix("+++ ") {
                newPath = headerPath(line, sidePrefix: "b/")
            } else if line.hasPrefix("@@"), let hunk = parseHunkHeader(line) {
                oldLine = hunk.oldStart
                newLine = hunk.newStart
                oldRemaining = hunk.oldCount
                newRemaining = hunk.newCount
                append(line, .hunk)
            } else if line.hasPrefix("\\ ") {
                append(String(line.dropFirst(2)), .note)
            }
        }

        finishFile()
        return files
    }

    private static func headerPath(_ line: String, sidePrefix: String) -> String? {
        var path = String(line.dropFirst(4))

        // Git adds a tab after a path that contains spaces, and quotes one with special
        // characters.
        if path.hasSuffix("\t") {
            path.removeLast()
        }

        path = path.trimmingCharacters(in: CharacterSet(charactersIn: "\""))

        guard path != "/dev/null" else {
            return nil
        }

        return path.hasPrefix(sidePrefix) ? String(path.dropFirst(sidePrefix.count)) : path
    }

    private static let hunkRegex = try? NSRegularExpression(
        pattern: #"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@"#
    )

    private static func parseHunkHeader(
        _ line: String
    ) -> (oldStart: Int, oldCount: Int, newStart: Int, newCount: Int)? {
        guard let match = hunkRegex?.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else {
            return nil
        }

        func number(_ group: Int) -> Int? {
            Range(match.range(at: group), in: line).flatMap { Int(line[$0]) }
        }

        guard let oldStart = number(1), let newStart = number(3) else {
            return nil
        }

        // The count is left out when it's 1.
        return (oldStart, number(2) ?? 1, newStart, number(4) ?? 1)
    }

    /// Caller must already hold the project's security scope.
    private static func untrackedFilePreview(path: String, projectPath: String) -> FileDiff {
        let fullPath = (projectPath as NSString).appendingPathComponent(path)

        guard let text = ProjectFileAccess.readTextContent(
            atPath: fullPath,
            bookmarkData: nil,
            maxBytes: 120_000
        ) else {
            return FileDiff(lines: [note("New file. It's too large to preview, or it isn't text.")])
        }

        var lines = text.components(separatedBy: "\n")

        // A newline at the end of the file isn't an extra line.
        if lines.last?.isEmpty == true {
            lines.removeLast()
        }

        var shown = lines.prefix(maximumLinesPerFile).enumerated().map { index, line in
            ProjectDiffLine(id: index, oldLine: nil, newLine: index + 1, content: line, kind: .added)
        }

        if lines.count > maximumLinesPerFile {
            shown.append(moreLinesNote(lines.count - maximumLinesPerFile, id: maximumLinesPerFile))
        }

        return FileDiff(lines: shown, additions: lines.count)
    }

    private static func moreLinesNote(_ count: Int, id: Int) -> ProjectDiffLine {
        ProjectDiffLine(
            id: id,
            oldLine: nil,
            newLine: nil,
            content: "… \(count.formatted()) more lines not shown",
            kind: .note
        )
    }

    private static func note(_ text: String) -> ProjectDiffLine {
        ProjectDiffLine(oldLine: nil, newLine: nil, content: text, kind: .note)
    }
}
