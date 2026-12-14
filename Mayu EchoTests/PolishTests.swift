import AppKit
import Foundation
import Testing
@testable import Mayu_Echo

/// Chat titles, tool calls models write as text, cut-off tool calls, and the editor's
/// indenting.
struct PolishTests {
    // MARK: - Chat titles

    @Test(arguments: ["New chat", "New chat 1", "New chat 12"])
    func newChatsAreNamedFromTheFirstMessage(title: String) {
        #expect(ChatSessionViewModel.isPlaceholderTitle(title))
    }

    @Test(arguments: ["New chat ideas", "New chat 2 notes", "Renamed", "new chat 3"])
    func namesTheUserChoseAreKept(title: String) {
        #expect(!ChatSessionViewModel.isPlaceholderTitle(title))
    }

    // MARK: - Tool calls written as text

    @Test func readsOpenAIStyleCalls() throws {
        let reply = #"```tool_call"# + "\n" + #"{"type": "function", "function": {"name": "read_file", "arguments": {"path": "a.swift"}}}"# + "\n```"
        let parsed = try #require(LocalToolProtocol.parseToolCalls(in: reply))

        #expect(parsed.calls.map(\.name) == ["read_file"])
        #expect(parsed.calls.first?.argumentsJSON.contains("a.swift") == true)
    }

    @Test func readsArgumentsBesideTheName() throws {
        let reply = #"```tool_call"# + "\n" + #"{"name": "read_file", "path": "a.swift"}"# + "\n```"
        let parsed = try #require(LocalToolProtocol.parseToolCalls(in: reply))
        let call = try #require(parsed.calls.first)
        let arguments = try #require(JSONSerialization.jsonObject(with: Data(call.argumentsJSON.utf8)) as? [String: Any])

        #expect(call.name == "read_file")
        #expect(arguments["path"] as? String == "a.swift")
        #expect(arguments["name"] == nil)
    }

    // MARK: - Cut-off tool calls

    @Test func aCutOffCallSaysSoInsteadOfNamingMissingArguments() throws {
        let project = try TemporaryProject([:])
        let result = ProjectAgentTools.execute(
            name: "edit_file",
            argumentsJSON: #"{"path": "a.swift", "content": "let a ="#,
            toolCallID: "1",
            context: project.context,
            access: .full
        )

        guard case .text(let text) = result else {
            Issue.record("Expected text")
            return
        }

        #expect(text.contains("weren’t valid JSON"))
        #expect(!FileManager.default.fileExists(atPath: project.root.appendingPathComponent("a.swift").path))
    }

    @Test func toolsWithoutArgumentsStillRun() throws {
        let project = try TemporaryProject(["a.txt": "x"])
        let result = ProjectAgentTools.execute(
            name: "list_directory",
            argumentsJSON: "",
            toolCallID: "1",
            context: project.context,
            access: .full
        )

        guard case .text(let text) = result else {
            Issue.record("Expected text")
            return
        }

        #expect(!text.contains("valid JSON"))
        #expect(text.contains("a.txt"))
    }
}

/// ⌘] / Tab indent the selected lines, and ⌘[ / ⇧Tab outdent them.
@MainActor
@Suite(.serialized)
struct EditorIndentTests {
    private let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("EditorIndentTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        EditorDrafts.shared.discardAll()
    }

    private func opened(_ text: String) async throws -> CodeEditorController {
        let url = folder.appendingPathComponent("a.swift")
        try Data(text.utf8).write(to: url)
        let editor = CodeEditorController()
        await editor.open(path: url.path, projectPath: folder.path, bookmarkData: nil)
        return editor
    }

    @Test func indentsAndOutdentsTheSelectedLines() async throws {
        let editor = try await opened("a\n  b\n\nc\n")

        // From inside "a" to inside "b": both lines, and the blank line isn't touched.
        editor.textView.setSelectedRange(NSRange(location: 0, length: 4))
        editor.indentSelection()
        #expect(editor.text == "  a\n    b\n\nc\n")

        editor.outdentSelection()
        #expect(editor.text == "a\n  b\n\nc\n")

        editor.outdentSelection()
        #expect(editor.text == "a\nb\n\nc\n")
        EditorDrafts.shared.discardAll()
    }

    @Test func aSelectionEndingAtALineStartLeavesThatLineAlone() async throws {
        let editor = try await opened("a\nb\n")

        // "a\n" selected: the cursor is at the start of "b".
        editor.textView.setSelectedRange(NSRange(location: 0, length: 2))
        editor.indentSelection()
        // A file with no indentation yet uses four spaces.
        #expect(editor.text == "    a\nb\n")
        EditorDrafts.shared.discardAll()
    }
}

struct WorkingHelpersTitleTests {
    @Test func countsOnlyHelpersStillWorking() {
        let call = ToolCallRequest(
            id: "1",
            name: SubAgents.toolName,
            argumentsJSON: #"{"agents":[{"title":"a","task":"x"},{"title":"b","task":"y"},{"title":"c","task":"z"}]}"#
        )

        // Asked for three; the row follows how many haven't reported.
        #expect(ToolCallSummary(call: call).activeTitle == "Running 3 helper agents…")
        #expect(ToolCallSummary.workingHelpersTitle(call: call, working: 2) == "Running 2 helper agents")
        #expect(ToolCallSummary.workingHelpersTitle(call: call, working: 1) == "Running 1 helper agent")
        #expect(ToolCallSummary.workingHelpersTitle(call: call, working: 0) == "Reading the helper agents’ reports")
        #expect(ToolCallSummary.workingHelpersTitle(call: call, working: nil) == nil)

        let other = ToolCallRequest(id: "2", name: "read_file", argumentsJSON: "{}")
        #expect(ToolCallSummary.workingHelpersTitle(call: other, working: 1) == nil)
    }
}

struct DocumentRequestTests {
    @Test func onlyAskingForAFileOffersTheDocumentTool() {
        for asks in ["Make a PDF summary", "export this as docx", "Give me a Word document", "save as markdown", "Write it to a file", "make a printable checklist"] {
            #expect(DocumentTools.isRequested(by: asks), "\(asks)")
        }

        for chats in ["scan whole code base find and give detailed report", "Summarize the project", "Review my changes and list the bugs", "give a plan for the refactor"] {
            #expect(!DocumentTools.isRequested(by: chats), "\(chats)")
        }
    }
}
