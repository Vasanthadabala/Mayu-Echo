import Foundation
import Testing
@testable import Mayu_Echo

// MARK: - Diffs

struct LineDiffTests {
    /// Rebuilds both files from a full diff. If that works, the diff is right.
    private func rebuild(_ lines: [ProjectDiffLine]) -> (old: [String], new: [String]) {
        (
            lines.filter { $0.kind != .added }.map(\.content),
            lines.filter { $0.kind != .removed }.map(\.content)
        )
    }

    @Test(arguments: [
        ("a\nb\nc", "a\nB\nc"), ("a\nb\nc", "a\nc"), ("a\nc", "a\nb\nc"), ("", "a\nb"), ("a\nb", ""),
        ("a\na\na\nb", "a\nb\na"), ("1\n2\n3\n4\n5\n6", "1\nX\n3\n4\nY\n6"),
        ("x\ny\nx\ny", "y\nx\ny\nx"), ("\n\n\n", "\n"), ("a", "a\n\n")
    ])
    func diffsAreCorrect(old: String, new: String) {
        let lines = LineDiff.lines(from: old, to: new, context: 1_000)
        let rebuilt = rebuild(lines)

        func split(_ text: String) -> [String] {
            var lines = text.components(separatedBy: "\n")
            if lines.last?.isEmpty == true {
                lines.removeLast()
            }
            return lines
        }

        #expect(rebuilt.old == split(old))
        #expect(rebuilt.new == split(new))
        #expect(lines.compactMap(\.oldLine) == Array(1...max(split(old).count, 1)).prefix(split(old).count).map { $0 })
        #expect(lines.compactMap(\.newLine) == Array(1...max(split(new).count, 1)).prefix(split(new).count).map { $0 })
        #expect(Set(lines.map(\.id)).count == lines.count)
    }

    /// Random edits find mistakes that hand-picked examples miss.
    @Test func randomEditsAreCorrect() {
        var generator = SeededGenerator(seed: 42)

        for _ in 0..<300 {
            let old = (0..<Int.random(in: 1...14, using: &generator)).map { _ in
                String(Int.random(in: 0...4, using: &generator))
            }
            var new = old

            for _ in 0..<Int.random(in: 0...5, using: &generator) {
                let index = Int.random(in: 0...new.count, using: &generator)
                if Bool.random(using: &generator), index < new.count, new.count > 1 {
                    new.remove(at: index)
                } else {
                    new.insert("new", at: index)
                }
            }

            let lines = LineDiff.lines(
                from: old.joined(separator: "\n"), to: new.joined(separator: "\n"), context: 100
            )

            if old == new {
                #expect(lines.isEmpty)
            } else {
                let rebuilt = rebuild(lines)
                #expect(rebuilt.old == old)
                #expect(rebuilt.new == new)
            }
        }
    }

    @Test func identicalFilesHaveNothingToShow() {
        #expect(LineDiff.lines(from: "a\nb\n", to: "a\nb\n").isEmpty)
        // Only the newline at the end is different.
        #expect(LineDiff.lines(from: "a\nb", to: "a\nb\n").isEmpty)
        #expect(LineDiff.counts(from: "a", to: "a") == .init())
    }

    /// The old version showed everything between the first and last change as replaced.
    @Test func separateChangesStaySeparate() {
        let old = (1...40).map(String.init)
        var new = old
        new[4] = "five"
        new[34] = "thirty-five"

        let lines = LineDiff.lines(from: old.joined(separator: "\n"), to: new.joined(separator: "\n"))
        #expect(lines.filter { $0.kind == .removed }.map(\.content) == ["5", "35"])
        #expect(lines.filter { $0.kind == .added }.map(\.content) == ["five", "thirty-five"])
        #expect(lines.filter { $0.kind == .hunk }.map(\.content) == [
            "1 unchanged line", "23 unchanged lines", "2 unchanged lines"
        ])
        #expect(LineDiff.counts(from: old.joined(separator: "\n"), to: new.joined(separator: "\n"))
            == .init(additions: 2, deletions: 2))
    }

    @Test func handlesNewFilesWindowsLinesAndLimits() {
        #expect(LineDiff.lines(from: nil, to: "a\nb\n").map(\.kind) == [.added, .added])
        #expect(LineDiff.counts(from: "a\r\nb\r\n", to: "a\r\nB\r\n") == .init(additions: 1, deletions: 1))

        let limited = LineDiff.lines(from: nil, to: (1...50).map(String.init).joined(separator: "\n"), limit: 10)
        #expect(limited.count == 11)
        #expect(limited.last?.content == "… 40 more lines not shown")
    }

    @Test func hugeRewritesStayFast() {
        let old = (0..<6_000).map { "old \($0)" }.joined(separator: "\n")
        let new = (0..<6_000).map { "new \($0)" }.joined(separator: "\n")
        let start = Date()
        #expect(LineDiff.counts(from: old, to: new) == .init(additions: 6_000, deletions: 6_000))
        #expect(Date().timeIntervalSince(start) < 2)
    }

    private struct SeededGenerator: RandomNumberGenerator {
        private var state: UInt64

        init(seed: UInt64) {
            state = seed
        }

        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state ^ (state >> 33)
        }
    }
}

// MARK: - Markdown

struct MarkdownParserTests {
    @Test func parsesEveryKindOfBlock() {
        let blocks = MarkdownParser.parse("""
        # Title
        First line
        continues.

        - one
          - nested
            more nested text
        - [x] done
        1. first
        2) second

        > quoted
        > text

        ---
        | A | B |
        |---|:-:|
        | `x|y` | a \\| b |
        | short |

        ```swift
        let x = 1
        ```
        """)

        #expect(blocks == [
            .heading(level: 1, text: "Title"),
            .paragraph("First line continues."),
            .listItem(marker: .bullet, depth: 0, text: "one"),
            .listItem(marker: .bullet, depth: 1, text: "nested more nested text"),
            .listItem(marker: .task(isDone: true), depth: 0, text: "done"),
            .listItem(marker: .number(1), depth: 0, text: "first"),
            .listItem(marker: .number(2), depth: 0, text: "second"),
            .quote("quoted\ntext"),
            .rule,
            .table(headers: ["A", "B"], rows: [["`x|y`", "a | b"], ["short", ""]]),
            .code(language: "swift", text: "let x = 1", isClosed: true)
        ])
    }

    @Test(arguments: [2, 3, 4])
    func nestsListsWhateverTheIndent(width: Int) {
        let pad = String(repeating: " ", count: width)
        let blocks = MarkdownParser.parse("- a\n\(pad)- b\n\(pad)\(pad)- c\n\(pad)- d\n- e")

        let depths = blocks.compactMap { block -> Int? in
            if case .listItem(_, let depth, _) = block { return depth }
            return nil
        }
        #expect(depths == [0, 1, 2, 1, 0])
    }

    @Test func handlesCodeThatIsStillBeingWritten() {
        #expect(MarkdownParser.parse("Here:\n```py\nx = 1") == [
            .paragraph("Here:"), .code(language: "py", text: "x = 1", isClosed: false)
        ])
    }

    @Test func codeBlocksCanContainFencesAndBeIndented() {
        #expect(MarkdownParser.parse("````md\n```swift\nx\n```\n````") == [
            .code(language: "md", text: "```swift\nx\n```", isClosed: true)
        ])
        #expect(MarkdownParser.parse("- step\n  ```sh\n  ls\n    -la\n  ```") == [
            .listItem(marker: .bullet, depth: 0, text: "step"),
            .code(language: "sh", text: "ls\n  -la", isClosed: true)
        ])
    }

    @Test(arguments: [
        "2024. That was the year.", "#hashtag", "a | b without a table", "--flag", "**bold** start",
        "```inline``` code", "-5 degrees"
    ])
    func ordinaryTextStaysText(text: String) {
        #expect(MarkdownParser.parse(text) == [.paragraph(text)])
    }

    @Test func keepsLineBreaksOnlyWhereAsked() {
        #expect(MarkdownParser.parse("one  \ntwo\nthree") == [.paragraph("one\ntwo three")])
        #expect(MarkdownParser.parse("") == [])
        #expect(MarkdownParser.parse("a\r\n\r\nb") == [.paragraph("a"), .paragraph("b")])
    }

    /// A reply is parsed again each time more of it arrives, so every partial version has to
    /// work too.
    @Test func everyPartOfAReplyCanBeParsed() {
        let reply = "# T\n\n- a\n  - b\n\n| A | B |\n|--|--|\n| 1 | \\| |\n\n> q\n\n```swift\nlet x = \"`\"\n```\n\n1. x\\"

        for length in 0...reply.count {
            _ = MarkdownParser.parse(String(reply.prefix(length)))
        }
        #expect(MarkdownParser.parse(reply).count == 7)
    }
}

// MARK: - Code highlighting

struct SyntaxHighlighterTests {
    private func text(_ kind: SyntaxHighlighter.Kind, in code: String, _ language: String) -> [String] {
        SyntaxHighlighter.tokens(in: code, language: language).filter { $0.kind == kind }.map(\.text)
    }

    /// Styling must never change the code: people copy it.
    @Test(arguments: ["swift", "js", "python", "bash", "rust", "sql", "json", "yaml", "css", "go", "c", "unknown", ""])
    func neverChangesTheCode(language: String) {
        for code in [
            "", "\"", "'", "`", "/*", "//", "#", "\\", "\"\"\"", "\"\\", "let s = \"a\\\"b\" // c\n/* x",
            "don't stop", "let e = \"👩‍👩‍👧 é\"\r\nnext", "'''doc'''\nx = 1 # y", "echo \"$#\" # count", "fn f<'a>(x: &'a str) {}",
            "`multi\nline ${x}`", "SELECT * FROM t -- note", "a /* b */ c /* d"
        ] {
            let joined = SyntaxHighlighter.tokens(in: code, language: language).map(\.text).joined()
            #expect(Array(joined.unicodeScalars) == Array(code.unicodeScalars))
        }
    }

    @Test func findsKeywordsStringsAndComments() {
        let swift = "let name = \"let\" // let\nletter()"
        #expect(text(.keyword, in: swift, "swift") == ["let"])
        #expect(text(.string, in: swift, "swift") == ["\"let\""])
        #expect(text(.comment, in: swift, "swift") == ["// let"])

        #expect(text(.comment, in: "echo $# # count", "bash") == ["# count"])
        #expect(text(.keyword, in: "SELECT id FROM t", "sql") == ["SELECT", "FROM"])
        #expect(text(.string, in: "fn f<'a>() {}", "rust").isEmpty)
        // A stray apostrophe only affects its own line.
        #expect(text(.keyword, in: "x = 'oops\nreturn x", "python") == ["return"])
    }

    @Test func veryLongCodeIsLeftPlain() {
        let code = String(repeating: "let x = 1\n", count: 10_000)
        #expect(SyntaxHighlighter.tokens(in: code, language: "swift") == [.init(kind: .plain, text: code)])
    }
}

// MARK: - Conversation layout

struct TranscriptTests {
    private func call(_ id: String, _ name: String = "read_file", path: String = "a.swift") -> ToolCallRequest {
        ToolCallRequest(id: id, name: name, argumentsJSON: "{\"path\":\"\(path)\"}")
    }

    private func result(_ id: String, _ content: String = "ok", edits: Bool = false) -> LLMMessage {
        LLMMessage(
            role: .tool, content: content, toolCallID: id, toolName: "tool",
            diffOriginalContent: edits ? "a" : nil, diffProposedContent: edits ? "b" : nil, diffPath: edits ? "/a" : nil
        )
    }

    @Test func groupsStepsAcrossRepliesUntilTheAgentSaysSomething() {
        let items = TranscriptBuilder.items(from: [
            LLMMessage(role: .user, content: "go"),
            LLMMessage(role: .assistant, content: "Looking.", toolCalls: [call("1"), call("2")]),
            result("2"), result("1"),
            LLMMessage(role: .assistant, content: "", toolCalls: [call("3")]),
            result("3"),
            LLMMessage(role: .assistant, content: "Now editing.", toolCalls: [call("4", "edit_file")]),
            result("4", edits: true),
            LLMMessage(role: .assistant, content: "Done.")
        ], isGenerating: false)

        let shape = items.map { item -> String in
            switch item {
            case .message(let message): return message.content
            case .activity(let group): return group.steps.map(\.id).joined(separator: ",")
            case .terminal: return "terminal"
            case .images: return "images"
            }
        }
        #expect(shape == ["go", "Looking.", "1,2,3", "Now editing.", "4", "Done."])
        #expect(Set(items.map(\.id)).count == items.count)

        guard case .activity(let group) = items[2] else {
            Issue.record("Expected a group of steps")
            return
        }
        // Results can arrive in any order. Each one belongs to its own call.
        #expect(group.steps.map { $0.result?.toolCallID } == ["1", "2", "3"])
    }

    @Test func emptyRepliesOnlyShowWhileBeingWritten() {
        let messages = [LLMMessage(role: .user, content: "hi"), LLMMessage(role: .assistant, content: "")]
        #expect(TranscriptBuilder.items(from: messages, isGenerating: true).count == 2)
        #expect(TranscriptBuilder.items(from: messages, isGenerating: false).count == 1)
    }

    @Test(arguments: [
        LLMMessage(role: .assistant, content: "", reasoning: "Hmm."),
        LLMMessage(role: .assistant, content: "<think>Hmm."),
        LLMMessage(role: .assistant, content: "<think>Hmm.</think>\n")
    ])
    func thinkingAloneCountsAsAnEmptyReply(reply: LLMMessage) {
        let messages = [LLMMessage(role: .user, content: "hi"), reply]
        #expect(TranscriptBuilder.items(from: messages, isGenerating: true).count == 2)
        #expect(TranscriptBuilder.items(from: messages, isGenerating: false).count == 1)
    }

    @Test func thinkingBetweenStepsKeepsThemInOneGroup() {
        let items = TranscriptBuilder.items(from: [
            LLMMessage(role: .assistant, content: "", toolCalls: [call("1")], reasoning: "First."),
            result("1"),
            LLMMessage(role: .assistant, content: "<think>Next.</think>", toolCalls: [call("2")]),
            result("2")
        ], isGenerating: false)

        guard items.count == 1, case .activity(let group) = items[0] else {
            Issue.record("Expected one group of steps")
            return
        }
        #expect(group.steps.map(\.id) == ["1", "2"])
    }

    /// A group keeps its ID as it grows. Otherwise it would close itself while being read.
    @Test func groupsKeepTheirIdentityAsTheyGrow() {
        let first = LLMMessage(role: .assistant, content: "", toolCalls: [call("1")])
        let second = LLMMessage(role: .assistant, content: "", toolCalls: [call("2")])
        let before = TranscriptBuilder.items(from: [first], isGenerating: true)
        let after = TranscriptBuilder.items(from: [first, result("1"), second], isGenerating: true)
        #expect(before.map(\.id) == after.map(\.id))
    }

    @Test func importantStepsAreNeverHidden() {
        func isImportant(_ result: LLMMessage?) -> Bool {
            ActivityStep(call: call("1"), result: result).isImportant
        }

        #expect(isImportant(result("1", edits: true)))
        #expect(isImportant(result("1", "Error: missing")))
        #expect(isImportant(result("1", "\(ToolOutcome.rejectedPrefix) this change.")))
        #expect(isImportant(nil))
        #expect(!isImportant(result("1")))
    }

    @Test func summarizesSteps() {
        func summary(_ steps: [ActivityStep]) -> String {
            ActivityGroup(id: "g", steps: steps).summary
        }
        func step(_ name: String, _ path: String = "a", edits: Bool = false) -> ActivityStep {
            let id = UUID().uuidString
            return ActivityStep(call: call(id, name, path: path), result: result(id, edits: edits))
        }

        #expect(summary([step("read_file", "a"), step("read_file", "a"), step("read_file", "b")]) == "Read 2 files")
        #expect(summary([
            step("read_file"), step("search_files"), step("find_files"),
            step("str_replace", "a", edits: true), step("edit_file", "a", edits: true), step("run_terminal_command")
        ]) == "Read 1 file, searched twice, edited 1 file, ran 1 command")
        // A rejected edit didn't change anything, so don't say it did.
        #expect(summary([step("edit_file")]) == "Took 1 step")
        #expect(summary([step("read_file"), step("edit_file")]) == "Read 1 file, took 1 other step")
        #expect(summary([step(AgentTodoList.toolName)]) == "Took 1 step")
    }

    @Test func splitsSavedTerminalResults() throws {
        let output = try #require(TerminalOutput(content: """
        Terminal command finished with exit code 0 in 12ms.

        Working directory: `/p`

        ```bash
        $ ls -la
        ```

        ```text
        a.txt
        # not a heading
        ```
        """))

        #expect(output.headline == "Terminal command finished with exit code 0 in 12ms.")
        #expect(output.command == "ls -la")
        #expect(output.output == "a.txt\n# not a heading")
        #expect(TerminalOutput(content: ToolOutcome.cancelledMessage) == nil)
    }
}

struct ConnectionDraftTests {
    @Test(arguments: [
        ("128000", 128_000), ("128,000", 128_000), ("128k", 128_000), (" 32K tokens", nil), ("", nil), ("abc", nil), ("0", nil)
    ] as [(String, Int?)])
    func readsContextLengths(text: String, expected: Int?) {
        var draft = APIProviderDraft()
        draft.contextLength = text

        if text.contains("tokens") {
            // "tokens" also has a "k" in it, which must not be read as "thousand" twice.
            #expect(draft.config.contextLength == 32_000)
        } else {
            #expect(draft.config.contextLength == expected)
        }
    }
}

struct SidePanelTests {
    @Test(arguments: stride(from: 0.0, through: 2_400, by: 37).map { $0 }, [0.0, 300, 440, 900, 5_000])
    func bothSidesStayUsableAtAnySize(available: Double, preferred: Double) {
        let width = SidePanelSizing.inspector.panelWidth(preferred: preferred, available: available)
        let content = available - width

        #expect(width >= 0 && width <= available)
        // Either both sides fit, or the panel takes all the space.
        #expect(content == 0
            || (width >= SidePanelMetrics.minimumWidth && content >= SidePanelMetrics.minimumContentWidth))
    }
}
