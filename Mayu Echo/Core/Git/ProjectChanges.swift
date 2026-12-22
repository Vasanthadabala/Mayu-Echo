import AppKit
import Combine
import Foundation

nonisolated struct ProjectChangesSnapshot: Equatable, Sendable {
    var projectPath: String?
    var files: [ProjectChangedFile] = []
    var branch: String?
    var errorMessage: String?
    /// What to do about it, or what would show here.
    var errorDetail = "Changes appear here for projects that use Git."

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
    /// The path a renamed file had in the last commit.
    let originalPath: String?
    let status: String
    /// Some or all of this file's changes will be in the next commit.
    let isStaged: Bool
    /// Some or all of this file's changes are not staged.
    let hasUnstagedChanges: Bool
    let additions: Int
    let deletions: Int
    let diffLines: [ProjectDiffLine]

    /// - Parameter id: The path, unless git lists the path twice and this is the second row.
    init(
        id: String? = nil,
        path: String,
        originalPath: String? = nil,
        status: String,
        isStaged: Bool = false,
        hasUnstagedChanges: Bool = true,
        additions: Int,
        deletions: Int,
        diffLines: [ProjectDiffLine]
    ) {
        self.id = id ?? path
        self.path = path
        self.originalPath = originalPath
        self.status = status
        self.isStaged = isStaged
        self.hasUnstagedChanges = hasUnstagedChanges
        self.additions = additions
        self.deletions = deletions
        self.diffLines = diffLines
    }

    /// What discarding this file's changes does, or nil if they can't be discarded on their own.
    var discard: FileDiscard? {
        FileDiscard(status: status, originalPath: originalPath)
    }

    /// A merge left the file for the user to resolve.
    var hasConflict: Bool {
        ProjectGitChangeLoader.isConflict(status)
    }

    /// The deletion is staged, so git isn't tracking anything at this path.
    var isDeletedInIndex: Bool {
        isStaged && status.hasPrefix("D")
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
    /// Git doesn't know who the commit is by, so the panel asks.
    @Published var needsIdentity = false
    /// The result of the last git action, shown in the panel.
    @Published var actionMessage: String?
    /// False from when a project is chosen until Git has answered once, so the panel doesn't
    /// say everything is committed before it knows. It changes once per project.
    @Published private(set) var hasLoaded = true

    static let committedMessage = "Committed."

    /// Whether `actionMessage` is Git's account of what went wrong.
    var actionFailed: Bool {
        actionMessage != nil && actionMessage != Self.committedMessage
    }

    private var projectPath: String?
    private var bookmarkData: Data?
    private var refreshTask: Task<Void, Never>?
    private var pollingTask: Task<Void, Never>?
    /// What Git said when `snapshot` was made.
    private var fingerprint: ProjectGitChangeLoader.Fingerprint?
    private var lastLoadFailed = false
    /// How long Git took last time.
    private var loadingTime: TimeInterval = 0
    /// The last change asked of Git. Each waits for the one before: Git allows one at a time, and
    /// a second one started meanwhile failed.
    private var lastAction: Task<Void, Never>?

    deinit {
        refreshTask?.cancel()
        pollingTask?.cancel()
    }

    func configure(projectPath: String?, bookmarkData: Data?) {
        let hasNewPermission = self.bookmarkData != bookmarkData
        self.bookmarkData = bookmarkData

        guard self.projectPath != projectPath else {
            if hasNewPermission {
                refresh()
            }

            return
        }

        self.projectPath = projectPath
        refreshTask?.cancel()
        pollingTask?.cancel()
        actionMessage = nil
        hasLoaded = projectPath == nil
        fingerprint = nil
        lastLoadFailed = false
        loadingTime = 0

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

        let current = snapshot
        let fingerprint = fingerprint
        let started = Date()

        refreshTask = Task { [weak self] in
            // Compared there too: with a big diff, comparing every few seconds on the main
            // thread made the app hitch.
            let (result, isDifferent) = await BlockingWork.run(qos: .utility) {
                let result = ProjectGitChangeLoader.load(projectPath: projectPath, bookmarkData: bookmark, unless: fingerprint)
                return (result, result.map { $0.snapshot != current } ?? false)
            }

            guard !Task.isCancelled, let self else {
                return
            }

            self.loadingTime = Date().timeIntervalSince(started)
            self.isLoading = false

            // Git can fail once, as when something else is changing the repository. That used to
            // look like there were no changes at all. It's only said if it happens again.
            let isPassingFailure = result?.failed == true && !self.lastLoadFailed && self.hasLoaded
            self.lastLoadFailed = result?.failed == true

            // Only publish real changes, so an idle panel doesn't redraw every few seconds.
            if let result, !isPassingFailure {
                self.fingerprint = result.fingerprint

                if isDifferent {
                    self.snapshot = result.snapshot
                }
            }

            if !self.hasLoaded {
                self.hasLoaded = true
            }
        }
    }

    private func startPolling() {
        refresh()

        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                // Less often where it takes long, so it's never at it more than a tenth of the time.
                let pause = min(max(3, (self?.loadingTime ?? 0) * 10), 60)
                try? await Task.sleep(for: .seconds(pause))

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
        runAction([Self.stageCommand(file.path)])
    }

    /// Literal paths, here and in `unstageCommand`: as a pattern, "[id].tsx" also matches
    /// "i.tsx", and git would stage that file too.
    nonisolated static func stageCommand(_ path: String) -> [String] {
        ["--literal-pathspecs", "add", "-A", "--", path]
    }

    /// Takes a file out of the next commit. The file itself doesn't change.
    func unstage(_ file: ProjectChangedFile) {
        guard let projectPath else {
            return
        }

        let bookmark = bookmarkData
        // A renamed file's old path too. Otherwise its deletion stayed staged, and the row split
        // in two.
        let paths = [file.path] + (file.originalPath.map { [$0] } ?? [])

        change {
            let result = GitClient.run(
                Self.unstageCommand(paths, hasCommits: GitClient.hasCommits(projectPath, bookmarkData: bookmark)),
                in: projectPath,
                bookmarkData: bookmark,
                timeout: 900
            )
            return result.succeeded ? nil : result.failureMessage
        }
    }

    /// Takes files out of the next commit. The files themselves don't change.
    nonisolated static func unstageCommand(_ paths: [String], hasCommits: Bool) -> [String] {
        // `restore --staged` compares with the last commit, so it fails in a new repository.
        // There, `rm` needs `--force` for a file edited after it was staged. With `--cached`
        // it still only changes the index.
        ["--literal-pathspecs"]
            + (hasCommits ? ["restore", "--staged", "--"] : ["rm", "--cached", "--quiet", "--force", "--"])
            + paths
    }

    /// `git restore .` — DISCARDS all uncommitted edits to tracked files. Untracked files are
    /// deliberately left alone (no `git clean`), so this can't delete work git never saw.
    /// Callers must confirm with the user first.
    ///
    /// In two steps: unstage, then restore. In one (`--staged --worktree`), git also deletes
    /// new files that were staged, because the last commit doesn't have them. Unstaged first,
    /// they're untracked again, and kept.
    func revertAllTrackedChanges() {
        runDiscard { ProjectChangesViewModel.discardAll(in: $0, bookmarkData: $1) }
    }

    nonisolated static let discardCommands = [
        ["restore", "--staged", "--", "."],
        ["restore", "--worktree", "--", "."]
    ]

    /// Runs `discardCommands`, except that a file in the folder at a path the index has
    /// deleted is left as it is. After `git rm --cached`, or where a new file took a renamed
    /// file's old path, git isn't tracking what's there, and the second command would replace
    /// content git never saw. The deletion is still unstaged, so the file then shows as
    /// modified.
    ///
    /// - Returns: What went wrong, or nil.
    nonisolated static func discardAll(in projectPath: String, bookmarkData: Data?) -> String? {
        // Opened once. Everything inside passes no bookmark.
        ProjectFileAccess.withSecurityScope(bookmarkData: bookmarkData) {
            func git(_ arguments: [String]) -> GitResult {
                GitClient.run(arguments, in: projectPath, bookmarkData: nil, timeout: 900)
            }

            // Before the first commit there's nothing to go back to, and `restore` fails with
            // "could not resolve HEAD". Everything is unstaged, and the files stay as they are.
            guard GitClient.hasCommits(projectPath, bookmarkData: nil) else {
                let unstaged = git(["rm", "--cached", "-r", "--quiet", "--force", "--ignore-unmatch", "--", "."])
                return unstaged.succeeded ? nil : unstaged.failureMessage
            }

            if let operation = GitClient.operationInProgress(projectPath, bookmarkData: nil) {
                return "A \(operation.name) is in progress, so nothing was discarded. Finish it, or run “\(operation.abort)” in the terminal to go back to before it."
            }

            // Without rename detection, a renamed file's old path counts as deleted too.
            let deleted = git([
                "diff", "--cached", "--name-only", "--diff-filter=D", "--no-renames", "-z", "--relative", "--", "."
            ])

            guard deleted.succeeded else {
                return deleted.failureMessage
            }

            let kept = deleted.output
                .split(separator: "\0")
                .map(String.init)
                .filter { FileDiscard.isOnDisk($0, in: projectPath) }

            let unstaged = git(discardCommands[0])

            guard unstaged.succeeded else {
                return unstaged.failureMessage
            }

            guard !kept.isEmpty else {
                let restored = git(discardCommands[1])
                return restored.succeeded ? nil : restored.failureMessage
            }

            // The paths to skip go in a file. A whole folder taken out of git can be more of
            // them than a command line holds.
            let list = FileManager.default.temporaryDirectory
                .appendingPathComponent("mayu-discard-\(UUID().uuidString)")
            let pathspecs = ["."] + kept.map { ":(exclude,literal)\($0)" }

            defer { try? FileManager.default.removeItem(at: list) }

            do {
                try Data(pathspecs.joined(separator: "\0").utf8).write(to: list)
            } catch {
                return error.localizedDescription
            }

            let restored = git(["restore", "--worktree", "--pathspec-from-file=\(list.path)", "--pathspec-file-nul"])
            return restored.succeeded ? nil : restored.failureMessage
        }
    }

    /// DISCARDS one file's uncommitted changes: see `FileDiscard`. Callers must confirm with
    /// the user first, with the wording for `file.discard`.
    func discard(_ file: ProjectChangedFile) {
        runDiscard { FileDiscard.run(file, in: $0, bookmarkData: $1) }
    }

    /// Whether `discard` would keep the file that's in the folder: see
    /// `FileDiscard.keepsFileOnDisk`. For the confirmation's wording.
    func discardKeepsFileOnDisk(_ file: ProjectChangedFile) -> Bool {
        guard let projectPath else {
            return false
        }

        return FileDiscard.keepsFileOnDisk(file, in: projectPath, bookmarkData: bookmarkData)
    }

    /// Runs a discard off the main thread, then shows what went wrong, if anything.
    private func runDiscard(
        _ discard: @escaping @Sendable (_ projectPath: String, _ bookmarkData: Data?) -> String?
    ) {
        guard let projectPath else {
            return
        }

        let bookmark = bookmarkData
        change { discard(projectPath, bookmark) }
    }

    /// Changes the repository off the main thread, once any earlier change is done, then shows
    /// what went wrong, if anything.
    private func change(_ action: @escaping @Sendable () -> String?) {
        let projectPath = projectPath
        let previous = lastAction

        lastAction = Task { [weak self] in
            await previous?.value
            let failure = await BlockingWork.run { action() }

            guard let self, self.projectPath == projectPath else {
                return
            }

            self.actionMessage = failure
            self.refresh()
        }
    }

    /// Commits the staged changes. If nothing is staged, stages everything first; the commit
    /// button says so.
    ///
    /// - Parameter author: Who to commit as from now on, when Git didn't know.
    /// - Returns: Whether the commit succeeded, so the caller knows to clear the message.
    func commit(message: String, author: (name: String, email: String)? = nil) async -> Bool {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let projectPath, !trimmed.isEmpty, !isCommitting else {
            return false
        }

        let showedNothingStaged = snapshot.stagedCount == 0
        let bookmark = bookmarkData
        let identity = author.map { author in
            // For every project: the app's own settings, which its terminal and the agent use too.
            [
                ["config", "--global", "user.name", author.name.trimmingCharacters(in: .whitespaces)],
                ["config", "--global", "user.email", author.email.trimmingCharacters(in: .whitespaces)]
            ]
        } ?? []

        isCommitting = true

        if author == nil {
            let hasIdentity = await BlockingWork.run {
                GitClient.hasIdentity(projectPath, bookmarkData: bookmark)
            }

            guard hasIdentity else {
                isCommitting = false
                needsIdentity = self.projectPath == projectPath
                return false
            }
        }

        let previous = lastAction
        let work = Task {
            // A file staged just before has to be in it.
            await previous?.value

            // Asked of Git, not taken from the list, which can be a moment old: with a file staged
            // just before, everything else was staged and committed along with it.
            let stagesEverything = await BlockingWork.run {
                showedNothingStaged && !GitClient.hasStagedChanges(projectPath, bookmarkData: bookmark)
            }

            return await Self.run(
                identity
                    + (stagesEverything ? [["add", "-A", "--", "."]] : [])
                    + [["-c", "user.useConfigOnly=true", "commit", "-m", trimmed]],
                in: projectPath,
                bookmarkData: bookmark
            )
        }
        lastAction = Task { _ = await work.value }
        let failure = await work.value
        isCommitting = false

        // The user may have switched projects while a slow commit hook was running.
        if self.projectPath == projectPath {
            actionMessage = failure ?? Self.committedMessage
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

        let bookmark = bookmarkData
        change { Self.runInOrder(commands, in: projectPath, bookmarkData: bookmark) }
    }

    /// Runs commands in order and stops at the first failure, returning its message.
    private static func run(
        _ commands: [[String]],
        in projectPath: String,
        bookmarkData: Data?
    ) async -> String? {
        // On a thread of its own: it can wait on hooks for minutes.
        await BlockingWork.run {
            runInOrder(commands, in: projectPath, bookmarkData: bookmarkData)
        }
    }

    nonisolated private static func runInOrder(
        _ commands: [[String]],
        in projectPath: String,
        bookmarkData: Data?
    ) -> String? {
        for command in commands {
            // The user asked for these, and a commit's hooks (tests, linters) can take a while, so
            // allow much longer than the usual git time limit.
            let result = GitClient.run(command, in: projectPath, bookmarkData: bookmarkData, timeout: 900)

            if !result.succeeded {
                return result.failureMessage
            }
        }

        return nil
    }
}

/// What discarding one changed file does to it. The confirmation's wording depends on it.
///
/// A file with a merge conflict has none: going back to the last commit would quietly drop
/// the other side's changes from the merge.
nonisolated enum FileDiscard: Equatable, Sendable {
    /// The last commit has the file, so it goes back to that. A deleted file comes back.
    case restore
    /// The file was renamed, so it also goes back to the path it had in the last commit.
    case renameBack(to: String)
    /// A new file. Git has nothing to go back to, so it moves to the Trash.
    case trash
    /// A new file that was staged and is already gone from the folder. It only leaves the
    /// next commit.
    case unstage

    /// - Parameter status: Git's status letters, as in `ProjectChangedFile.status`.
    init?(status: String, originalPath: String?) {
        guard !ProjectGitChangeLoader.isConflict(status) else {
            return nil
        }

        if let originalPath {
            self = .renameBack(to: originalPath)
        } else if status != "??", !status.contains(where: { "ACR".contains($0) }) {
            self = .restore
        } else {
            // Untracked, added, copied, or renamed from outside the project.
            self = status.count == 2 && status.hasSuffix("D") ? .unstage : .trash
        }
    }

    /// Whether anything is at this path in the project. Unlike `fileExists`, true for a link
    /// that leads nowhere.
    static func isOnDisk(_ path: String, in projectPath: String) -> Bool {
        let fullPath = URL(fileURLWithPath: projectPath).appendingPathComponent(path).path
        return (try? FileManager.default.attributesOfItem(atPath: fullPath)) != nil
    }

    /// Whether discarding `file` would leave what's in the folder alone: git has the file as
    /// deleted, but something is at its path (see `restore` in `run`). The confirmation has to
    /// say so, or it would promise a file from the last commit that the user doesn't get.
    static func keepsFileOnDisk(_ file: ProjectChangedFile, in projectPath: String, bookmarkData: Data?) -> Bool {
        // Only then is the folder opened, which is slow.
        file.isDeletedInIndex && ProjectFileAccess.withSecurityScope(bookmarkData: bookmarkData) {
            isOnDisk(file.path, in: projectPath)
        }
    }

    /// Discards `file`'s uncommitted changes, staged or not.
    ///
    /// Like `discardCommands`, this unstages first and restores second, so git never deletes
    /// a file. Anything the last commit doesn't have moves to the Trash instead.
    ///
    /// - Parameter moveToTrash: Replaced in tests, which would otherwise fill the real Trash.
    /// - Returns: What went wrong, or nil.
    static func run(
        _ file: ProjectChangedFile,
        in projectPath: String,
        bookmarkData: Data?,
        moveToTrash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    ) -> String? {
        // Opened once, for git and for the Trash. Everything inside passes no bookmark.
        ProjectFileAccess.withSecurityScope(bookmarkData: bookmarkData) {
            let paths = [file.path] + (file.originalPath.map { [$0] } ?? [])

            // Literal paths: as a pattern, "[id].tsx" also matches "i.tsx", and git would
            // discard that file's changes as well.
            func git(_ arguments: [String]) -> GitResult {
                GitClient.run(["--literal-pathspecs"] + arguments, in: projectPath, bookmarkData: nil)
            }

            func trash(_ path: String) -> String? {
                guard isOnDisk(path, in: projectPath) else {
                    return nil
                }

                do {
                    try moveToTrash(URL(fileURLWithPath: projectPath).appendingPathComponent(path))
                    return nil
                } catch {
                    return "Couldn’t move \(path) to the Trash. \(error.localizedDescription)"
                }
            }

            /// - Parameter keepingFileOnDisk: For a path the index had no file at. A file
            ///   there now is one git wasn't tracking, so git couldn't bring it back. It's
            ///   left as it is, and shows up as a change to the restored file.
            func restore(_ path: String, keepingFileOnDisk: Bool) -> String? {
                if keepingFileOnDisk, isOnDisk(path, in: projectPath) {
                    return nil
                }

                let result = git(["restore", "--worktree", "--", path])
                return result.succeeded ? nil : result.failureMessage
            }

            // Check the file again: an agent may be at work here, and the file may have changed
            // while the confirmation was open. A new file the user was told goes to the Trash
            // could since have been committed and edited, and those edits would be lost.
            let prefix = (GitClient.output(["rev-parse", "--show-prefix"], in: projectPath, bookmarkData: nil) ?? "")
                .trimmingCharacters(in: .newlines)
            let status = git(["status", "--porcelain=v1", "-z", "--untracked-files=all", "--"] + paths)

            guard status.succeeded else {
                return status.failureMessage
            }

            let entries = ProjectGitChangeLoader.parseStatus(status.output, removingPrefix: prefix)

            guard let discard = file.discard,
                  let entry = entries.first(where: { $0.path == file.path && $0.discard == discard }) else {
                return "\(file.path) has changed since, so nothing was discarded."
            }

            if entry.status != "??" {
                let result = GitClient.run(
                    ProjectChangesViewModel.unstageCommand(
                        paths,
                        hasCommits: GitClient.hasCommits(projectPath, bookmarkData: nil)
                    ),
                    in: projectPath,
                    bookmarkData: nil
                )

                guard result.succeeded else {
                    return result.failureMessage
                }
            }

            switch discard {
            case .unstage:
                return nil
            case .trash:
                return trash(file.path)
            case .renameBack(let originalPath):
                // The new name goes first. On a disk that ignores case, "README" and "Readme"
                // are one file, which would look like a file in the old name's place.
                if let failure = trash(file.path) {
                    return failure
                }

                return restore(originalPath, keepingFileOnDisk: true)
            case .restore:
                return restore(file.path, keepingFileOnDisk: entry.isDeletedInIndex)
            }
        }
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
        /// The path a renamed file had in the last commit.
        var originalPath: String?

        var discard: FileDiscard? {
            FileDiscard(status: status, originalPath: originalPath)
        }

        /// The deletion is staged, so git isn't tracking anything at this path.
        var isDeletedInIndex: Bool {
            isStaged && status.hasPrefix("D")
        }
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

    /// What Git said, in brief, to tell whether it's saying the same again. Going through a big
    /// diff line by line every few seconds only to find that nothing changed kept a core busy.
    struct Fingerprint: Equatable, Sendable {
        fileprivate let status: String
        fileprivate let diffHash: Int
        /// New files aren't in the diff, so their dates and sizes stand in for what's in them.
        fileprivate let untracked: [String]
    }

    struct Loaded: Sendable {
        let snapshot: ProjectChangesSnapshot
        var fingerprint: Fingerprint?
        /// Git couldn't say, so `snapshot` only holds the reason.
        var failed = false
    }

    /// Reads the changes, or returns nil if they're the ones `fingerprint` is of.
    static func load(projectPath: String, bookmarkData: Data?, unless fingerprint: Fingerprint?) -> Loaded? {
        // Resolving the bookmark is slow, and this runs every few seconds, so open the folder
        // once for the whole snapshot. Everything inside passes no bookmark.
        ProjectFileAccess.withSecurityScope(bookmarkData: bookmarkData) {
            loadInScope(projectPath: projectPath, unless: fingerprint)
        }
    }

    /// Caller must already hold the project's security scope.
    private static func loadInScope(projectPath: String, unless fingerprint: Fingerprint?) -> Loaded? {
        guard ProjectFileAccess.kind(atPath: projectPath, bookmarkData: nil) == .directory else {
            return Loaded(snapshot: ProjectChangesSnapshot(
                projectPath: projectPath,
                errorMessage: "Project folder not found",
                errorDetail: "It may have been moved, renamed or deleted. If it’s back, choose it with Open project."
            ))
        }

        guard DeveloperToolPaths.gitExecutable != nil else {
            return Loaded(snapshot: ProjectChangesSnapshot(
                projectPath: projectPath,
                errorMessage: "Git isn’t installed",
                errorDetail: "Install Xcode or its Command Line Tools to see changes here."
            ))
        }

        // Each of these starts a process, every few seconds, so one answers as much as it can.
        let place = GitClient.output(["rev-parse", "--is-inside-work-tree", "--show-prefix"], in: projectPath, bookmarkData: nil)?
            .split(separator: "\n", omittingEmptySubsequences: false)

        guard let place, place.first == "true" else {
            return Loaded(snapshot: ProjectChangesSnapshot(
                projectPath: projectPath,
                errorMessage: "No Git repository found"
            ))
        }

        let status = GitClient.run(
            ["status", "--porcelain=v1", "--branch", "-z", "--untracked-files=all", "--", "."],
            in: projectPath,
            bookmarkData: nil
        )

        guard status.succeeded else {
            return Loaded(
                snapshot: ProjectChangesSnapshot(
                    projectPath: projectPath,
                    errorMessage: "Git couldn’t list the changes",
                    errorDetail: status.failureMessage
                ),
                failed: true
            )
        }

        // Status paths start at the repository's root, but the project may be a folder inside
        // it. Remove that prefix so every path here is relative to the project.
        let prefix = place.count > 1 ? String(place[1]) : ""
        let (head, changes) = splitBranch(from: status.output)
        let entries = parseStatus(changes, removingPrefix: prefix)
        let diff = entries.isEmpty
            ? ""
            : GitClient.workingTreeDiff(projectPath, bookmarkData: nil, hasCommits: head.hasCommits) ?? ""
        let next = Fingerprint(
            status: status.output,
            diffHash: diff.hashValue,
            untracked: entries.lazy
                .filter { $0.status == "??" }
                .prefix(maximumUntrackedPreviews)
                .map { signature(ofFileAt: (projectPath as NSString).appendingPathComponent($0.path)) }
        )

        guard next != fingerprint else {
            return nil
        }

        let diffs = parseDiff(diff, maximumLinesPerFile: maximumLinesPerFile)
        var untrackedCount = 0
        var listedPaths: Set<String> = []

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
                // After `git rm --cached`, a file still in the folder is listed twice: as
                // deleted, and as new. Sharing an ID, the two rows would expand as one.
                id: listedPaths.insert(entry.path).inserted ? nil : "\(entry.path)\0\(entry.status)",
                path: entry.path,
                originalPath: entry.originalPath,
                status: entry.status,
                isStaged: entry.isStaged,
                hasUnstagedChanges: entry.hasUnstagedChanges,
                additions: diff.additions,
                deletions: diff.deletions,
                diffLines: diff.lines
            )
        }

        return Loaded(
            snapshot: ProjectChangesSnapshot(projectPath: projectPath, files: files, branch: head.branch),
            fingerprint: next
        )
    }

    private static func signature(ofFileAt path: String) -> String {
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
        return "\(attributes?[.size] as? Int ?? -1) \(modified)"
    }

    /// Takes the first entry off `git status --branch -z`: "## main...origin/main [ahead 1]",
    /// "## No commits yet on main", or "## HEAD (no branch)".
    static func splitBranch(from output: String) -> (head: (branch: String?, hasCommits: Bool), changes: String) {
        guard output.hasPrefix("## ") else {
            return ((nil, true), output)
        }

        let end = output.firstIndex(of: "\0") ?? output.endIndex
        var name = String(output[..<end].dropFirst(3))
        let changes = end < output.endIndex ? String(output[output.index(after: end)...]) : ""
        let beforeFirstCommit = "No commits yet on "
        let hasCommits = !name.hasPrefix(beforeFirstCommit)

        if !hasCommits {
            name.removeFirst(beforeFirstCommit.count)
        }

        if name == "HEAD (no branch)" {
            return ((nil, hasCommits), changes)
        }

        // A branch's name can't have two dots in a row, or a space.
        if let upstream = name.range(of: "...") {
            name = String(name[..<upstream.lowerBound])
        }

        return ((name, hasCommits), changes)
    }

    /// Whether status letters, as in `StatusEntry.status`, mean a merge conflict. Most have a
    /// "U", but a file added on both sides is "AA", and one deleted on both is "DD".
    static func isConflict(_ status: String) -> Bool {
        status.contains("U") || status == "AA" || status == "DD"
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
            var originalPath: String?

            // A rename or copy has a second field holding the old path.
            if index == "R" || index == "C" || worktree == "R" || worktree == "C" {
                let source = fields.popFirst().map(String.init)

                // What a file was copied from is still there, so only a rename can go back.
                if index == "R" {
                    originalPath = source
                }
            }

            if !prefix.isEmpty {
                if path.hasPrefix(prefix) {
                    path.removeFirst(prefix.count)
                }

                // A file renamed into the project from elsewhere in the repository is a new
                // file as far as the project goes.
                originalPath = originalPath.flatMap { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : nil }
            }

            let isUntracked = index == "?"

            entries.append(StatusEntry(
                path: path,
                status: String([index, worktree]).trimmingCharacters(in: .whitespaces),
                isStaged: !isUntracked && index != " ",
                hasUnstagedChanges: isUntracked || worktree != " ",
                originalPath: originalPath
            ))
        }

        return entries
    }

    /// Splits one combined diff into lines for each file, keyed by path. Stops keeping a file's
    /// lines past `maximumLinesPerFile`, adding a note in their place. They're still counted, so
    /// the totals stay right.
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
