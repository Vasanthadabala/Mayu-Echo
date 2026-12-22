import AppKit
import Foundation
import Testing
@testable import Mayu_Echo

/// The prompts and clean-up for suggestions and ⌘K edits.
struct CodeAssistTests {
    private func request(_ prefix: String, _ suffix: String = "") -> CodeAssist.CompletionRequest {
        CodeAssist.completionRequest(text: (prefix + suffix) as NSString, location: (prefix as NSString).length, path: "Sources/App.swift")
    }

    @Test func splitsTheFileAtTheCursor() {
        let request = CodeAssist.completionRequest(text: "let a = 1\nlet b = 2\n" as NSString, location: 13, path: "a.swift")

        #expect(request.prefix == "let a = 1\nlet")
        #expect(request.suffix == " b = 2\n")
        #expect(CodeAssist.completionMessages(for: request).last?.content.contains("let a = 1\nlet<|cursor|> b = 2") == true)
    }

    @Test func cutsLongFilesAtWholeLines() {
        let long = (0..<2_000).map { "line \($0)" }.joined(separator: "\n")
        let request = CodeAssist.completionRequest(text: long as NSString, location: (long as NSString).length / 2, path: "a.txt")

        #expect(request.prefix.count <= CodeAssist.prefixLimit)
        #expect(request.prefix.hasPrefix("line "))
        #expect(request.suffix.count <= CodeAssist.suffixLimit)
    }

    @Test func suggestsOnlyAtTheEndOfALineOrBeforeClosingBrackets() {
        #expect(CodeAssist.shouldSuggest(request("func greet(")))
        #expect(CodeAssist.shouldSuggest(request("print(", ")\n")))
        #expect(CodeAssist.shouldSuggest(request("    ", "\n}")))
        #expect(!CodeAssist.shouldSuggest(request("pri", "nt(name)")))
    }

    @Test func removesWhatsAlreadyThere() {
        // The whole line again.
        #expect(CodeAssist.cleanedCompletion("    let total = items.count", for: request("    let total = it")) == "ems.count")
        // A code fence.
        #expect(CodeAssist.cleanedCompletion("```swift\nreturn total\n```", for: request("    ")) == "return total")
        // The closing bracket after the cursor.
        #expect(CodeAssist.cleanedCompletion("name)", for: request("print(", ")\n")) == "name")
        // The lines that come next.
        let next = request("if ready {\n    ", "\n}\nprint(done)\n")
        #expect(CodeAssist.cleanedCompletion("start()\n}\nprint(done)", for: next) == "start()")
    }

    @Test func keepsSuggestionsShort() {
        let reply = (1...30).map { "line\($0)" }.joined(separator: "\n")
        let cleaned = CodeAssist.cleanedCompletion(reply, for: request(""))

        #expect(cleaned.components(separatedBy: "\n").count == CodeAssist.maximumSuggestionLines)
        #expect(CodeAssist.cleanedCompletion("   \n  ", for: request("x")) == "")
    }

    @Test func asksForTheMarkedLinesOnly() throws {
        let edit = CodeAssist.EditRequest(
            path: "a.swift",
            before: "struct A {\n",
            selection: "    var x = 1\n",
            after: "}\n",
            instruction: "Rename x to count"
        )
        let user = try #require(CodeAssist.editMessages(for: edit).last?.content)

        #expect(user.contains("The lines to change:\n```swift\n    var x = 1\n"))
        #expect(user.contains("Instruction: Rename x to count"))

        let insertion = CodeAssist.EditRequest(path: "a.swift", before: "a\n", selection: "", after: "b\n", instruction: "Add c")
        #expect(CodeAssist.editMessages(for: insertion).last?.content.contains("a\n<|cursor|>\nb") == true)
    }

    @Test func fencesCodeThatHasBackticks() throws {
        let edit = CodeAssist.EditRequest(path: "README.md", before: "", selection: "```\ncode\n```\n", after: "", instruction: "x")
        let user = try #require(CodeAssist.editMessages(for: edit).last?.content)

        #expect(user.contains("````md\n```\ncode\n```"))
    }

    @Test func cleansUpEdits() {
        let edit = CodeAssist.EditRequest(
            path: "a.swift",
            before: "",
            selection: "    var x = 1\n",
            after: "",
            instruction: "rename",
            indentation: "    "
        )

        // Fenced, with the indentation dropped: both come back right, with the line break.
        #expect(CodeAssist.cleanedEdit("```swift\nvar count = 1\n```", for: edit) == "    var count = 1\n")
        // Indented already: left alone.
        #expect(CodeAssist.cleanedEdit("    var count = 1", for: edit) == "    var count = 1\n")

        let windows = CodeAssist.EditRequest(path: "a.cs", before: "", selection: "a\r\nb\r\n", after: "", instruction: "x")
        #expect(CodeAssist.cleanedEdit("c\nd", for: windows) == "c\r\nd\r\n")

        let lastLine = CodeAssist.EditRequest(path: "a", before: "x\n", selection: "y", after: "", instruction: "x")
        #expect(CodeAssist.cleanedEdit("z\n", for: lastLine) == "z")
    }

    @Test func findsTheFilesIndentation() {
        #expect(CodeAssist.indentUnit(in: "a {\n  b\n    c\n}") == "  ")
        #expect(CodeAssist.indentUnit(in: "a {\n\tb\n}") == "\t")
        #expect(CodeAssist.indentUnit(in: "one line") == "    ")
        #expect(CodeAssist.indentation(of: "\n    let a\n") == "    ")
    }
}

/// The editor in Files: saving, unsaved changes, suggestions, and ⌘K edits.
@MainActor
@Suite(.serialized)
struct CodeEditorControllerTests {
    private let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("CodeEditorTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        EditorDrafts.shared.discardAll()
    }

    private func file(_ name: String, _ text: String) throws -> String {
        let url = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url.path
    }

    private func opened(_ path: String) async -> CodeEditorController {
        let editor = CodeEditorController()
        await editor.open(path: path, projectPath: folder.path, bookmarkData: nil)
        return editor
    }

    private func type(_ text: String, in editor: CodeEditorController) {
        editor.textView.insertText(text, replacementRange: editor.textView.selectedRange())
    }

    @Test func editsAndSaves() async throws {
        let path = try file("a.swift", "let a = 1\n")
        let editor = await opened(path)

        #expect(editor.content == .editing)
        #expect(editor.text == "let a = 1\n")
        #expect(!editor.isDirty)

        editor.textView.setSelectedRange(NSRange(location: 10, length: 0))
        type("let b = 2\n", in: editor)
        #expect(editor.isDirty)

        editor.save()
        #expect(!editor.isDirty)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "let a = 1\nlet b = 2\n")
    }

    @Test func keepsUnsavedChangesWhenAnotherFileIsOpened() async throws {
        let first = try file("a.swift", "one\n")
        let second = try file("b.swift", "two\n")
        let editor = await opened(first)

        editor.textView.setSelectedRange(NSRange(location: 4, length: 0))
        type("more\n", in: editor)
        await editor.open(path: second, projectPath: folder.path, bookmarkData: nil)

        #expect(EditorDrafts.shared.draft(for: first)?.text == "one\nmore\n")
        #expect(editor.text == "two\n")

        await editor.open(path: first, projectPath: folder.path, bookmarkData: nil)
        #expect(editor.text == "one\nmore\n")
        #expect(editor.isDirty)
        #expect(try String(contentsOfFile: first, encoding: .utf8) == "one\n")

        editor.revert()
        #expect(editor.text == "one\n")
        #expect(EditorDrafts.shared.draft(for: first) == nil)
    }

    @Test func showsTheAgentsChangesUnlessThereAreUnsavedOnes() async throws {
        let path = try file("a.swift", "old\n")
        let editor = await opened(path)

        try Data("new\n".utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: path)
        await editor.checkDisk()
        #expect(editor.text == "new\n")
        #expect(!editor.isDirty)

        type("mine ", in: editor)
        try Data("newer\n".utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(10)], ofItemAtPath: path)
        await editor.checkDisk()
        #expect(editor.changedOnDisk)
        #expect(editor.text == "mine new\n")

        // Saving over someone else's change asks first.
        editor.save()
        #expect(editor.isConfirmingOverwrite)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "newer\n")

        editor.save(overwriting: true)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "mine new\n")
        #expect(!editor.changedOnDisk)
    }

    /// Coming back to a file with unsaved changes used to hide that the agent had edited it, and
    /// saving then replaced the agent's edit.
    @Test func reopeningADraftNoticesTheAgentsEdit() async throws {
        let first = try file("a.swift", "one\n")
        let second = try file("b.swift", "two\n")
        let editor = await opened(first)
        type("mine ", in: editor)
        await editor.open(path: second, projectPath: folder.path, bookmarkData: nil)

        try Data("agent\n".utf8).write(to: URL(fileURLWithPath: first))
        #expect(EditorDrafts.shared.conflicts().changed == [first])
        await editor.open(path: first, projectPath: folder.path, bookmarkData: nil)
        #expect(editor.text == "mine one\n" && editor.changedOnDisk)

        editor.save()
        #expect(editor.isConfirmingOverwrite)
        #expect(try String(contentsOfFile: first, encoding: .utf8) == "agent\n")
    }

    @Test func revertingCanBeUndone() async throws {
        let editor = await opened(try file("a.swift", "one\ntwo\n"))
        // In the app each event is its own step. Tests have no events, so these are marked here.
        let undo = try #require(editor.textView.undoManager)
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        type("mine ", in: editor)
        undo.endUndoGrouping()
        undo.beginUndoGrouping()
        editor.revert()
        undo.endUndoGrouping()
        #expect(editor.text == "one\ntwo\n" && !editor.isDirty)

        undo.undo()
        #expect(editor.text == "mine one\ntwo\n")
        #expect(editor.isDirty)
        // Not the whole file, which the next key typed would replace.
        #expect(editor.textView.selectedRange().length <= 9)
    }

    @Test(arguments: [
        ("a\nb\nc\n", "a\nB\nc\n", 2, 2, "B\n"),
        ("a\nb\n", "a\nb\nc", 4, 0, "c"),
        ("a\nc\n", "a\nb\nc\n", 2, 0, "b\n"),
        ("a\nb\nc\n", "a\nc\n", 2, 2, ""),
        ("x\nx\n", "x\n", 2, 2, ""),
        ("a", "", 0, 1, ""),
        ("", "a", 0, 0, "a"),
        // The two emoji share their first half.
        ("a\n😀 b\nc", "a\n😁 b\nc", 2, 5, "😁 b\n"),
        ("a\r\nb\r\n", "a\r\nc\r\n", 3, 3, "c\r\n")
    ])
    func onlyTheLinesThatDifferAreReplaced(old: String, new: String, location: Int, length: Int, replacement: String) throws {
        let change = try #require(CodeEditorController.changedLines(from: old as NSString, to: new as NSString))
        #expect(change.range == NSRange(location: location, length: length) && change.replacement == replacement)
        #expect((old as NSString).replacingCharacters(in: change.range, with: change.replacement) == new)
        #expect(CodeEditorController.changedLines(from: new as NSString, to: new as NSString) == nil)
    }

    @Test func aDeletedFileCanBePutBackOrLetGo() async throws {
        let path = try file("a.swift", "one\n")
        let editor = await opened(path)
        type("mine ", in: editor)
        try FileManager.default.removeItem(atPath: path)
        await editor.checkDisk()
        #expect(editor.isMissing && editor.text == "mine one\n")

        editor.save()
        #expect(!editor.isMissing)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "mine one\n")

        type("more ", in: editor)
        try FileManager.default.removeItem(atPath: path)
        await editor.checkDisk()
        editor.discardAndClose()
        #expect(editor.content == .none && EditorDrafts.shared.drafts.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    /// Dictation, the emoji palette and a menu's Paste come without a key or a click.
    @Test func aSuggestionNeverEndsUpInTheFile() async throws {
        let editor = await opened(try file("a.swift", "print(\n"))
        editor.textView.setSelectedRange(NSRange(location: 6, length: 0))
        editor.showSuggestion("\"hi\")", at: 6)
        type("x", in: editor)
        #expect(editor.text == "print(x\n" && editor.textView.string == "print(x\n")

        editor.showSuggestion("yz)", at: 7)
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: nil)
        #expect(editor.textView.string == "print(x\n")
    }

    @Test func suggestionsAreGrayUntilAccepted() async throws {
        let path = try file("a.swift", "print(\n")
        let editor = await opened(path)
        editor.textView.setSelectedRange(NSRange(location: 6, length: 0))

        editor.showSuggestion("\"hi\")", at: 6)
        #expect(editor.textView.string == "print(\"hi\")\n")
        #expect(editor.text == "print(\n")
        #expect(!editor.isDirty)

        editor.dismissSuggestion()
        #expect(editor.textView.string == "print(\n")

        editor.showSuggestion("\"hi\")", at: 6)
        editor.acceptSuggestion()
        #expect(editor.text == "print(\"hi\")\n")
        #expect(editor.isDirty)
        #expect(editor.textView.selectedRange() == NSRange(location: 11, length: 0))

        editor.textView.undoManager?.undo()
        #expect(editor.text == "print(\n")
    }

    @Test func suggestsAfterTypingPauses() async throws {
        let path = try file("a.swift", "")
        let editor = await opened(path)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = editor.scrollView
        window.makeFirstResponder(editor.textView)

        var asked: [CodeAssist.CompletionRequest] = []
        editor.assistant = CodeAssistant(
            complete: { request in
                asked.append(request)
                return "World\")"
            },
            edit: { _ in "" }
        )

        type("print(\"Hello, ", in: editor)

        for _ in 0..<100 where editor.textView.string == editor.text {
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(asked.count == 1)
        #expect(asked.first?.prefix == "print(\"Hello, ")
        #expect(editor.textView.string == "print(\"Hello, World\")")
        #expect(editor.text == "print(\"Hello, ")

        // Turned off, nothing is asked.
        editor.dismissSuggestion()
        editor.suggestsCode = false
        type("x", in: editor)
        try await Task.sleep(for: .milliseconds(700))
        #expect(asked.count == 1)
    }

    @Test func editsTheSelectedLinesAfterReview() async throws {
        let path = try file("a.swift", "struct A {\n    var x = 1\n    var y = 2\n}\n")
        let editor = await opened(path)
        var asked: CodeAssist.EditRequest?

        editor.assistant = CodeAssistant(
            complete: { _ in "" },
            edit: { request in
                asked = request
                return "    var count = 1\n"
            }
        )

        // Part of the line is enough: the whole line is edited.
        editor.textView.setSelectedRange(NSRange(location: 19, length: 3))
        editor.beginInlineEdit()
        #expect(editor.inlineEdit == .prompting)
        #expect(!editor.isInsertingCode)

        editor.instruction = "Rename x to count"
        editor.submitInlineEdit()

        for _ in 0..<100 where editor.inlineEdit == .generating {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(asked?.selection == "    var x = 1\n")
        #expect(asked?.before == "struct A {\n")
        #expect(asked?.indentation == "    ")
        #expect(editor.inlineEdit == .reviewing(added: 1, removed: 1))
        // Both versions on screen, but nothing changed yet.
        #expect(editor.textView.string == "struct A {\n    var x = 1\n    var count = 1\n    var y = 2\n}\n")
        #expect(editor.text == "struct A {\n    var x = 1\n    var y = 2\n}\n")
        #expect(editor.textView.lineTints.map(\.kind) == [.removed, .added])

        editor.acceptInlineEdit()
        #expect(editor.text == "struct A {\n    var count = 1\n    var y = 2\n}\n")
        #expect(editor.textView.string == editor.text)
        #expect(editor.inlineEdit == .idle)
        #expect(editor.isDirty)

        editor.textView.undoManager?.undo()
        #expect(editor.text == "struct A {\n    var x = 1\n    var y = 2\n}\n")
    }

    @Test func rejectingLeavesTheLinesAlone() async throws {
        let original = "a\nb\nc\n"
        let path = try file("a.txt", original)
        let editor = await opened(path)
        editor.assistant = CodeAssistant(complete: { _ in "" }, edit: { _ in "B\n" })

        editor.textView.setSelectedRange(NSRange(location: 2, length: 0))
        // The cursor's line isn't blank, so new code goes after it.
        editor.beginInlineEdit()
        #expect(editor.isInsertingCode)

        editor.instruction = "Add B"
        editor.submitInlineEdit()

        for _ in 0..<100 where editor.inlineEdit == .generating {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(editor.inlineEdit == .reviewing(added: 1, removed: 0))
        #expect(editor.textView.string == "a\nb\nB\nc\n")

        editor.rejectInlineEdit()
        #expect(editor.textView.string == original)
        #expect(!editor.isDirty)
    }

    @Test func busyModelSaysWhy() async throws {
        let path = try file("a.txt", "a\n")
        let editor = await opened(path)
        editor.assistant = CodeAssistant(complete: { _ in "" }, edit: { _ in "x\n" }, busyReason: "Busy.")

        editor.beginInlineEdit()
        editor.instruction = "anything"
        editor.submitInlineEdit()

        #expect(editor.inlineEdit == .prompting)
        #expect(editor.inlineEditError == "Busy.")
    }

    @Test func veryLongLinesAreReadOnly() async throws {
        let path = try file("min.js", String(repeating: "a", count: 5_000) + "\n")
        let editor = await opened(path)

        #expect(editor.isReadOnly)
        #expect(editor.text.hasSuffix("…\n"))

        type("x", in: editor)
        #expect(!editor.isDirty)
    }
}
