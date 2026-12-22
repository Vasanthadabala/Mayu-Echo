import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Mayu_Echo

/// Text that's laid out bit by bit as a reply streams has to come out as if it were laid out at
/// once.
@MainActor
struct IncrementalTextTests {
    private func styled(_ markdown: String) -> NSAttributedString {
        MarkdownText.attributedString(for: MarkdownParser.parse(markdown)) { _, _ in 12 }
    }

    @Test func measuresTheSameAsAFreshLayout() {
        let reply = """
        ## What changed

        The **view model** keeps `isGenerating` in step with the turn ✅, and 日本語 works too.

        - one item that is long enough to wrap onto another line at this width
        - 👩‍👩‍👧‍👦 another

        > A quote, then `code` at the end.
        """
        let measurer = TextMeasurer()
        var lengths = Array(stride(from: 1, through: reply.count, by: 7)) + [reply.count]
        // And shorter again, as when another message is measured next.
        lengths += [reply.count / 2, 3, reply.count]

        for length in lengths {
            let text = styled(String(reply.prefix(length)))

            for width in [CGFloat(180), 420] {
                #expect(measurer.size(of: text, width: width) == TextMeasurer().size(of: text, width: width), "\(length) characters, \(width) wide")
            }
        }
    }

    @Test func findsWhereTwoTextsPart() {
        let plain = NSAttributedString(string: "one two")
        #expect(plain.sharedPrefixLength(with: NSAttributedString(string: "one two three")) == 7)
        #expect(plain.sharedPrefixLength(with: NSAttributedString(string: "one too")) == 5)
        #expect(plain.sharedPrefixLength(with: NSAttributedString()) == 0)

        // The same words in another style aren't the same.
        let bold = NSMutableAttributedString(string: "one two")
        bold.addAttribute(.font, value: NSFont.boldSystemFont(ofSize: 13), range: NSRange(location: 4, length: 3))
        #expect(plain.sharedPrefixLength(with: bold) == 4)

        // These emoji share their first half, and the family starts with the woman.
        #expect(NSAttributedString(string: "a😀").sharedPrefixLength(with: NSAttributedString(string: "a😁")) == 1)
        #expect(NSAttributedString(string: "a👩").sharedPrefixLength(with: NSAttributedString(string: "a👩‍👧")) == 1)
    }

    @Test func showingTheSameTextKeepsTheSelection() {
        let view = SelectableText.makeTextView()
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 100)
        let coordinator = SelectableText.Coordinator()

        #expect(coordinator.show(styled("Done ✅ with it"), in: view))
        view.setSelectedRange(NSRange(location: 0, length: 4))
        #expect(!coordinator.show(styled("Done ✅ with it"), in: view))
        #expect(coordinator.show(styled("Done ✅ with it, and more"), in: view))

        #expect(view.string == styled("Done ✅ with it, and more").string)
        #expect(view.selectedRange() == NSRange(location: 0, length: 4))
    }
}

struct StreamingFixTests {
    /// Many emoji, and vowel signs in Indian languages, are split between tokens.
    @Test func charactersSplitBetweenTokensKeepTheCall() {
        var filter = ToolAwareStreamFilter()
        let tokens = [
            "<think>\nhappy \u{1F469}", "\u{200D}\u{1F467} and த", "\u{0BBF}\n</think>\n",
            "```tool_call\n{\"name\": \"read_file\", \"arguments\": {\"path\": \"a\"}}\n```"
        ]
        let shown = tokens.map { filter.consume($0) }.joined()
        let finished = filter.finish()

        #expect(finished.calls.map(\.name) == ["read_file"])
        #expect(!(shown + finished.text).contains("tool_call"))
    }

    @Test func aSignatureAloneDoesntGainEmptyText() throws {
        var fields = OpenAIReplyFields()
        fields.add(["reasoning_details": [["type": "reasoning.text", "index": 0, "signature": "S"]]])
        let details = try #require(fields.reply(callIDs: [:])?.openAIMessageFields["reasoning_details"] as? [[String: Any]])

        #expect(details.count == 1 && details[0]["text"] == nil && details[0]["signature"] as? String == "S")
    }
}

struct SearchLimitTests {
    private func search(_ arguments: String, in project: TemporaryProject) -> String {
        if case .text(let text) = ProjectAgentTools.execute(
            name: "search_files", argumentsJSON: arguments, toolCallID: "1", context: project.context, access: .readOnly
        ) {
            return text
        }

        Issue.record("Expected text")
        return ""
    }

    @Test func givesUpOnAPatternThatNeverEnds() throws {
        let project = try TemporaryProject([
            "slow.txt": String(repeating: "a", count: 40) + "!\n",
            "quick.txt": "ab\n"
        ])
        let started = Date()
        let result = search(#"{"query": "(a+)+$|ab", "is_regex": true}"#, in: project)

        #expect(Date().timeIntervalSince(started) < 15)
        #expect(result.contains("quick.txt"))
    }

    @Test func aMatcherStopsAtItsTimeLimit() throws {
        let regex = try NSRegularExpression(pattern: "(a+)+$")
        let matcher = LineMatcher(query: "", regex: regex, deadline: Date() + 0.3)
        let started = Date()
        matcher.startFile()

        #expect(!matcher.matches(String(repeating: "a", count: 60) + "!"))
        #expect(matcher.ranOutOfTime && matcher.isPastDeadline)
        #expect(Date().timeIntervalSince(started) < 5)
    }

    @Test func findsTextWhateverItsCase() {
        let matcher = LineMatcher(query: "Émile", regex: nil, deadline: .distantFuture)
        let line = "émile 😀 ÉMILE"

        #expect(matcher.ranges(in: line, limit: 5).map { String(line[$0]) } == ["émile", "ÉMILE"])
        #expect(matcher.ranges(in: line, limit: 1).count == 1)
        #expect(!matcher.matches("emil"))
    }
}

struct EmbeddingStoreTests {
    @Test func keepsVectorsBetweenLaunches() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vectors-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }

        let one = EmbeddingStore.key(for: "one"), two = EmbeddingStore.key(for: "two")
        let store = EmbeddingStore(projectRoot: "/p", folder: folder)
        store.add([one: [1, 2, 3], two: [4, 5, 6]])
        store.save()

        let reopened = EmbeddingStore(projectRoot: "/p", folder: folder)
        #expect(reopened.vector(for: one) == [1, 2, 3] && reopened.vector(for: two) == [4, 5, 6])
        #expect(EmbeddingStore(projectRoot: "/other", folder: folder).vector(for: one) == nil)

        // Only what's still in the project is kept.
        reopened.add([one: [1, 2, 3]])
        reopened.save(keeping: [one])
        let pruned = EmbeddingStore(projectRoot: "/p", folder: folder)
        #expect(pruned.vector(for: one) == [1, 2, 3] && pruned.vector(for: two) == nil)
    }

    @Test func ignoresAFileThatWasCutShort() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vectors-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }

        let key = EmbeddingStore.key(for: "one")
        let store = EmbeddingStore(projectRoot: "/p", folder: folder)
        store.add([key: [1, 2, 3]])
        store.save()

        let file = try #require(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        try Data(contentsOf: file).dropLast(5).write(to: file)
        #expect(EmbeddingStore(projectRoot: "/p", folder: folder).vector(for: key) == nil)
    }
}

struct ServerOutputTests {
    @Test func splitsLinesHoweverTheyArrive() {
        let splitter = LineSplitter()
        func add(_ text: String) -> [String] { splitter.adding(Data(text.utf8)).map { String(decoding: $0, as: UTF8.self) } }

        #expect(add("one\ntw") == ["one"])
        #expect(add("o") == [])
        #expect(add("\n\n\nthree\nfour") == ["two", "three"])
        #expect(splitter.remainder().map { String(decoding: $0, as: UTF8.self) } == "four")
        #expect(splitter.remainder() == nil)
    }

    private static let server = #"""
    import sys, json
    for line in sys.stdin:
        msg = json.loads(line)
        if "id" not in msg:
            continue
        if msg["method"] == "initialize":
            result = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "fake", "version": "1"}}
        else:
            result = {"tools": [{"name": "echo", "description": "Echoes", "inputSchema": {"type": "object"}}]}
        print(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "result": result}), flush=True)
    """#

    private func connection(_ program: String) -> MCPConnection {
        MCPConnection(
            config: MCPServerConfig(name: "fake", transport: .stdio, command: "python3", arguments: ["-u", "-c", program]),
            secrets: MCPServerSecrets()
        )
    }

    /// A server with nothing to say used to keep the others from being heard.
    @Test func aSilentServerDoesntHoldUpAnother() async throws {
        let silent = connection("import sys\nfor line in sys.stdin: pass")
        await #expect(throws: (any Error).self) { try await silent.start(waitingAtMost: 1) }
        // Only the wait ended.
        #expect(await silent.isStarting)

        let working = connection(Self.server)
        try await working.start(waitingAtMost: 20)
        #expect(await working.tools.map(\.name) == ["echo"])

        await working.stop()
        await silent.stop()
        #expect(await !silent.isStarting)
    }

    @Test func stoppingOneWaitLeavesTheOther() async throws {
        let shared = connection(Self.server)
        let given = Task { try await shared.start() }
        let kept = Task { try await shared.start() }
        given.cancel()

        try await kept.value
        #expect(await shared.tools.count == 1)
        await shared.stop()
    }
}

struct ProjectTreeTests {
    @Test func aFolderThatCantBeReadIsOnlyNoted() throws {
        let project = try TemporaryProject(["Sources/App.swift": "let a = 1\n", "Data/secret.txt": "x\n"])
        let data = project.path("Data")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: data)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: data) }

        let prompt = try #require(ProjectContextBuilder.makeSystemMessage(
            projectPath: project.context.rootPath,
            projectTokenLimit: 8_000,
            inputTokenBudget: 32_000,
            instructions: PromptInstructions(toolAccess: .full)
        )).content

        #expect(prompt.contains("App.swift") && prompt.contains("(can't be read)"))
        #expect(!prompt.contains("could not read the folder contents"))
    }
}

@MainActor
struct ApprovalChoicesTests {
    @Test func remembersOnlyCardsStillWaiting() {
        let choices = ApprovalChoices()
        let waiting = UUID(), done = UUID()
        choices.leftOut = [waiting: [1], done: [0]]
        choices.answers = [waiting: .init(picked: ["a"], note: ""), done: .init(picked: [], note: "b")]

        choices.keepOnly([waiting])
        #expect(choices.leftOut.keys.sorted() == [waiting].sorted())
        #expect(choices.answers.keys.sorted() == [waiting].sorted())
    }
}

@MainActor
struct PictureCopyTests {
    private func picture(width: Int, height: Int) throws -> MessageAttachment {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        return MessageAttachment(kind: .image, name: "p.png", mimeType: "image/png", data: data)
    }

    @Test func aLargePictureIsShownFromASmallCopy() async throws {
        let attachment = try picture(width: 3_000, height: 1_500)
        #expect(PictureCopies.size(of: attachment) == CGSize(width: 3_000, height: 1_500))
        #expect(PictureCopies.cached(.preview, of: attachment) == nil)

        let preview = try #require(await PictureCopies.make(.preview, of: attachment))
        let icon = try #require(await PictureCopies.make(.icon, of: attachment))
        #expect(preview.cgImage(forProposedRect: nil, context: nil, hints: nil)?.width == 1_120)
        #expect(icon.cgImage(forProposedRect: nil, context: nil, hints: nil)?.width == 64)
        #expect(PictureCopies.cached(.preview, of: attachment) === preview)
    }

    @Test func brokenPicturesHaveNoSize() {
        let broken = MessageAttachment(kind: .image, name: "p.png", mimeType: "image/png", data: Data("no".utf8))
        #expect(PictureCopies.size(of: broken) == nil)
    }
}

@MainActor
struct GitActionTests {
    private func git(_ arguments: String..., in project: TemporaryProject) {
        let result = GitClient.run(
            ["-c", "user.name=Test", "-c", "user.email=test@example.com"] + arguments,
            in: project.context.rootPath,
            bookmarkData: nil
        )
        #expect(result.succeeded, "\(arguments): \(result.failureMessage)")
    }

    @Test func readsTheBranchFromTheStatus() {
        func branch(_ line: String) -> String? { ProjectGitChangeLoader.splitBranch(from: line + "\0 M a.txt\0").head.branch }

        #expect(branch("## main...origin/main [ahead 1]") == "main")
        #expect(branch("## feature/a.b") == "feature/a.b")
        #expect(branch("## HEAD (no branch)") == nil)
        #expect(branch("## No commits yet on main") == "main")

        let new = ProjectGitChangeLoader.splitBranch(from: "## No commits yet on main\0?? a.txt\0")
        #expect(!new.head.hasCommits && new.changes == "?? a.txt\0")
        #expect(ProjectGitChangeLoader.splitBranch(from: "## main").changes.isEmpty)
    }

    @Test func readsTheChangesAgainOnlyWhenTheyDiffer() throws {
        try #require(DeveloperToolPaths.gitExecutable != nil, "Git isn't installed on this Mac")
        let project = try TemporaryProject(["a.txt": "one\n"])
        let root = project.context.rootPath
        git("init", "--quiet", "--initial-branch=main", in: project)
        git("add", "-A", in: project)
        git("commit", "--quiet", "-m", "First", in: project)
        project.write("a.txt", "two\n")
        project.write("new.txt", "x\n")

        let first = try #require(ProjectGitChangeLoader.load(projectPath: root, bookmarkData: nil, unless: nil))
        #expect(first.snapshot.files.count == 2 && first.snapshot.branch == "main" && !first.failed)
        #expect(ProjectGitChangeLoader.load(projectPath: root, bookmarkData: nil, unless: first.fingerprint) == nil)

        // The same status, with other changes in the file.
        project.write("a.txt", "three\n")
        let second = try #require(ProjectGitChangeLoader.load(projectPath: root, bookmarkData: nil, unless: first.fingerprint))
        // New files aren't in the diff.
        project.write("new.txt", "x\ny\n")
        let third = try #require(ProjectGitChangeLoader.load(projectPath: root, bookmarkData: nil, unless: second.fingerprint))
        #expect(third.snapshot.files.first { $0.path == "new.txt" }?.additions == 2)
    }

    @Test func aFileStagedJustBeforeIsAllThatsCommitted() async throws {
        try #require(DeveloperToolPaths.gitExecutable != nil, "Git isn't installed on this Mac")
        let project = try TemporaryProject(["a.txt": "one\n", "b.txt": "one\n"])
        let root = project.context.rootPath
        git("init", "--quiet", "--initial-branch=main", in: project)
        git("config", "user.name", "Test", in: project)
        git("config", "user.email", "test@example.com", in: project)
        git("add", "-A", in: project)
        git("commit", "--quiet", "-m", "First", in: project)
        project.write("a.txt", "two\n")
        project.write("b.txt", "two\n")

        let changes = ProjectChangesViewModel()
        changes.configure(projectPath: root, bookmarkData: nil)
        for _ in 0..<100 where changes.snapshot.files.count < 2 { try await Task.sleep(for: .milliseconds(50)) }
        let file = try #require(changes.snapshot.files.first { $0.path == "a.txt" })

        // Staged and committed at once, before the list has caught up.
        changes.stage(file)
        #expect(changes.snapshot.stagedCount == 0)
        #expect(await changes.commit(message: "Only a"))

        let committed = GitClient.output(["show", "--name-only", "--format="], in: root, bookmarkData: nil)
        #expect(committed?.split(separator: "\n") == ["a.txt"])
        changes.configure(projectPath: nil, bookmarkData: nil)
    }
}

/// The editor when more than one window, or something else, has the same file.
@MainActor
@Suite(.serialized)
struct SharedFileTests {
    private let project: TemporaryProject

    init() throws {
        project = try TemporaryProject(["a.swift": "one\n", "b.swift": "two\n"])
        EditorDrafts.shared.discardAll()
    }

    private func opened(_ name: String) async -> CodeEditorController {
        let editor = CodeEditorController()
        await editor.open(path: project.path(name), projectPath: project.root.path, bookmarkData: nil)
        return editor
    }

    @Test func aSecondWindowLeavesTheFirstOnesDraft() async {
        let first = await opened("a.swift")
        let second = await opened("a.swift")
        first.textView.insertText("mine ", replacementRange: NSRange(location: 0, length: 0))
        first.storeDraft()

        // It has no changes of its own, and nothing to say about the other's.
        second.storeDraft()
        second.close()
        #expect(EditorDrafts.shared.draft(for: project.path("a.swift"))?.text == "mine one\n")
        EditorDrafts.shared.discardAll()
    }

    @Test func aFileThatComesBackIsOpened() async throws {
        let editor = await opened("later.swift")
        #expect(editor.content == .unavailable)

        project.write("later.swift", "here now\n")
        await editor.checkDisk()
        #expect(editor.content == .editing && editor.text == "here now\n")
    }

    @Test func aReadOnlyFileFollowsTheDisk() async throws {
        project.write("long.txt", String(repeating: "x", count: 200_000) + "\n")
        let editor = await opened("long.txt")
        #expect(editor.isReadOnly)

        project.write("long.txt", "short\n")
        try FileManager.default.setAttributes([.modificationDate: Date() + 5], ofItemAtPath: project.path("long.txt"))
        await editor.checkDisk()
        #expect(!editor.isReadOnly && editor.textView.isEditable && editor.text == "short\n")
    }

    @Test(arguments: ["", "one", "one\ntwo\n", "a\r\nb\rc\nd", "é😀\n\u{2028}x\u{85}y", "\r\n\r\n"])
    func countsLinesAsTheTextViewDoes(text: String) {
        let text = text as NSString

        for location in 0...text.length {
            var line = 1
            var start = 0
            var next = 0

            while next < text.length {
                next = NSMaxRange(text.lineRange(for: NSRange(location: next, length: 0)))
                var end = 0
                text.getLineStart(nil, end: nil, contentsEnd: &end, for: NSRange(location: next - 1, length: 0))

                // Past the line's ending, so on the next one.
                guard next <= location, end < next else {
                    break
                }

                line += 1
                start = next
            }

            let cursor = CodeEditorController.lineAndColumn(at: location, in: text)

            // Between the halves of one line ending there's no line to be on.
            if location == 0 || location == text.length || text.character(at: location - 1) != 0x0D || text.character(at: location) != 0x0A {
                #expect(cursor.line == line && cursor.column == location - start + 1, "at \(location)")
            }
        }
    }

    @Test func newLinesAtTheEndOfAWindowsFileMatch() {
        let edit = CodeAssist.EditRequest(path: "a.cs", before: "a\r\nb\r\n", selection: "", after: "", instruction: "x")
        #expect(CodeAssist.cleanedEdit("c\nd", for: edit).contains("c\r\nd"))
    }
}

@MainActor
struct ComposerTextTests {
    @Test func replacedTextCantBeUndoneInto() throws {
        var text = "", height = CGFloat(0), isComposing = false
        let coordinator = ChatInputTextView.Coordinator(
            text: .init(get: { text }, set: { text = $0 }),
            height: .init(get: { height }, set: { height = $0 }),
            isComposing: .init(get: { isComposing }, set: { isComposing = $0 })
        )
        let view = SubmitTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 40))
        view.allowsUndo = true
        view.delegate = coordinator
        view.onComposing = { coordinator.setComposing($0) }

        view.insertText("hello", replacementRange: NSRange(location: 0, length: 0))
        #expect(text == "hello")
        #expect(view.undoManager === coordinator.undoManager(for: view))
        #expect(view.undoManager?.canUndo == true)

        // Sent, so the box is emptied.
        text = ""
        coordinator.show("", in: view)
        #expect(view.string.isEmpty && view.undoManager?.canUndo == false)

        // A word being composed isn't in the text yet, and showing the text leaves it alone.
        view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(isComposing)
        coordinator.show(text, in: view)
        #expect(view.string == "に")
        view.insertText("日", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(!isComposing && text == "日")
    }

    @Test func mentionsAreFoundInLongText() {
        let paste = String(repeating: "lorem ipsum é ", count: 20_000)
        #expect(FileMentionParser.activeMention(in: paste) == nil)
        #expect(FileMentionParser.activeMention(in: paste + "@Read") != nil)
        #expect(FileMentionParser.activeMention(in: paste + "me@example") == nil)
    }
}

@MainActor
struct ClosedWindowTests {
    @Test func endsItsShellsAndForgetsThem() async throws {
        let project = try TemporaryProject([:])
        let terminals = TerminalSessions()
        var processID: pid_t = 0

        do {
            let session = terminals.session(projectPath: project.context.rootPath, bookmarkData: nil)
            session.startIfNeeded()
            processID = session.shellProcessID
        }

        try #require(processID > 0 && kill(processID, 0) == 0)
        terminals.endAll()

        // Not even left as a dead process, which `kill` would still find.
        for _ in 0..<100 where kill(processID, 0) == 0 { try await Task.sleep(for: .milliseconds(100)) }
        #expect(kill(processID, 0) == -1 && errno == ESRCH)
    }
}
