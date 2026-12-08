import Foundation
import Testing
@testable import Mayu_Echo

/// Discarding and staging from the Changes panel.
struct DiscardFileTests {
    /// A git repository, and a folder that stands in for the Trash so tests don't fill the
    /// real one.
    private struct Repository {
        let project: TemporaryProject
        let trash: TemporaryProject

        /// - Parameter committed: The files in the first commit. With none, nothing is committed.
        init(committed: [String: String] = [:]) throws {
            project = try TemporaryProject(committed)
            trash = try TemporaryProject([:])

            try #require(git("init", "--quiet", "--initial-branch=main").succeeded)

            if !committed.isEmpty {
                try #require(git("add", "-A").succeeded)
                try #require(git("commit", "--quiet", "-m", "First").succeeded)
            }
        }

        @discardableResult
        func git(_ arguments: String...) -> GitResult {
            git(arguments)
        }

        @discardableResult
        func git(_ arguments: [String]) -> GitResult {
            GitClient.run(
                ["-c", "user.name=Test", "-c", "user.email=test@example.com"] + arguments,
                in: project.context.rootPath,
                bookmarkData: nil
            )
        }

        /// The Changes panel's rows.
        var files: [ProjectChangedFile] {
            ProjectGitChangeLoader.loadSnapshot(projectPath: project.context.rootPath, bookmarkData: nil).files
        }

        /// What the Changes panel lists, like "M tracked.txt".
        var changes: [String] {
            files.map { "\($0.status) \($0.path)" }
        }

        /// The panel's row for a file. A path can have two: see `aFileThatTookADeletedFilesPlaceIsKept`.
        func file(_ path: String, status: String? = nil) throws -> ProjectChangedFile {
            try #require(files.first { $0.path == path && (status == nil || $0.status == status) })
        }

        /// - Returns: The message the panel would show, or nil if it worked.
        func discard(_ file: ProjectChangedFile) -> String? {
            FileDiscard.run(file, in: project.context.rootPath, bookmarkData: nil) { url in
                try FileManager.default.moveItem(at: url, to: trash.url(url.lastPathComponent))
            }
        }

        /// - Returns: The message the panel would show, or nil if it worked.
        func discardAll() -> String? {
            ProjectChangesViewModel.discardAll(in: project.context.rootPath, bookmarkData: nil)
        }
    }

    // MARK: - Files the last commit has

    @Test func aModifiedFileGoesBackToTheLastCommit() throws {
        let repository = try Repository(committed: ["tracked.txt": "original\n", "other.txt": "original\n"])
        let project = repository.project

        project.write("tracked.txt", "staged\n")
        repository.git("add", "tracked.txt")
        project.write("tracked.txt", "edited again\n")
        project.write("other.txt", "not part of this\n")

        let file = try repository.file("tracked.txt")
        #expect(file.discard == .restore)
        #expect(repository.discard(file) == nil)

        #expect(project.read("tracked.txt") == "original\n")
        #expect(project.read("other.txt") == "not part of this\n")
        #expect(repository.changes == ["M other.txt"])
    }

    @Test func aDeletedFileComesBack() throws {
        let repository = try Repository(committed: ["removed.txt": "original\n", "staged.txt": "original\n"])

        try FileManager.default.removeItem(at: repository.project.url("removed.txt"))
        repository.git("rm", "--quiet", "staged.txt")

        for path in ["removed.txt", "staged.txt"] {
            let file = try repository.file(path)
            #expect(file.discard == .restore)
            #expect(repository.discard(file) == nil)
            #expect(repository.project.read(path) == "original\n")
        }

        #expect(repository.changes.isEmpty)
    }

    @Test func aRenameGoesBackToTheOldName() throws {
        let repository = try Repository(committed: ["old.txt": "one\ntwo\nthree\n"])

        repository.git("mv", "old.txt", "new.txt")
        repository.project.write("new.txt", "one\ntwo\nthree\nfour\n")

        let file = try repository.file("new.txt")
        #expect(file.discard == .renameBack(to: "old.txt"))
        #expect(repository.discard(file) == nil)

        #expect(repository.project.read("old.txt") == "one\ntwo\nthree\n")
        #expect(!repository.project.exists("new.txt"))
        #expect(repository.trash.read("new.txt") == "one\ntwo\nthree\nfour\n")
        #expect(repository.changes.isEmpty)
    }

    @Test func aFileWhoseNameLooksLikeAPatternIsDiscardedAlone() throws {
        // As a pattern, "[id].txt" matches "i.txt".
        let repository = try Repository(committed: ["[id].txt": "original\n", "i.txt": "original\n"])

        repository.project.write("[id].txt", "edited\n")
        repository.project.write("i.txt", "edited\n")

        #expect(repository.discard(try repository.file("[id].txt")) == nil)

        #expect(repository.project.read("[id].txt") == "original\n")
        #expect(repository.project.read("i.txt") == "edited\n")
    }

    // MARK: - Files git has no earlier version of

    @Test func aNewFileThatWasStagedMovesToTheTrash() throws {
        let repository = try Repository(committed: ["tracked.txt": "original\n"])

        repository.project.write("new.txt", "staged\n")
        repository.git("add", "new.txt")
        repository.project.write("new.txt", "work git has never saved\n")

        let file = try repository.file("new.txt")
        #expect(file.discard == .trash)
        #expect(repository.discard(file) == nil)

        #expect(!repository.project.exists("new.txt"))
        #expect(repository.trash.read("new.txt") == "work git has never saved\n")
        #expect(repository.changes.isEmpty)
    }

    @Test func anUntrackedFileMovesToTheTrash() throws {
        let repository = try Repository(committed: ["tracked.txt": "original\n"])

        repository.project.write("notes/draft.txt", "work git has never seen\n")

        let file = try repository.file("notes/draft.txt")
        #expect(file.discard == .trash)
        #expect(repository.discard(file) == nil)

        #expect(!repository.project.exists("notes/draft.txt"))
        #expect(repository.trash.read("draft.txt") == "work git has never seen\n")
        #expect(repository.changes.isEmpty)
    }

    @Test func aStagedFileInARepositoryWithNoCommitsMovesToTheTrash() throws {
        let repository = try Repository()

        repository.project.write("new.txt", "staged\n")
        repository.git("add", "new.txt")
        repository.project.write("new.txt", "edited since\n")

        #expect(repository.discard(try repository.file("new.txt")) == nil)

        #expect(!repository.project.exists("new.txt"))
        #expect(repository.trash.read("new.txt") == "edited since\n")
        #expect(repository.changes.isEmpty)
    }

    @Test func aStagedNewFileThatIsAlreadyGoneLeavesTheNextCommit() throws {
        let repository = try Repository(committed: ["tracked.txt": "original\n"])

        repository.project.write("new.txt", "staged\n")
        repository.git("add", "new.txt")
        try FileManager.default.removeItem(at: repository.project.url("new.txt"))

        let file = try repository.file("new.txt")
        #expect(file.discard == .unstage)
        #expect(repository.discard(file) == nil)
        #expect(repository.changes.isEmpty)
    }

    // MARK: - Being careful

    @Test func aFileThatChangedWhileTheConfirmationWasOpenIsLeftAlone() throws {
        let repository = try Repository(committed: ["tracked.txt": "original\n"])

        repository.project.write("new.txt", "first draft\n")
        let confirmed = try repository.file("new.txt")
        #expect(confirmed.discard == .trash)

        // The user was told the file goes to the Trash. Committed and edited since, it would
        // go back to the commit instead, and the edit couldn't be recovered.
        repository.git("add", "new.txt")
        #expect(repository.git("commit", "--quiet", "-m", "Second").succeeded)
        repository.project.write("new.txt", "second draft\n")

        #expect(repository.discard(confirmed) != nil)

        #expect(repository.project.read("new.txt") == "second draft\n")
        #expect(!repository.trash.exists("new.txt"))
    }

    @Test func aFileThatTookADeletedFilesPlaceIsKept() throws {
        let repository = try Repository(committed: ["settings.txt": "original\n"])

        // `rm --cached` leaves the file in the folder, where git no longer tracks it. The
        // panel then lists the path twice: deleted, and new.
        repository.git("rm", "--cached", "--quiet", "settings.txt")
        repository.project.write("settings.txt", "local edits\n")
        #expect(repository.changes == ["D settings.txt", "?? settings.txt"])

        #expect(repository.discard(try repository.file("settings.txt", status: "D")) == nil)

        #expect(repository.project.read("settings.txt") == "local edits\n")
        #expect(repository.changes == ["M settings.txt"])
    }

    @Test func theConfirmationKnowsWhenTheFileInTheFolderWillBeKept() throws {
        let repository = try Repository(committed: [
            "settings.txt": "original\n", "secret.txt": "original\n", "removed.txt": "original\n", "tracked.txt": "original\n"
        ])
        let root = repository.project.context.rootPath

        func keepsFile(_ path: String, status: String? = nil) throws -> Bool {
            FileDiscard.keepsFileOnDisk(try repository.file(path, status: status), in: root, bookmarkData: nil)
        }

        // Out of git but still in the folder: once listed as new too, and once ignored.
        repository.git("rm", "--cached", "--quiet", "settings.txt", "secret.txt")
        repository.project.write(".git/info/exclude", "secret.txt\n")
        // Deleted for real, and only edited.
        repository.git("rm", "--quiet", "removed.txt")
        repository.project.write("tracked.txt", "edited\n")

        #expect(try keepsFile("settings.txt", status: "D"))
        #expect(try keepsFile("secret.txt"))
        #expect(try keepsFile("settings.txt", status: "??") == false)
        #expect(try keepsFile("removed.txt") == false)
        #expect(try keepsFile("tracked.txt") == false)
    }

    @Test func gitsErrorIsReported() throws {
        let repository = try Repository(committed: ["tracked.txt": "original\n"])

        repository.project.write("tracked.txt", "edited\n")
        let file = try repository.file("tracked.txt")

        // As if another git command were running.
        repository.project.write(".git/index.lock", "")

        let message = try #require(repository.discard(file))
        #expect(message.contains("index.lock"))
        #expect(repository.project.read("tracked.txt") == "edited\n")
    }

    // MARK: - Discarding everything

    @Test func discardingEverythingReturnsTrackedFilesAndKeepsNewOnes() throws {
        let repository = try Repository(committed: ["tracked.txt": "original\n", "removed.txt": "also original\n"])
        let project = repository.project

        project.write("tracked.txt", "changed\n")
        try FileManager.default.removeItem(at: project.url("removed.txt"))
        project.write("new.txt", "work git has never saved\n")
        repository.git("add", "-A")

        #expect(repository.discardAll() == nil)

        #expect(project.read("tracked.txt") == "original\n")
        #expect(project.read("removed.txt") == "also original\n")
        #expect(project.read("new.txt") == "work git has never saved\n")
        #expect(repository.changes == ["?? new.txt"])
    }

    @Test func discardingEverythingKeepsFilesThatTookADeletedFilesPlace() throws {
        let repository = try Repository(committed: [
            "settings.txt": "settings\n", "[x].txt": "brackets\n", "x.txt": "plain\n", "old.txt": "renamed\n"
        ])
        let project = repository.project

        // No longer tracked, but still in the folder, and edited there.
        repository.git("--literal-pathspecs", "rm", "--cached", "--quiet", "settings.txt", "[x].txt")
        project.write("settings.txt", "local edits\n")
        project.write("[x].txt", "local edits\n")

        // Still tracked. As a pattern, "[x].txt" matches it.
        project.write("x.txt", "changed\n")

        // Renamed, with a new file under the old name.
        repository.git("mv", "old.txt", "new.txt")
        project.write("old.txt", "a different file\n")

        #expect(repository.discardAll() == nil)

        #expect(project.read("settings.txt") == "local edits\n")
        #expect(project.read("[x].txt") == "local edits\n")
        #expect(project.read("old.txt") == "a different file\n")
        #expect(project.read("x.txt") == "plain\n")
        #expect(project.read("new.txt") == "renamed\n")
        #expect(Set(repository.changes) == ["M settings.txt", "M [x].txt", "M old.txt", "?? new.txt"])
    }

    // MARK: - Staging

    @Test func aFileWhoseNameLooksLikeAPatternIsStagedAndUnstagedAlone() throws {
        let repository = try Repository(committed: ["[id].txt": "original\n", "i.txt": "original\n"])

        repository.project.write("[id].txt", "edited\n")
        repository.project.write("i.txt", "edited\n")

        #expect(repository.git(ProjectChangesViewModel.stageCommand("[id].txt")).succeeded)
        #expect(try repository.file("[id].txt").isStaged)
        #expect(try repository.file("i.txt").isStaged == false)

        repository.git("add", "-A")
        #expect(repository.git(ProjectChangesViewModel.unstageCommand(["[id].txt"], hasCommits: true)).succeeded)
        #expect(try repository.file("[id].txt").isStaged == false)
        #expect(try repository.file("i.txt").isStaged)
    }

    @Test func aFileEditedAfterItWasStagedCanBeUnstagedInARepositoryWithNoCommits() throws {
        let repository = try Repository()

        repository.project.write("new.txt", "staged\n")
        repository.git("add", "new.txt")
        repository.project.write("new.txt", "edited since\n")

        #expect(repository.git(ProjectChangesViewModel.unstageCommand(["new.txt"], hasCommits: false)).succeeded)

        #expect(repository.project.read("new.txt") == "edited since\n")
        #expect(repository.changes == ["?? new.txt"])
    }

    // MARK: - Rows

    @Test func aPathListedTwiceHasTwoRows() throws {
        let repository = try Repository(committed: ["settings.txt": "original\n", "tracked.txt": "original\n"])

        // Deleted as far as git goes, and a new file in the folder.
        repository.git("rm", "--cached", "--quiet", "settings.txt")
        repository.project.write("tracked.txt", "edited\n")

        let files = repository.files
        #expect(files.map(\.path) == ["settings.txt", "tracked.txt", "settings.txt"])
        #expect(Set(files.map(\.id)).count == 3)

        // The ID is the path wherever that's enough, so a row stays open when its status changes.
        #expect(files.prefix(2).map(\.id) == ["settings.txt", "tracked.txt"])
    }

    @Test(arguments: ["UU", "AA", "DD", "AU", "UA", "DU", "UD"])
    func aConflictIsLabeledAsOne(status: String) {
        let file = ProjectChangedFile(path: "file.txt", status: status, additions: 0, deletions: 0, diffLines: [])

        #expect(file.statusTitle == "Conflict")
    }

    @Test(arguments: [
        ("??", "New"), ("A", "New"), ("AM", "New"), ("AD", "New"), ("D", "Deleted"), ("MD", "Deleted"),
        ("R", "Renamed"), ("RM", "Renamed"), ("M", "Modified"), ("MM", "Modified"), ("T", "Modified")
    ])
    func otherStatusesKeepTheirLabels(status: String, title: String) {
        let file = ProjectChangedFile(path: "file.txt", status: status, additions: 0, deletions: 0, diffLines: [])

        #expect(file.statusTitle == title)
    }

    // MARK: - Reading git's status

    @Test(arguments: [
        ("M", FileDiscard.restore), ("MM", .restore), ("D", .restore), ("MD", .restore), ("T", .restore),
        ("??", .trash), ("A", .trash), ("AM", .trash), ("C", .trash),
        ("AD", .unstage)
    ])
    func whatDiscardingDoesFollowsFromTheStatus(status: String, expected: FileDiscard) {
        #expect(FileDiscard(status: status, originalPath: nil) == expected)
    }

    @Test(arguments: ["UU", "AA", "DD", "AU", "UA", "DU", "UD"])
    func aConflictCantBeDiscarded(status: String) {
        #expect(FileDiscard(status: status, originalPath: nil) == nil)
    }

    @Test func onlyARenameInsideTheProjectHasAPathToGoBackTo() {
        let output = "RM sub/new.txt\0sub/old.txt\0R  sub/in.txt\0elsewhere/out.txt\0C  sub/copy.txt\0sub/source.txt\0"
        let entries = ProjectGitChangeLoader.parseStatus(output, removingPrefix: "sub/")

        #expect(entries.map(\.path) == ["new.txt", "in.txt", "copy.txt"])
        #expect(entries.map(\.originalPath) == ["old.txt", nil, nil])
        #expect(entries.map(\.discard) == [.renameBack(to: "old.txt"), .trash, .trash])
    }
}
