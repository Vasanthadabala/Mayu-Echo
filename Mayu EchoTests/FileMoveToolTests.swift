import Foundation
import Testing
@testable import Mayu_Echo

// MARK: - The delete_file and move_file tools

struct FileMoveToolTests {
    private func run(
        _ name: String,
        _ json: String,
        in project: TemporaryProject,
        access: AgentToolAccess = .full
    ) -> ToolExecutionResult {
        ProjectAgentTools.execute(
            name: name,
            argumentsJSON: json,
            toolCallID: "1",
            context: project.context,
            access: access
        )
    }

    private func proposal(_ name: String, _ json: String, in project: TemporaryProject) throws -> ProjectFileMoveProposal {
        guard case .pendingMove(let proposal) = run(name, json, in: project) else {
            throw TestFailure("\(name) \(json) should have been proposed")
        }

        return proposal
    }

    @Test func deletingWaitsToBeApprovedThenTakesTheFileAway() throws {
        let project = try TemporaryProject(["src/a.txt": "one"])
        let proposal = try proposal("delete_file", #"{"path":"src/a.txt"}"#, in: project)

        #expect(proposal.path == project.path("src/a.txt"))
        #expect(proposal.destination == nil)
        #expect(project.exists("src/a.txt"), "Nothing happens until it's approved")

        let result = ProjectAgentTools.applyMove(proposal, context: project.context)

        guard case .applied(let change) = result else {
            Issue.record("The file should have been deleted: \(result.message)")
            return
        }

        #expect(!project.exists("src/a.txt"))
        #expect(change == AppliedFileEdit(path: project.path("src/a.txt"), originalContent: "one", newContent: nil))
        #expect(result.message.contains("Trash"))
    }

    @Test func movingMakesTheFoldersAndKeepsTheContents() throws {
        let project = try TemporaryProject(["a.swift": "let a = 1\n"])
        let proposal = try proposal("move_file", #"{"from":"a.swift","to":"Sources/Deep/a.swift"}"#, in: project)

        #expect(proposal.destination == project.path("Sources/Deep/a.swift"))
        #expect(project.exists("a.swift") && !project.exists("Sources"), "Nothing happens until it's approved")

        guard case .applied(let change) = ProjectAgentTools.applyMove(proposal, context: project.context) else {
            Issue.record("The file should have been moved")
            return
        }

        #expect(!project.exists("a.swift"))
        #expect(project.read("Sources/Deep/a.swift") == "let a = 1\n")
        #expect(change == AppliedFileEdit(
            path: project.path("Sources/Deep/a.swift"),
            originalContent: "let a = 1\n",
            newContent: "let a = 1\n",
            movedFrom: project.path("a.swift")
        ))
    }

    /// On most Macs "readme.md" and "README.md" are the same file, which mustn't count as
    /// one already being there.
    @Test func aFileCanBeRenamedToItsOwnNameInOtherCapitals() throws {
        let project = try TemporaryProject(["readme.md": "# Hello"])
        let proposal = try proposal("move_file", #"{"from":"readme.md","to":"README.md"}"#, in: project)

        guard case .applied = ProjectAgentTools.applyMove(proposal, context: project.context) else {
            Issue.record("The file should have been renamed")
            return
        }

        #expect(try FileManager.default.contentsOfDirectory(atPath: project.context.rootPath) == ["README.md"])
        #expect(project.read("README.md") == "# Hello")
    }

    @Test func refusesWhatItMustNotTouch() throws {
        let project = try TemporaryProject([
            "a.txt": "one", "b.txt": "two", "folder/c.txt": "three", ".git/config": "[core]\n"
        ])
        try Data([0xFF, 0xFE, 0x00, 0xD8]).write(to: project.url("image.bin"))

        let cases: [(tool: String, json: String, reason: String)] = [
            ("delete_file", #"{"path":"../x.txt"}"#, "outside the project"),
            ("delete_file", #"{"path":".git/config"}"#, ".git"),
            ("delete_file", #"{"path":"folder"}"#, "is a folder"),
            ("delete_file", #"{"path":""}"#, "is a folder"),
            ("delete_file", #"{"path":"missing.txt"}"#, "does not exist"),
            ("delete_file", #"{"path":"image.bin"}"#, "text file"),
            ("delete_file", #"{"file":"a.txt"}"#, "requires"),
            ("move_file", #"{"from":"../x.txt","to":"b2.txt"}"#, "outside the project"),
            ("move_file", #"{"from":"a.txt","to":"../a.txt"}"#, "outside the project"),
            ("move_file", #"{"from":".git/config","to":"config.txt"}"#, ".git"),
            ("move_file", #"{"from":"a.txt","to":".git/hooks/pre-commit"}"#, ".git"),
            ("move_file", #"{"from":"folder","to":"other"}"#, "is a folder"),
            ("move_file", #"{"from":"a.txt","to":"folder"}"#, "is a folder"),
            ("move_file", #"{"from":"a.txt","to":"new/"}"#, "is a folder"),
            ("move_file", #"{"from":"a.txt","to":"b.txt"}"#, "already exists"),
            ("move_file", #"{"from":"a.txt","to":"./a.txt"}"#, "same path"),
            ("move_file", #"{"from":"missing.txt","to":"b2.txt"}"#, "does not exist"),
            ("move_file", #"{"from":"image.bin","to":"picture.bin"}"#, "text file"),
            ("move_file", #"{"path":"a.txt"}"#, "requires")
        ]

        for (tool, json, reason) in cases {
            guard case .text(let text) = run(tool, json, in: project) else {
                Issue.record("\(tool) \(json) should have been refused")
                continue
            }

            #expect(text.hasPrefix("Error"), "\(tool) \(json)")
            #expect(text.contains(reason), "\(tool) \(json) said: \(text)")
        }

        #expect(project.read("a.txt") == "one")
        #expect(project.read("b.txt") == "two")
        #expect(project.read("folder/c.txt") == "three")
        #expect(project.read(".git/config") == "[core]\n")
        #expect(project.exists("image.bin"))
        #expect(!project.exists("new") && !project.exists("b2.txt") && !project.exists("config.txt"))
    }

    @Test(arguments: ["delete_file", "move_file"])
    func readOnlyModesAreNotOfferedThemAndCannotUseThem(tool: String) throws {
        let project = try TemporaryProject(["a.txt": "one"])
        let result = run(tool, #"{"path":"a.txt","from":"a.txt","to":"b.txt"}"#, in: project, access: .readOnly)

        guard case .text(let text) = result else {
            Issue.record("A read-only mode must not produce a proposal")
            return
        }

        #expect(text.contains("read-only"))
        #expect(project.read("a.txt") == "one")
        #expect(!ProjectAgentTools.isPermitted(tool, access: .readOnly))
        #expect(ProjectAgentTools.isPermitted(tool, access: .full))
        #expect(!LocalToolProtocol.systemInstructions(for: .readOnly).contains("- \(tool)"))
    }

    @Test func aFileThatChangedWhileWaitingIsLeftAlone() throws {
        let project = try TemporaryProject(["a.txt": "one", "b.txt": "two"])
        let delete = try proposal("delete_file", #"{"path":"a.txt"}"#, in: project)
        let move = try proposal("move_file", #"{"from":"b.txt","to":"c.txt"}"#, in: project)

        // The user was asked about "one", not this.
        project.write("a.txt", "one, plus my work")
        // Something else got to the new path first.
        project.write("c.txt", "already here")

        for proposal in [delete, move] {
            guard case .conflict = ProjectAgentTools.applyMove(proposal, context: project.context) else {
                Issue.record("Nothing should have been done")
                continue
            }
        }

        #expect(project.read("a.txt") == "one, plus my work")
        #expect(project.read("b.txt") == "two")
        #expect(project.read("c.txt") == "already here")
    }

    // MARK: - Checkpoints

    private func edit(_ path: String, _ before: String?, _ after: String) -> LLMMessage {
        LLMMessage(
            role: .tool, content: "File written successfully.", toolName: "edit_file",
            diffOriginalContent: before, diffProposedContent: after, diffPath: path
        )
    }

    private func delete(_ path: String, _ content: String) -> LLMMessage {
        LLMMessage(role: .tool, content: "File deleted.", toolName: "delete_file", diffOriginalContent: content, diffPath: path)
    }

    private func move(_ from: String, _ to: String, _ content: String) -> LLMMessage {
        LLMMessage(
            role: .tool, content: "File moved.", toolName: "move_file",
            diffOriginalContent: content, diffProposedContent: content, diffPath: to, diffMovedFromPath: from
        )
    }

    private func restoration(
        _ path: String,
        _ target: String?,
        _ expected: String?,
        movedTo: String? = nil
    ) -> FileRestoration {
        FileRestoration(path: path, targetContent: target, expectedContent: expected, hasOutsideChanges: false, movedTo: movedTo)
    }

    @Test func aDeletedFileIsWrittenAgain() {
        #expect(CheckpointPlanner.restorations(undoing: [
            edit("/p/a", "1", "2"), delete("/p/a", "2")
        ]) == [restoration("/p/a", "1", nil)])
    }

    @Test func aMovedFileGoesBackWithItsOldContents() {
        // Edited, moved, edited again, and moved once more: one file, one restoration.
        #expect(CheckpointPlanner.restorations(undoing: [
            edit("/p/a", "1", "2"), move("/p/a", "/p/b", "2"), edit("/p/b", "2", "3"), move("/p/b", "/p/dir/c", "3")
        ]) == [restoration("/p/a", "1", "3", movedTo: "/p/dir/c")])
    }

    @Test func changesThatCancelOutNeedNoRestoration() {
        #expect(CheckpointPlanner.restorations(undoing: [
            move("/p/a", "/p/b", "1"), move("/p/b", "/p/a", "1")
        ]).isEmpty)
        #expect(CheckpointPlanner.restorations(undoing: [
            edit("/p/new", nil, "x"), delete("/p/new", "x")
        ]).isEmpty)
    }

    @Test func aFileTheAgentMadeIsRemovedFromWhereverItEndedUp() {
        #expect(CheckpointPlanner.restorations(undoing: [
            edit("/p/a", nil, "x"), move("/p/a", "/p/b", "x")
        ]) == [restoration("/p/b", nil, "x")])
    }

    @Test func aFileMovedAndThenDeletedIsWrittenWhereItWas() {
        #expect(CheckpointPlanner.restorations(undoing: [
            move("/p/a", "/p/b", "1"), delete("/p/b", "1")
        ]) == [restoration("/p/a", "1", nil)])
    }

    /// With something new at the old path the file can't simply be moved back, so each path
    /// is put right by itself.
    @Test func anOldPathThatWasUsedAgainIsPutRightByItself() {
        #expect(CheckpointPlanner.restorations(undoing: [
            move("/p/a", "/p/b", "1"), edit("/p/a", nil, "shim")
        ]) == [restoration("/p/a", "1", "shim"), restoration("/p/b", nil, "1")])
    }

    @Test func noticesChangesMadeBeforeAMoveOrDelete() {
        let moved = CheckpointPlanner.restorations(undoing: [
            edit("/p/a", "1", "2"), move("/p/a", "/p/b", "2 plus user")
        ])
        #expect(moved.map(\.hasOutsideChanges) == [true])

        let deleted = CheckpointPlanner.restorations(undoing: [
            edit("/p/a", "1", "2"), delete("/p/a", "2 plus user")
        ])
        #expect(deleted.map(\.hasOutsideChanges) == [true])
    }

    @Test func restoringPutsBackADeletedFileUnlessSomethingElseIsThere() throws {
        let project = try TemporaryProject(["taken.txt": "someone else's"])
        let deleted = restoration(project.path("dir/a.txt"), "one", nil)
        let taken = restoration(project.path("taken.txt"), "one", nil)

        #expect(ProjectAgentTools.canRestore(deleted, context: project.context))
        #expect(ProjectAgentTools.restore(deleted, context: project.context) == .restored)
        #expect(project.read("dir/a.txt") == "one")

        #expect(ProjectAgentTools.restore(taken, context: project.context) == .skipped)
        #expect(project.read("taken.txt") == "someone else's")
    }

    @Test func restoringMovesAFileBackUnlessItChangedOrItsPlaceIsTaken() throws {
        let project = try TemporaryProject([
            "new/b.txt": "three", "changed.txt": "three, plus my work", "moved.txt": "three", "taken.txt": "other"
        ])
        let moved = restoration(project.path("a.txt"), "one", "three", movedTo: project.path("new/b.txt"))
        let changed = restoration(project.path("old.txt"), "one", "three", movedTo: project.path("changed.txt"))
        let taken = restoration(project.path("taken.txt"), "one", "three", movedTo: project.path("moved.txt"))

        #expect(ProjectAgentTools.restore(moved, context: project.context) == .restored)
        #expect(project.read("a.txt") == "one")
        #expect(!project.exists("new/b.txt"))

        #expect(ProjectAgentTools.restore(changed, context: project.context) == .skipped)
        #expect(project.read("changed.txt") == "three, plus my work")
        #expect(!project.exists("old.txt"))

        #expect(ProjectAgentTools.restore(taken, context: project.context) == .skipped)
        #expect(project.read("moved.txt") == "three")
        #expect(project.read("taken.txt") == "other")
    }

    // MARK: - How they're shown

    @Test func stepsSayPlainlyWhatHappens() {
        func summary(_ name: String, _ json: String) -> ToolCallSummary {
            // A new ID each time: summaries are kept by ID.
            ToolCallSummary(call: ToolCallRequest(id: UUID().uuidString, name: name, argumentsJSON: json))
        }

        let delete = summary("delete_file", #"{"path":"Sources/Foo.swift"}"#)
        #expect(delete.requestTitle == "Delete Foo.swift")
        #expect(delete.activeTitle == "Deleting Foo.swift…")
        #expect(delete.title == "Deleted Foo.swift")

        let move = summary("move_file", #"{"from":"a.swift","to":"Sources/a.swift"}"#)
        #expect(move.requestTitle == "Move a.swift to Sources/a.swift")
        #expect(move.title == "Moved a.swift to Sources/a.swift")

        let rename = summary("move_file", #"{"from":"Sources/a.swift","to":"Sources/b.swift"}"#)
        #expect(rename.requestTitle == "Rename a.swift to b.swift")
        #expect(rename.title == "Renamed a.swift to b.swift")

        // While the call is still being written.
        #expect(summary("move_file", #"{"from":"a.swift"}"#).activeTitle == "Moving a.swift…")
        #expect(summary("delete_file", "{").requestTitle == "Delete a file")
    }

    @Test func aGroupOfStepsCountsDeletesAndMoves() {
        func step(_ name: String, _ result: LLMMessage) -> ActivityStep {
            ActivityStep(call: ToolCallRequest(id: UUID().uuidString, name: name, argumentsJSON: "{}"), result: result)
        }

        let rejected = LLMMessage(role: .tool, content: "\(ToolOutcome.rejectedPrefix) this change.", toolName: "delete_file")
        let steps = [
            step("delete_file", delete("/p/a", "1")),
            step("move_file", move("/p/b", "/p/c", "2")),
            step("delete_file", rejected)
        ]

        #expect(steps.map(\.isEdit) == [true, true, false])
        #expect(ActivityGroup(id: "g", steps: steps).summary == "Deleted 1 file, moved 1 file, took 1 other step")
    }

    @Test func outputsFollowAMovedFileAndDropADeletedOne() {
        let outputs = ChatOutput.outputs(in: [
            edit("/p/a.swift", nil, "x"), move("/p/a.swift", "/p/b.swift", "x"),
            edit("/p/c.swift", "1", "2"), delete("/p/c.swift", "2")
        ])

        #expect(outputs.map(\.id) == ["/p/b.swift"])

        guard case .file(_, let latest, let isNew)? = outputs.first?.kind else {
            Issue.record("Expected a file")
            return
        }

        #expect(isNew, "It was made in this chat, whatever it's called now")
        #expect(latest.diffMovedFromPath == "/p/a.swift")
    }
}
