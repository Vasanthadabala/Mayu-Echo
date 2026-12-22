import AppKit
import Foundation
import SwiftUI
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

    @Test func longTitlesEndOnAWholeWord() {
        #expect(ChatSessionViewModel.titlePreview(from: "What is 17 times 23? Answer in one short sentence please")
            == "What is 17 times 23? Answer in one short…")
        #expect(ChatSessionViewModel.titlePreview(from: "Fix the login screen, the sign-up form and the menu, then test")
            == "Fix the login screen, the sign-up form and the…")
        // Short ones are kept as they are, and so is what they start with.
        #expect(ChatSessionViewModel.titlePreview(from: "@README.md, explain\n") == "@README.md, explain")
        // One long word has no better place to end.
        #expect(ChatSessionViewModel.titlePreview(from: String(repeating: "a", count: 80))
            == String(repeating: "a", count: 48) + "…")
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

/// Double-clicking the title bar.
struct TitleBarDoubleClickTests {
    @Test func followsTheSystemSetting() {
        #expect(TitleBarDoubleClick.action(for: nil, minimizes: false) == .zoom)
        #expect(TitleBarDoubleClick.action(for: nil, minimizes: true) == .minimize)
        #expect(TitleBarDoubleClick.action(for: "Maximize", minimizes: true) == .zoom)
        #expect(TitleBarDoubleClick.action(for: "Fill", minimizes: false) == .zoom)
        #expect(TitleBarDoubleClick.action(for: "Minimize", minimizes: false) == .minimize)
        #expect(TitleBarDoubleClick.action(for: "None", minimizes: false) == .nothing)
    }

    @Test func zoomsOnlyFromEmptySpace() {
        let title = ["NSToolbarPrimaryTitleContainerView", "NSToolbarTitleStackView", "NSToolbarTitleView", "NSToolbarView", "NSTitlebarView", "NSTitlebarContainerView"]
        let item = ["NSToolbarItemViewer", "NSView", "NSGlassContainerView", "NSToolbarView", "NSTitlebarView", "NSTitlebarContainerView"]

        #expect(TitleBarDoubleClick.isEmptyTitleBar(title))
        #expect(TitleBarDoubleClick.isEmptyTitleBar(["NSTitlebarView", "NSTitlebarContainerView"]))
        #expect(!TitleBarDoubleClick.isEmptyTitleBar(item))
        #expect(!TitleBarDoubleClick.isEmptyTitleBar(["_NSHostingView<AnyView>"] + title))
        #expect(!TitleBarDoubleClick.isEmptyTitleBar(["ChatHeaderView"] + title))
        #expect(!TitleBarDoubleClick.isEmptyTitleBar([]))
    }
}

/// Severity labels in reviews, and tables that fill the reply.
struct ReportFormattingTests {
    @Test func readsSeverityLabelsInTables() {
        #expect(Severity.label("High")?.severity == .high)
        #expect(Severity.label("🔴 **Critical**")?.severity == .high)
        #expect(Severity.label("Medium")?.severity == .medium)
        #expect(Severity.label("Medium-low")?.severity == .low)
        #expect(Severity.label("Info")?.severity == .info)
        #expect(Severity.label("High memory use") == nil)
        #expect(Severity.label("1.1") == nil)
    }

    @Test func readsSeverityLabelsAtTheStartOfABoldLeadIn() throws {
        let lead = "7.1 HIGH — Entire reviews thread is one lazy item."
        let found = try #require(Severity.leadingLabel(in: lead))
        #expect(found.severity == .high)
        #expect(lead[found.range] == "HIGH")

        #expect(Severity.leadingLabel(in: "4.2 Medium-low — String re-parsing")?.severity == .low)
        #expect(Severity.leadingLabel(in: "8.1 HIGH (latent) — Destructive migration")?.severity == .high)
        #expect(Severity.leadingLabel(in: "P0 — before the next schema bump:")?.severity == .high)
        #expect(Severity.leadingLabel(in: "Medium:")?.severity == .medium)
        #expect(Severity.leadingLabel(in: "High memory use") == nil)
        #expect(Severity.leadingLabel(in: "Higher — not a label") == nil)
        #expect(Severity.leadingLabel(in: "Fix: move it") == nil)
    }

    @Test @MainActor func colorsTheLabelInReplyText() throws {
        let blocks = MarkdownParser.parse("- **2.1 Medium — Coil cache.** Plain `code` after.")
        let text = MarkdownText.attributedString(for: blocks) { _, _ in 12 }
        let string = text.string as NSString

        let label = text.attribute(.foregroundColor, at: string.range(of: "Medium").location, effectiveRange: nil) as? NSColor
        #expect(label == .mayuCaution)
        let rest = text.attribute(.foregroundColor, at: string.range(of: "Coil").location, effectiveRange: nil) as? NSColor
        #expect(rest == .labelColor)
        let code = text.attribute(.mayuDecoration, at: string.range(of: "code").location, effectiveRange: nil) as? String
        #expect(code == TextDecoration.codeSpan.rawValue)
    }

    @Test func tablesFillTheReplyAndWrapTheLongColumn() {
        // "#", "Severity" and a long "Finding" column, in a 700-point reply.
        let widths = TableLayout.columnWidths(natural: [50, 90, 1_400], available: 700)
        #expect(abs(widths.reduce(0, +) - 700) < 0.5)
        #expect(widths[0] == 50 && widths[1] == 90)

        // A table that fits on one line fills the width.
        let fitting = TableLayout.columnWidths(natural: [100, 200, 300], available: 700)
        #expect(abs(fitting.reduce(0, +) - 700) < 0.5)

        // A small one stays compact.
        #expect(TableLayout.columnWidths(natural: [80, 60], available: 700) == [80, 60])

        // Too many long columns: none goes below a readable width, and the table scrolls.
        let crowded = TableLayout.columnWidths(natural: [600, 600, 600, 600, 600, 600], available: 700)
        #expect(crowded.allSatisfy { $0 >= 140 })
    }
}

/// Lists, quotes and line breaks in replies, and where severity colours don't belong.
struct ReplyRenderingTests {
    @Test func ordinaryBoldTextIsNotASeverity() {
        #expect(Severity.leadingLabel(in: "High-level overview") == nil)
        #expect(Severity.leadingLabel(in: "Low-latency audio") == nil)
        #expect(Severity.leadingLabel(in: "Critical-path analysis") == nil)
        #expect(Severity.leadingLabel(in: "Medium-sized teams") == nil)
        #expect(Severity.leadingLabel(in: "High - spaced hyphen")?.severity == .high)
    }

    @Test func onlySeverityColumnsGetBadges() {
        #expect(Severity.isColumn("Severity"))
        #expect(Severity.isColumn("Priority"))
        #expect(Severity.isColumn("Risk level"))
        #expect(!Severity.isColumn("Confidence"))
        #expect(!Severity.isColumn("Finding"))
    }

    @Test func aParagraphAfterABlankLineStaysInItsListItem() {
        let blocks = MarkdownParser.parse("1. Install it\n\n   Then run the tool.\n   It takes a minute.\n\n   - nested\n2. Next")

        #expect(blocks == [
            .listItem(marker: .number(1), depth: 0, text: "Install it"),
            .listItem(marker: .continued, depth: 0, text: "Then run the tool. It takes a minute."),
            .listItem(marker: .bullet, depth: 1, text: "nested"),
            .listItem(marker: .number(2), depth: 0, text: "Next")
        ])
    }

    @Test func anIndentedParagraphWithNoListIsAParagraph() {
        #expect(MarkdownParser.parse("Intro.\n\n   Indented.") == [.paragraph("Intro."), .paragraph("Indented.")])
    }

    @Test func aListNumberedWithOnesCountsUp() {
        let numbers = MarkdownParser.parse("1. a\n1. b\n1. c\n\nText.\n\n1. d\n2. e").compactMap { block -> Int? in
            if case .listItem(.number(let number), _, _) = block { number } else { nil }
        }

        #expect(numbers == [1, 2, 3, 1, 2])
    }


    @Test @MainActor func codeKeepsItsBoxInAHeadingAndAQuote() {
        let text = MarkdownText.attributedString(for: MarkdownParser.parse("## Using `foo`\n\n> call `bar()`")) { _, _ in 12 }
        let string = text.string as NSString

        for word in ["foo", "bar()"] {
            let at = string.range(of: word).location
            #expect(text.attribute(.mayuDecoration, at: at, effectiveRange: nil) as? String == TextDecoration.codeSpan.rawValue)
        }

        #expect(text.attribute(.mayuBlockDecoration, at: 0, effectiveRange: nil) as? String == TextDecoration.ruleBelow.rawValue)
        #expect(text.attribute(.mayuBlockDecoration, at: string.range(of: "call").location, effectiveRange: nil) as? String == TextDecoration.quoteBar.rawValue)
    }

    @Test @MainActor func aLineBreakStaysInsideItsParagraph() {
        let text = MarkdownText.attributedString(for: MarkdownParser.parse("> one\n>\n> two\n\nA<br>B")) { _, _ in 12 }

        // Paragraph breaks only between blocks: within one, line separators.
        #expect(text.string == "one\u{2028}\u{2028}two\nA\u{2028}B")
    }

    @Test @MainActor func headingNumbersAreDimmedOnlyWithADot() {
        func firstColor(_ markdown: String) -> NSColor? {
            MarkdownText.attributedString(for: MarkdownParser.parse(markdown)) { _, _ in 12 }
                .attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        }

        #expect(firstColor("## 3. Performance") == .mayuTertiary)
        #expect(firstColor("## 2.4 Notes") == .mayuTertiary)
        #expect(firstColor("## 3 ways to fix it") == .labelColor)
        #expect(firstColor("## 2024 roadmap") == .labelColor)
    }

    @Test @MainActor func diffBlocksAreColoured() {
        let styled = HighlightedCode.styledDiff("--- a/x\n+++ b/x\n@@ -1 +1 @@\n-old\n+new\n same")

        func color(of text: String) -> Color? {
            styled.range(of: text).flatMap { styled[$0].foregroundColor }
        }

        #expect(color(of: "-old") == .mayuRemoved)
        #expect(color(of: "+new") == .mayuAdded)
        #expect(color(of: "+++ b/x") == .mayuSecondary)
        #expect(color(of: " same") == nil)
        #expect(String(styled.characters) == "--- a/x\n+++ b/x\n@@ -1 +1 @@\n-old\n+new\n same")
    }
}

/// Models with their own message framing, like Inkling 2, send their thinking apart from the
/// answer. It goes back in thinking tags, so the app hides it like any other model's.
struct SeparateThinkingTests {
    private func written(
        thinkingOpenTag: String? = nil,
        _ steps: (inout ReplyWriter) -> Void
    ) async -> String {
        let (stream, continuation) = AsyncThrowingStream<LLMStreamEvent, Error>.makeStream()
        var writer = ReplyWriter(continuation: continuation, offersTools: false, thinkingOpenTag: thinkingOpenTag)
        steps(&writer)
        writer.finish(reachedLimit: false)

        var text = ""
        do {
            for try await event in stream {
                if case .token(let token) = event {
                    text += token
                }
            }
        } catch {}
        return text
    }

    @Test func wrapsThinkingBeforeTheAnswer() async {
        let text = await written {
            $0.writeThinking("Seventeen ")
            $0.writeThinking("times 23.")
            $0.write("391.")
        }

        #expect(text == "<think>Seventeen times 23.</think>\n\n391.")
        #expect(ReasoningText.hasAnswer(text))
    }

    @Test func closesThinkingThatEndsTheReply() async {
        let text = await written { $0.writeThinking("Still thinking") }

        #expect(text == "<think>Still thinking</think>")
        #expect(!ReasoningText.hasAnswer(text))
    }

    @Test func usesTheTagThePromptOpened() async {
        let text = await written(thinkingOpenTag: "<think>\n") {
            $0.writeThinking("Hmm.")
            $0.write("Done.")
        }

        #expect(text == "<think>\nHmm.</think>\n\nDone.")
    }

    @Test func leavesPlainAnswersAlone() async {
        let text = await written { $0.write("Just an answer.") }

        #expect(text == "Just an answer.")
    }
}

/// Small numbers and lines the whole app shares.
struct SharedStyleTests {
    @Test(arguments: [
        (0, "0%"), (0.0001, "0%"), (0.006, "0.6%"), (0.0099, "1%"), (0.03, "3%"), (1, "100%")
    ])
    func percentagesNeverShowAnEmptyDecimal(fraction: Double, expected: String) {
        #expect(ContextStatus.percent(fraction) == expected)
    }

    @Test(arguments: [(10, "10.0 tok/s"), (240, "240 tok/s")])
    func fastSpeedsHaveNoDecimal(tokens: Int, expected: String) {
        let stats = GenerationStats(
            outputTokens: tokens,
            isEstimated: false,
            inputTokens: nil,
            timeToFirstToken: 1,
            totalDuration: 2
        )

        #expect(stats.summary.hasPrefix(expected))
    }
}
