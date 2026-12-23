import AppKit
import Foundation
import PDFKit
import SwiftData
import Testing
@testable import Mayu_Echo

// MARK: - Terminal and git

/// These run real processes inside the app's sandbox, which is where they used to fail.
@Suite(.serialized)
struct SandboxedProcessTests {
    private let runner = TerminalCommandRunner()

    private func run(_ command: String, in project: TemporaryProject, timeout: TimeInterval = 20) async -> TerminalCommandResult {
        await runner.run(
            command: command, workingDirectoryPath: project.context.rootPath, bookmarkData: nil, timeout: timeout
        )
    }

    @Test func runsCommandsAndReportsHowTheyEnded() async throws {
        let project = try TemporaryProject(["a.txt": "hello"])
        let success = await run("cat a.txt; echo problem >&2", in: project)
        #expect(success.exitCode == 0 && success.ending == .exited)
        #expect(success.standardOutput == "hello")
        #expect(success.standardError.contains("problem"))
        #expect(await run("exit 3", in: project).exitCode == 3)
    }

    @Test func slowCommandsAreStopped() async throws {
        let result = await run("echo started; sleep 30", in: try TemporaryProject([:]), timeout: 1)
        #expect(result.ending == .timedOut)
        #expect(result.standardOutput.contains("started"))
        #expect(result.duration < 8)
    }

    @Test func stoppingACommandEndsEverythingItStarted() async throws {
        let project = try TemporaryProject([:])
        let task = Task { await run("(sleep 2; touch survived) & sleep 30", in: project) }
        try await Task.sleep(for: .milliseconds(700))
        task.cancel()

        let result = await task.value
        #expect(result.ending == .cancelled)
        #expect(result.duration < 6)

        // If the background job were still running, it would create this file.
        try await Task.sleep(for: .seconds(3))
        #expect(!project.exists("survived"))
    }

    @Test func processesThatIgnoreTerminationAreKilled() async throws {
        let result = await run("trap '' TERM; while true; do sleep 1; done", in: try TemporaryProject([:]), timeout: 1)
        #expect(result.ending == .timedOut)
        #expect(result.duration < 8)
    }

    @Test func neverHangsOnInputOrBackgroundJobs() async throws {
        let project = try TemporaryProject([:])
        #expect(await run("read answer; echo done", in: project).duration < 5)

        // This keeps the output pipe open long after the shell exits.
        let background = await run("sleep 15 & echo ready", in: project)
        #expect(background.standardOutput.contains("ready"))
        #expect(background.duration < 6)
    }

    @Test func hugeOutputIsLimited() async throws {
        let result = await run("yes 0123456789 | head -c 5000000; echo LAST", in: try TemporaryProject([:]))
        #expect(result.standardOutput.hasSuffix("LAST\n"))
        #expect(result.standardOutput.utf8.count < 600_000)
    }

    @Test func gitWorksInsideTheSandbox() async throws {
        try #require(DeveloperToolPaths.gitExecutable != nil, "Git isn't installed on this Mac")

        let project = try TemporaryProject(["sub/My File.txt": "one\n", "outside.txt": "x\n"])
        let root = project.context.rootPath

        func git(_ arguments: String..., at path: String? = nil) -> GitResult {
            GitClient.run(
                ["-c", "user.name=Test", "-c", "user.email=test@example.com"] + arguments,
                in: path ?? root,
                bookmarkData: nil
            )
        }

        #expect(!GitClient.isRepository(root, bookmarkData: nil))
        let initResult = git("init", "--quiet", "--initial-branch=main")
        try #require(initResult.succeeded, "\(initResult.failureMessage)")
        #expect(!GitClient.hasCommits(root, bookmarkData: nil))

        // Before the first commit, there's no HEAD to compare with.
        #expect(git("add", "-A").succeeded)
        #expect(GitClient.workingTreeDiff(root, bookmarkData: nil)?.contains("+one") == true)
        #expect(git("commit", "--quiet", "-m", "First").succeeded)
        #expect(GitClient.hasCommits(root, bookmarkData: nil))

        project.write("sub/My File.txt", "ONE\n")
        project.write("sub/ünew.txt", "a\nb\n")
        project.write("outside.txt", "changed\n")

        // A project that's a folder inside the repository only sees its own files.
        let snapshot = ProjectGitChangeLoader.loadSnapshot(projectPath: project.path("sub"), bookmarkData: nil)
        #expect(snapshot.errorMessage == nil)
        #expect(snapshot.branch == "main")
        #expect(Set(snapshot.files.map(\.path)) == ["My File.txt", "ünew.txt"])

        let edited = try #require(snapshot.files.first { $0.path == "My File.txt" })
        #expect(edited.additions == 1 && edited.deletions == 1)
        #expect(!edited.isStaged)
        #expect(snapshot.files.first { $0.path == "ünew.txt" }?.additions == 2)
        #expect(snapshot == ProjectGitChangeLoader.loadSnapshot(projectPath: project.path("sub"), bookmarkData: nil))

        #expect(git("add", "--", "My File.txt", at: project.path("sub")).succeeded)
        let staged = ProjectGitChangeLoader.loadSnapshot(projectPath: root, bookmarkData: nil)
        #expect(staged.stagedCount == 1)
        #expect(staged.files.count == 3)

        let summary = try #require(GitClient.promptSummary(root, bookmarkData: nil))
        #expect(summary.contains("Branch: main") && summary.contains("First"))

        // The agent's own git commands must work too, not just the review panel's.
        let terminal = await run("git status --short", in: project)
        #expect(terminal.exitCode == 0, "\(terminal.combinedOutput)")
        #expect(terminal.standardOutput.contains("outside.txt"))
    }
}

// MARK: - Scripted model

/// Stands in for a model provider, so the real engine and agent loop can be tested without a
/// network. Replies are played back in order.
final class ScriptedProvider: URLProtocol, @unchecked Sendable {
    enum Reply {
        case text(String)
        case tools([(name: String, arguments: [String: Any])])
        case error(Int, String, parameter: String? = nil)
        case events([String])
        /// Never finishes, like a model that's still thinking.
        case hang
        /// Sends these events, then never finishes, like a model partway through a reply.
        case hangAfter([String])
        /// Sends these events, then loses the connection, as a network can while a model thinks.
        case dropConnection([String])
    }

    static let host = "scripted.localhost"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies: [Reply] = []
    nonisolated(unsafe) private static var recorded: [[String: Any]] = []
    nonisolated(unsafe) private static var recordedEndpoints: [String] = []
    /// What to say when asked about the model. Nil means this isn't offered.
    nonisolated(unsafe) private static var modelInfo: String?

    static func start(_ script: [Reply], modelInfo info: String? = nil) {
        URLProtocol.registerClass(ScriptedProvider.self)
        lock.withLock {
            replies = script
            recorded = []
            recordedEndpoints = []
            modelInfo = info
        }
    }

    static var requests: [[String: Any]] {
        lock.withLock { recorded }
    }

    /// The last part of the address each request was sent to.
    static var endpoints: [String] {
        lock.withLock { recordedEndpoints }
    }

    /// The messages sent in one request.
    static func messages(inRequest index: Int) -> [[String: Any]] {
        let requests = requests
        return requests.indices.contains(index) ? requests[index]["messages"] as? [[String: Any]] ?? [] : []
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == host
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        // Asking about the model isn't part of the conversation.
        if request.httpMethod == "GET" {
            let info = Self.lock.withLock { Self.modelInfo }
            respond(info == nil ? 404 : 200, [], body: info ?? "{}")
            return
        }

        let body = Self.body(of: request)
        let endpoint = request.url?.lastPathComponent ?? ""
        let reply: Reply = Self.lock.withLock {
            Self.recordedEndpoints.append(endpoint)
            Self.recorded.append((try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:])
            return Self.replies.isEmpty ? .error(418, "The script has no more replies") : Self.replies.removeFirst()
        }

        switch reply {
        case .text(let text):
            respond(200, [Self.delta(["content": text])])
        case .events(let events):
            respond(200, events)
        case .error(let status, let message, let parameter):
            var error = ["message": message]
            error["param"] = parameter
            respond(status, [], body: Self.json(["error": error]))
        case .tools(let tools):
            respond(200, [Self.delta(["tool_calls": tools.enumerated().map { index, tool in
                [
                    "index": index,
                    "id": "call-\(UUID().uuidString)",
                    "function": ["name": tool.name, "arguments": Self.json(tool.arguments)]
                ] as [String: Any]
            }])])
        case .hang:
            sendHeaders(200)
        case .hangAfter(let events):
            // Without a type, URLSession holds back the start of a response to guess one, so
            // text from a reply that hasn't finished would never arrive.
            sendHeaders(200, contentType: "text/event-stream")
            client?.urlProtocol(self, didLoad: Data(events.map { "data: \($0)\n\n" }.joined().utf8))
        case .dropConnection(let events):
            sendHeaders(200)
            client?.urlProtocol(self, didLoad: Data(events.map { "data: \($0)\n\n" }.joined().utf8))
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        }
    }

    override func stopLoading() {}

    static func delta(_ delta: [String: Any]) -> String {
        json(["choices": [["delta": delta]]])
    }

    static func json(_ object: Any) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), as: UTF8.self)
    }

    private func sendHeaders(_ status: Int, contentType: String? = nil) {
        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: nil,
                headerFields: contentType.map { ["Content-Type": $0] }
              ) else {
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    }

    private func respond(_ status: Int, _ events: [String], body: String? = nil) {
        sendHeaders(status)
        let text = body ?? (events + ["[DONE]"]).map { "data: \($0)\n\n" }.joined()
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    /// URLSession turns a request's body into a stream before a URLProtocol sees it.
    private static func body(of request: URLRequest) -> Data {
        guard let stream = request.httpBodyStream else {
            return request.httpBody ?? Data()
        }

        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)

        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { return data }
            data.append(contentsOf: buffer[..<count])
        }
    }
}

// MARK: - Agent

@MainActor
@Suite(.serialized)
struct AgentTests {
    /// A chat in a temporary project, connected to the scripted provider.
    @MainActor
    private final class Session {
        let viewModel: ChatSessionViewModel
        let project: TemporaryProject
        let container: ModelContainer
        let config: APIProviderConfig

        init(
            _ files: [String: String] = [:],
            mode: AgentMode = .manual,
            format: APIProviderFormat = .openAICompatible,
            modelInfo: String? = nil,
            script: [ScriptedProvider.Reply]
        ) throws {
            ScriptedProvider.start(script, modelInfo: modelInfo)
            project = try TemporaryProject(files)
            // A new address each time, so what the engine learned in one test can't affect another.
            config = APIProviderCatalog.upsert(APIProviderConfig(
                name: "Scripted",
                baseURL: "http://\(ScriptedProvider.host)/\(UUID().uuidString)",
                format: format,
                modelID: "scripted"
            ), apiKey: nil)
            container = try ModelContainer(
                for: Item.self, ChatMessageRecord.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true)
            )

            let item = Item(timestamp: Date(), title: "New chat", parentProjectPath: project.context.rootPath)
            container.mainContext.insert(item)
            try container.mainContext.save()

            viewModel = ChatSessionViewModel(engine: LocalAIEngineRouter())
            viewModel.configure(item: item, modelContext: container.mainContext)
            viewModel.selectedModel = config.asLLMModel
            viewModel.agentMode = mode
        }

        deinit {
            let config = config
            Task { @MainActor in APIProviderCatalog.remove(config) }
        }

        func wait(_ description: String, seconds: Double = 12, until condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)

            while !condition() {
                guard Date() < deadline else {
                    throw TestFailure("Timed out waiting for: \(description). Error: \(viewModel.turnError ?? "none")")
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        func finish() async throws {
            try await wait("the turn to finish") { !self.viewModel.isGenerating }
        }

        var lastReply: String? {
            viewModel.messages.last { $0.role == .assistant }?.content
        }

        /// Reopens the chat from storage, as if the app had been restarted.
        func reloadedMessages() throws -> [LLMMessage] {
            try container.mainContext.save()
            let descriptor = FetchDescriptor<ChatMessageRecord>(sortBy: [SortDescriptor(\.createdAt)])
            return try container.mainContext.fetch(descriptor).map(\.message)
        }
    }

    private static func replace(_ old: String, _ new: String) -> (name: String, arguments: [String: Any]) {
        ("str_replace", ["path": "a.txt", "old_str": old, "new_str": new])
    }

    /// A long audit used to stop after 30 steps.
    @Test func keepsGoingPastThirtySteps() async throws {
        let count = 35
        let files = Dictionary(uniqueKeysWithValues: (0..<count).map { ("f\($0).txt", "file \($0)") })
        let session = try Session(files, mode: .ask, script:
            (0..<count).map { .tools([("read_file", ["path": "f\($0).txt"])]) } + [.text("Read them all.")]
        )
        session.viewModel.send("Read every file")
        try await session.finish()

        #expect(session.lastReply == "Read them all.")
        #expect(session.viewModel.notice == nil)
        #expect(session.viewModel.turnError == nil)
    }

    @Test func stopsAnAgentThatKeepsAskingTheSameThing() async throws {
        let session = try Session(["a.txt": "SECRET"], mode: .ask, script: [
            .tools([("read_file", ["path": "a.txt"])]),
            .tools([("read_file", ["path": "a.txt"])]),
            .tools([("read_file", ["path": "a.txt"])]),
            .text("Never reached.")
        ])
        session.viewModel.send("What's in a.txt?")
        try await session.finish()

        #expect(session.viewModel.notice?.contains("same request 3 times") == true)
        #expect(session.viewModel.turnError == nil)
        #expect(session.lastReply != "Never reached.")
        // No reply is left half-finished.
        #expect(session.viewModel.messages.last?.role == .tool)
    }

    @Test func readsThenAnswers() async throws {
        let session = try Session(["a.txt": "SECRET"], mode: .ask, script: [
            .tools([("read_file", ["path": "a.txt"])]),
            .text("It says SECRET.")
        ])
        session.viewModel.send("What's in @a.txt?")
        try await session.finish()

        #expect(session.lastReply == "It says SECRET.")
        #expect(session.viewModel.turnError == nil)
        #expect(session.viewModel.generationStats.count == 2)

        let first = ScriptedProvider.messages(inRequest: 0)
        #expect((first.first?["content"] as? String)?.contains("ASK mode") == true)
        #expect((first.last?["content"] as? String)?.contains("SECRET") == true, "@a.txt wasn't attached")
        #expect((ScriptedProvider.messages(inRequest: 1).last?["content"] as? String)?.contains("SECRET") == true)
        #expect(try session.reloadedMessages() == session.viewModel.messages)
    }

    @Test func readOnlyModesNeverChangeFiles() async throws {
        let session = try Session(["a.txt": "one"], mode: .plan, script: [
            .tools([Self.replace("one", "HACKED"), ("run_terminal_command", ["command": "touch made.txt"])]),
            .text("1. Change a.txt")
        ])
        session.viewModel.send("Plan it")
        try await session.finish()

        #expect(session.project.read("a.txt") == "one")
        #expect(!session.project.exists("made.txt"))
        #expect(session.viewModel.pendingProposals.isEmpty)
        #expect(session.viewModel.canBuildPlan)
    }

    @Test func buildingAPlanSwitchesMode() async throws {
        let session = try Session(["a.txt": "one"], mode: .acceptEdits, script: [
            .text("1. Change a.txt"), .tools([Self.replace("one", "two")]), .text("Built.")
        ])
        session.viewModel.send("/plan change it")
        #expect(session.viewModel.agentMode == .plan)
        try await session.finish()

        session.viewModel.buildPlan()
        #expect(session.viewModel.agentMode == .acceptEdits)
        try await session.finish()
        #expect(session.project.read("a.txt") == "two")
        #expect(!session.viewModel.canBuildPlan)
    }

    @Test func acceptingAllEditsToOneFileKeepsThemAll() async throws {
        let session = try Session(["a.txt": "one two three"], script: [
            .tools([Self.replace("one", "1"), Self.replace("two", "2"), Self.replace("three", "3")]),
            .text("Done.")
        ])
        session.viewModel.send("Use digits")
        try await session.wait("the edits") { session.viewModel.pendingProposals.count == 3 }
        #expect(session.project.read("a.txt") == "one two three", "Nothing should change before approval")

        session.viewModel.decideAllEdits(approved: true)
        session.viewModel.decideAllEdits(approved: true)
        try await session.finish()

        #expect(session.project.read("a.txt") == "1 2 3")
        #expect(session.viewModel.messages.count { $0.role == .tool } == 3)
        #expect(session.lastReply == "Done.")
    }

    @Test func rejectedEditsAreNotApplied() async throws {
        let session = try Session(["a.txt": "one"], script: [.tools([Self.replace("one", "two")]), .text("OK.")])
        session.viewModel.send("Change it")
        try await session.wait("the edit") { session.viewModel.pendingProposals.count == 1 }
        session.viewModel.reject(session.viewModel.pendingProposals[0])
        try await session.finish()

        #expect(session.project.read("a.txt") == "one")
        let result = ScriptedProvider.messages(inRequest: 1).last?["content"] as? String
        #expect(result?.hasPrefix(ToolOutcome.rejectedPrefix) == true)
    }

    /// The card that was decided turns into a label for a moment. With another still waiting,
    /// it would only push that one around.
    @Test func whatWasDecidedShowsOnlyAfterTheLastCard() async throws {
        let session = try Session(["a.txt": "one two"], script: [
            .tools([Self.replace("one", "1"), Self.replace("two", "2")]), .text("Done.")
        ])
        session.viewModel.send("Use digits")
        try await session.wait("the edits") { session.viewModel.pendingProposals.count == 2 }
        #expect(session.viewModel.approvalOutcome == nil)

        session.viewModel.approve(session.viewModel.pendingProposals[0])
        #expect(session.viewModel.approvalOutcome == nil, "Another card is still waiting")

        session.viewModel.reject(session.viewModel.pendingProposals[0])
        #expect(session.viewModel.approvalOutcome?.text == "Rejected")
        #expect(session.viewModel.approvalOutcome?.isApproved == false)

        try await session.finish()
        try await session.wait("the label to go") { session.viewModel.approvalOutcome == nil }
    }

    @Test func acceptingEverythingSaysHowManyChanges() async throws {
        let session = try Session(["a.txt": "one two"], script: [
            .tools([Self.replace("one", "1"), Self.replace("two", "2")]), .text("Done.")
        ])
        session.viewModel.send("Use digits")
        try await session.wait("the edits") { session.viewModel.pendingProposals.count == 2 }
        session.viewModel.decideAllEdits(approved: true)

        #expect(session.viewModel.approvalOutcome?.text == "2 changes accepted")
        try await session.finish()
    }

    @Test func stoppingDecidesNothing() async throws {
        let session = try Session(["a.txt": "one"], script: [.tools([Self.replace("one", "two")])])
        session.viewModel.send("Change it")
        try await session.wait("the edit") { session.viewModel.pendingProposals.count == 1 }
        session.viewModel.cancel()

        #expect(session.viewModel.approvalOutcome == nil)
    }

    /// Before, this left the chat permanently broken.
    @Test func theChatStillWorksAfterStoppingDuringApproval() async throws {
        let session = try Session(["a.txt": "one"], script: [
            .tools([Self.replace("one", "two"), ("read_file", ["path": "a.txt"])]),
            .text("Still here.")
        ])
        session.viewModel.send("Change it")
        try await session.wait("the edit") { session.viewModel.pendingProposals.count == 1 }
        session.viewModel.cancel()

        #expect(!session.viewModel.isGenerating)
        #expect(session.viewModel.pendingProposals.isEmpty)
        #expect(session.project.read("a.txt") == "one")

        session.viewModel.send("Are you there?")
        try await session.finish()
        #expect(session.lastReply == "Still here.")

        // Every call in the second request has exactly one result.
        let sent = ScriptedProvider.messages(inRequest: 1)
        let calls = sent.flatMap { $0["tool_calls"] as? [[String: Any]] ?? [] }.compactMap { $0["id"] as? String }
        let results = sent.compactMap { $0["tool_call_id"] as? String }
        #expect(calls.count == 2)
        #expect(calls.sorted() == results.sorted())
    }

    /// A server the agent starts keeps running while it carries on, and it reads the output.
    @Test func commandsCanKeepRunningInTheBackground() async throws {
        let session = try Session(script: [
            .tools([("run_terminal_command", ["command": "echo ready; while true; do sleep 1; done", "run_in_background": true])]),
            .tools([(BackgroundCommandTools.readToolName, ["id": "bg1"])]),
            .text("The server is running.")
        ])
        session.viewModel.send("Start the server")
        try await session.wait("the command") { session.viewModel.pendingProposals.count == 1 }

        guard case .command(let command)? = session.viewModel.pendingProposals.first else {
            Issue.record("Expected a command")
            return
        }

        #expect(command.runsInBackground)
        session.viewModel.approve(session.viewModel.pendingProposals[0])
        try await session.finish()

        let results = session.viewModel.messages.filter { $0.role == .tool }.map(\.content)
        #expect(results.count == 2)
        #expect(results.first?.hasPrefix("Started in the background as bg1.") == true)
        #expect(results.last?.hasPrefix("bg1 is still running") == true)

        // It keeps running after the turn, and its output reaches Background tasks.
        try await session.wait("its output") { session.viewModel.backgroundCommands.first?.outputTail.contains("ready") == true }
        #expect(session.viewModel.backgroundCommands.first?.isRunning == true)

        session.viewModel.stopBackgroundCommand("bg1")
        try await session.wait("it to stop") { session.viewModel.backgroundCommands.first?.isRunning == false }
        #expect(session.viewModel.backgroundCommands.first?.wasStopped == true)
    }

    @Test func stopEndsAnApprovedCommand() async throws {
        let session = try Session(script: [
            .tools([("run_terminal_command", ["command": "echo started; sleep 2; touch finished.txt"])])
        ])
        session.viewModel.send("Run it")
        try await session.wait("the command") { session.viewModel.pendingProposals.count == 1 }
        session.viewModel.approve(session.viewModel.pendingProposals[0])
        try await session.wait("the command to start") { session.viewModel.live.commandOutput.contains("started") }
        session.viewModel.cancel()

        #expect(session.viewModel.liveCommand == nil)
        try await Task.sleep(for: .seconds(3))
        #expect(!session.project.exists("finished.txt"))
        // It did run, and what it printed is kept.
        let result = try #require(session.viewModel.messages.last?.content)
        #expect(result.hasPrefix("Terminal command was stopped by the user") && result.contains("started"))
        #expect(session.viewModel.messages.count { $0.role == .tool } == 1)
        #expect(try session.reloadedMessages() == session.viewModel.messages)
        #expect(!session.viewModel.isGenerating)
    }

    @Test func commandsWaitForTheEditsBeforeThem() async throws {
        let session = try Session(["a.txt": "one"], script: [
            .tools([Self.replace("one", "two"), ("run_terminal_command", ["command": "cat a.txt"])]),
            .text("Done.")
        ])
        session.viewModel.send("Change and check")
        try await session.wait("both proposals") { session.viewModel.pendingProposals.count == 2 }

        let proposals = session.viewModel.pendingProposals
        session.viewModel.approve(proposals[0])
        session.viewModel.approve(proposals[1])
        try await session.finish()

        let output = session.viewModel.messages.last { $0.toolName == "run_terminal_command" }
        #expect(output?.content.contains("two") == true)
    }

    @Test func checkpointsRestoreFilesAndTheChat() async throws {
        let session = try Session(["a.txt": "one"], mode: .acceptEdits, script: [
            .text("Hello."),
            .tools([Self.replace("one", "two"), ("edit_file", ["path": "new.txt", "content": "new"])]),
            .tools([Self.replace("two", "three")]),
            .text("Done.")
        ])
        session.viewModel.send("Hi")
        try await session.finish()
        session.viewModel.send("Change things")
        try await session.finish()
        #expect(session.project.read("a.txt") == "three")
        #expect(session.project.exists("new.txt"))

        let message = try #require(session.viewModel.messages.last { $0.role == .user })
        #expect(session.viewModel.hasFileEdits(after: message.id))
        let preview = try #require(session.viewModel.checkpointPreview(for: message.id))
        #expect(preview.restorable.count == 2)
        #expect(preview.conflicts.isEmpty)
        #expect(session.project.read("a.txt") == "three", "A preview must not change anything")

        let removed = session.viewModel.restoreCheckpoint(preview)
        #expect(removed?.content == "Change things", "\(session.viewModel.notice ?? "")")
        #expect(session.project.read("a.txt") == "one")
        #expect(!session.project.exists("new.txt"))
        #expect(session.viewModel.messages.map(\.content) == ["Hi", "Hello."])
        #expect(try session.reloadedMessages().map(\.content) == ["Hi", "Hello."])
    }

    @Test func checkpointsKeepTheUsersOwnChanges() async throws {
        let session = try Session(["a.txt": "one"], mode: .acceptEdits, script: [
            .tools([Self.replace("one", "two")]), .text("Done.")
        ])
        session.viewModel.send("Change it")
        try await session.finish()
        session.project.write("a.txt", "two, plus my work")

        let preview = try #require(session.viewModel.checkpointPreview(for: session.viewModel.messages[0].id))
        #expect(preview.conflicts.count == 1)
        _ = session.viewModel.restoreCheckpoint(preview)
        #expect(session.project.read("a.txt") == "two, plus my work")
        #expect(session.viewModel.notice?.contains("a.txt") == true)
    }

    @Test func undoRefusesToDiscardNewerEdits() async throws {
        let session = try Session(["a.txt": "one"], mode: .acceptEdits, script: [
            .tools([Self.replace("one", "two")]), .tools([Self.replace("two", "three")]), .text("Done.")
        ])
        session.viewModel.send("Change it twice")
        try await session.finish()

        let edits = session.viewModel.messages.filter { $0.diffProposedContent != nil }
        #expect(edits.count == 2)
        #expect(!session.viewModel.undoEdit(edits[0]))
        #expect(session.project.read("a.txt") == "three")
        #expect(session.viewModel.undoEdit(edits[1]))
        #expect(session.viewModel.undoEdit(edits[0]))
        #expect(session.project.read("a.txt") == "one")
    }

    // MARK: Deleting and moving files

    private static let deleteAndMove: [(name: String, arguments: [String: Any])] = [
        ("delete_file", ["path": "a.txt"]),
        ("move_file", ["from": "b.txt", "to": "dir/c.txt"])
    ]

    @Test func deletesAndMovesWaitForApprovalLikeEdits() async throws {
        let session = try Session(["a.txt": "one", "b.txt": "two"], script: [
            .tools(Self.deleteAndMove), .text("Done.")
        ])
        session.viewModel.send("Tidy up")
        try await session.wait("both proposals") { session.viewModel.pendingProposals.count == 2 }

        let proposals = session.viewModel.pendingProposals
        #expect(proposals.allSatisfy { $0.isEdit })
        #expect(session.project.exists("a.txt") && session.project.exists("b.txt"), "Nothing happens before a decision")

        session.viewModel.reject(proposals[0])
        session.viewModel.approve(proposals[1])
        try await session.finish()

        #expect(session.project.read("a.txt") == "one")
        #expect(!session.project.exists("b.txt"))
        #expect(session.project.read("dir/c.txt") == "two")

        let results = session.viewModel.messages.filter { $0.role == .tool }
        #expect(results.first?.content.hasPrefix(ToolOutcome.rejectedPrefix) == true)
        #expect(results.last?.content == "File moved.")
        #expect(session.lastReply == "Done.")
        expectValid(session.viewModel.messages)
    }

    @Test func checkpointsPutBackDeletedAndMovedFiles() async throws {
        let session = try Session(["a.txt": "one", "b.txt": "two"], mode: .acceptEdits, script: [
            .tools(Self.deleteAndMove),
            .tools([("str_replace", ["path": "dir/c.txt", "old_str": "two", "new_str": "three"])]),
            .text("Done.")
        ])
        session.viewModel.send("Tidy up")
        try await session.finish()
        #expect(!session.project.exists("a.txt") && !session.project.exists("b.txt"))
        #expect(session.project.read("dir/c.txt") == "three")

        // Where the file came from is saved with the chat, so this still works after a restart.
        let saved = try session.reloadedMessages()
        #expect(saved.contains { $0.diffMovedFromPath == session.project.path("b.txt") })
        #expect(saved.contains { $0.toolName == "delete_file" && $0.diffOriginalContent == "one" && $0.diffProposedContent == nil })

        let message = session.viewModel.messages[0]
        #expect(session.viewModel.hasFileEdits(after: message.id))
        let preview = try #require(session.viewModel.checkpointPreview(for: message.id))
        #expect(preview.restorable.map(\.path) == [session.project.path("a.txt"), session.project.path("b.txt")])
        #expect(preview.conflicts.isEmpty)
        #expect(!session.project.exists("a.txt"), "A preview must not change anything")

        #expect(session.viewModel.restoreCheckpoint(preview)?.content == "Tidy up", "\(session.viewModel.notice ?? "")")
        #expect(session.project.read("a.txt") == "one")
        #expect(session.project.read("b.txt") == "two")
        #expect(!session.project.exists("dir/c.txt"))
        #expect(session.viewModel.messages.isEmpty)
    }

    @Test func whatChangedAfterADeleteOrMoveIsLeftAlone() async throws {
        let session = try Session(["a.txt": "one", "b.txt": "two"], mode: .acceptEdits, script: [
            .tools(Self.deleteAndMove), .text("Done.")
        ])
        session.viewModel.send("Tidy up")
        try await session.finish()

        // The user put a new file where the deleted one was, and worked on the moved one.
        session.project.write("a.txt", "my new file")
        session.project.write("dir/c.txt", "two, plus my work")

        let changes = session.viewModel.messages.filter { $0.diffPath != nil }
        #expect(changes.count == 2)
        #expect(!session.viewModel.undoEdit(changes[0]))
        #expect(!session.viewModel.undoEdit(changes[1]))

        let preview = try #require(session.viewModel.checkpointPreview(for: session.viewModel.messages[0].id))
        #expect(preview.restorable.isEmpty)
        #expect(preview.conflicts.count == 2)
        _ = session.viewModel.restoreCheckpoint(preview)

        #expect(session.project.read("a.txt") == "my new file")
        #expect(session.project.read("dir/c.txt") == "two, plus my work")
        #expect(!session.project.exists("b.txt"))
        // Named as they are now: the moved file is c.txt, wherever it used to be.
        #expect(session.viewModel.notice?.contains("a.txt, c.txt") == true)
    }

    @Test func undoPutsBackADeletedFileAndAMovedOne() async throws {
        let session = try Session(["a.txt": "one", "b.txt": "two"], mode: .acceptEdits, script: [
            .tools(Self.deleteAndMove), .text("Done.")
        ])
        session.viewModel.send("Tidy up")
        try await session.finish()

        let changes = session.viewModel.messages.filter { $0.diffPath != nil }
        #expect(changes.map(\.toolName) == ["delete_file", "move_file"])

        #expect(session.viewModel.undoEdit(changes[1]), "\(session.viewModel.notice ?? "")")
        #expect(session.project.read("b.txt") == "two")
        #expect(!session.project.exists("dir/c.txt"))

        #expect(session.viewModel.undoEdit(changes[0]), "\(session.viewModel.notice ?? "")")
        #expect(session.project.read("a.txt") == "one")

        // Both steps now say they were undone, and a checkpoint has nothing left to do.
        let results = session.viewModel.messages.filter { $0.role == .tool }
        #expect(results.allSatisfy { ToolActivityStatus(message: $0) == .undone })
        #expect(!session.viewModel.hasFileEdits(after: session.viewModel.messages[0].id))
    }

    private static func toolNames(inRequest index: Int) -> [String] {
        let requests = ScriptedProvider.requests
        let tools = requests.indices.contains(index) ? requests[index]["tools"] as? [[String: Any]] ?? [] : []
        return tools.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
    }

    @Test func helperAgentsWorkAtTheSameTimeAndReportBack() async throws {
        let session = try Session(["a.txt": "LEAK"], mode: .ask, script: [
            .tools([("run_agents", ["agents": [
                ["title": "Memory", "task": "Look for leaks in a.txt"],
                ["title": "CPU", "task": "Look for CPU use in a.txt"]
            ]])]),
            // Both helpers get the same reply, since they ask in either order.
            .text("Found a leak in a.txt"),
            .text("Found a leak in a.txt"),
            .text("Both found a leak in a.txt.")
        ])
        session.viewModel.send("Audit the project")
        try await session.finish()

        #expect(session.lastReply == "Both found a leak in a.txt.")
        #expect(session.viewModel.turnError == nil)
        #expect(ScriptedProvider.requests.count == 4)
        #expect(Self.toolNames(inRequest: 0).contains("run_agents"))

        // Each helper starts fresh, can only read, and can't start helpers of its own.
        for index in [1, 2] {
            let messages = ScriptedProvider.messages(inRequest: index)
            #expect((messages.first?["content"] as? String)?.contains("You are a helper agent") == true)
            #expect(messages.count == 2)
            let tools = Self.toolNames(inRequest: index)
            #expect(tools.contains("read_file") && !tools.contains("str_replace") && !tools.contains("run_agents"))
        }

        // The agent got both reports, and the Tasks panel lists both helpers.
        let result = ScriptedProvider.messages(inRequest: 3).last?["content"] as? String ?? ""
        #expect(result.contains("## Agent 1: Memory — done"))
        #expect(result.contains("## Agent 2: CPU — done"))
        #expect(result.contains("Found a leak in a.txt"))
        #expect(session.viewModel.subAgents.isEmpty)

        let helpers = ChatTasks.finishedTasks(in: session.viewModel.messages)
        #expect(helpers.map(\.title) == ["Memory", "CPU"])
        #expect(helpers.allSatisfy { $0.kind == .agent && $0.status == .succeeded })
        #expect(session.viewModel.messages.contains { $0.toolCalls?.first.map { ToolCallSummary(call: $0).title } == "Ran 2 helper agents" })
    }

    @Test func helperAgentsTryAgainWhenTheConnectionDrops() async throws {
        let session = try Session(["a.txt": "LEAK"], mode: .ask, script: [
            .tools([("run_agents", ["agents": [["title": "Memory", "task": "Look for leaks"]]])]),
            .dropConnection([]),
            .text("Found a leak in a.txt"),
            .text("Done.")
        ])
        session.viewModel.send("Audit")
        try await session.finish()

        #expect(session.lastReply == "Done.")
        let result = ScriptedProvider.messages(inRequest: 3).last?["content"] as? String ?? ""
        #expect(result.contains("## Agent 1: Memory — done"))
    }

    /// A server error that may pass doesn't end the turn: it's tried again, and the reply
    /// arrives as if nothing had happened.
    @Test func aFailingServerIsTriedAgainNotGivenUpOn() async throws {
        let session = try Session(script: [
            .error(500, "Internal server error"),
            .error(500, "Internal server error"),
            .text("Hello")
        ])
        session.viewModel.send("Hi")
        try await session.wait("the reply after the server recovered", seconds: 30) { !session.viewModel.isGenerating }

        #expect(session.viewModel.turnError == nil)
        #expect(session.lastReply == "Hello")
        #expect(session.viewModel.notice == nil, "The notice about trying again goes once the reply arrives")
    }

    /// A wrong key won't fix itself, so it's reported at once.
    @Test func aRefusedKeyIsReportedAtOnce() async throws {
        // The connection here has no key, so a 401 says that's what is missing.
        for (status, error) in [(403, "Invalid API key"), (401, "Scripted has no API key")] {
            let session = try Session(script: [.error(status, "Invalid API key"), .text("unused")])
            session.viewModel.send("Hi")
            try await session.finish()

            #expect(session.viewModel.turnError?.hasPrefix(error) == true)
            #expect(ScriptedProvider.requests.count == 1)
        }
    }

    /// A helper that's stopped keeps what it read. Run again with the same title, it carries
    /// on from there instead of reading everything again.
    @Test func aStoppedHelperCarriesOnFromWhereItStopped() async throws {
        let agents: [String: Any] = ["agents": [["title": "Reader", "task": "Look for leaks in a.txt"]]]
        let session = try Session(["a.txt": "LEAK-MARKER"], mode: .ask, script: [
            .tools([("run_agents", agents)]),
            // The helper reads the file, then is still thinking when the user stops it.
            .tools([("read_file", ["path": "a.txt"])]),
            .hang,
            // After "continue": the agent runs the helper again, and it reports.
            .tools([("run_agents", agents)]),
            .text("Found a leak in a.txt"),
            .text("Done.")
        ])
        session.viewModel.send("Audit")
        try await session.wait("the helper's second step") { ScriptedProvider.requests.count == 3 }
        session.viewModel.cancel()

        // What the chat keeps says the helper can carry on, not just "cancelled".
        try await session.wait("the helper's work to be kept") {
            session.viewModel.messages.contains { $0.role == .tool && $0.content.contains("exactly the same title") }
        }

        session.viewModel.send("continue")
        try await session.finish()

        #expect(session.lastReply == "Done.")
        #expect(ScriptedProvider.requests.count == 6, "The helper didn't read the file again")

        // The helper's next request has what it read before it was stopped.
        let resumed = ScriptedProvider.messages(inRequest: 4)
        #expect(resumed.contains { ($0["role"] as? String) == "tool" && (($0["content"] as? String)?.contains("LEAK-MARKER") ?? false) })
        #expect((resumed.first { ($0["role"] as? String) == "user" }?["content"] as? String) == "Look for leaks in a.txt")

        let result = ScriptedProvider.messages(inRequest: 5).last?["content"] as? String ?? ""
        #expect(result.contains("## Agent 1: Reader — done"))
    }

    /// A chat only uses its own connection. The scripted model's can't draw, so the chat doesn't
    /// draw, even if another connection could; it searches without a key, and is told it can't
    /// draw.
    @Test func eachChatUsesOnlyItsOwnConnection() async throws {
        NetworkWatcher.shared.force(online: true)
        defer { NetworkWatcher.shared.force(online: nil) }

        let session = try Session(script: [.text("I can't draw here, but here's a description.")])
        session.viewModel.send("Draw a bowl of oatmeal")
        try await session.finish()

        let system = ScriptedProvider.messages(inRequest: 0).first?["content"] as? String ?? ""
        #expect(system.contains("You can't create photos or other pictures in this chat"))
        #expect(system.contains("as SVG"))
        let tools = Self.toolNames(inRequest: 0)
        #expect(!tools.contains(ImageGeneration.toolName))
        #expect(tools.contains(WebAccess.searchToolName) && tools.contains(WebAccess.fetchToolName))
    }

    /// Sleep drops every connection, and a long task can outlast the Mac's idle time.
    @Test func keepsTheMacAwakeWhileWorking() async throws {
        let session = try Session(script: [.hang])
        #expect(!session.viewModel.isKeepingMacAwake)

        session.viewModel.send("Think for a long time")
        try await session.wait("the reply to start") { session.viewModel.isGenerating }
        #expect(session.viewModel.isKeepingMacAwake)

        session.viewModel.cancel()
        #expect(!session.viewModel.isKeepingMacAwake)
    }

    @Test func helperAgentsCanOnlyRead() async throws {
        let session = try Session(["a.txt": "LEAK"], mode: .auto, script: [
            .tools([("run_agents", ["agents": [["title": "Reader", "task": "Read a.txt and fix it"]]])]),
            .tools([Self.replace("LEAK", "FIXED"), ("read_file", ["path": "a.txt"])]),
            .text("a.txt says LEAK. I couldn't change it."),
            .text("Done.")
        ])
        session.viewModel.send("Check a.txt")
        try await session.finish()

        #expect(session.project.read("a.txt") == "LEAK")
        #expect(session.lastReply == "Done.")

        let results = ScriptedProvider.messages(inRequest: 2).compactMap { $0["content"] as? String }.joined()
        #expect(results.contains("read-only"))
        #expect(results.contains("LEAK"))
    }

    /// A reply that says what it'll do next but calls no tool used to end the turn there,
    /// with the job half done.
    @Test func keepsGoingAfterAReplyThatStopsShort() async throws {
        let session = try Session(["a.txt": "SECRET"], mode: .ask, script: [
            .text("The file is big. Let me read it:"),
            .tools([("read_file", ["path": "a.txt"])]),
            .text("It says SECRET.")
        ])
        session.viewModel.send("What's in a.txt?")
        try await session.finish()

        #expect(session.lastReply == "It says SECRET.")
        #expect(session.viewModel.turnError == nil)
        #expect(ScriptedProvider.requests.count == 3)

        // The agent was told why it's asked again. The chat doesn't show that.
        let nudge = ScriptedProvider.messages(inRequest: 1).last?["content"] as? String
        #expect(nudge?.contains("didn’t call a tool") == true)
        #expect(!session.viewModel.messages.contains { $0.content.contains("didn’t call a tool") })
        #expect(session.viewModel.messages.contains { $0.content == "The file is big. Let me read it:" })
    }

    @Test func stopsAskingAModelThatKeepsStoppingShort() async throws {
        let session = try Session(["a.txt": "one"], mode: .ask, script: Array(
            repeating: .text("Let me check the file:"),
            count: UnfinishedReply.maximumNudges + 1
        ))
        session.viewModel.send("Check a.txt")
        try await session.finish()

        #expect(ScriptedProvider.requests.count == UnfinishedReply.maximumNudges + 1)
        #expect(session.viewModel.turnError == nil)
    }

    /// A chat that nearly fills the context window is summarized before the next reply,
    /// instead of losing its oldest messages.
    @Test func fullChatsAreSummarizedBeforeTheNextReply() async throws {
        let session = try Session(script: [
            .text("First answer"),
            .text("SUMMARY OF EARLIER"),
            .text("Second answer")
        ])
        var small = session.config.asLLMModel
        small.contextLength = 4_096
        session.viewModel.selectedModel = small

        session.viewModel.send("Remember this: " + String(repeating: "filler ", count: 1_500))
        try await session.finish()
        #expect(!session.viewModel.messages.contains(where: ConversationHistory.isSummary))

        session.viewModel.send("Next question")
        try await session.finish()

        let messages = session.viewModel.messages
        #expect(messages.map(\.role) == [.user, .assistant, .system, .user, .assistant])
        #expect(ConversationHistory.isSummary(messages[2]))
        #expect(messages[2].content == "SUMMARY OF EARLIER")
        #expect(messages[3].content == "Next question")
        #expect(session.lastReply == "Second answer")
        #expect(session.viewModel.turnError == nil)

        // The reply was asked for with the summary, not the long message.
        let reply = ScriptedProvider.messages(inRequest: 2).compactMap { $0["content"] as? String }.joined()
        #expect(reply.contains("SUMMARY OF EARLIER"))
        #expect(!reply.contains("filler filler"))

        // It stays in place after a relaunch.
        #expect(try session.reloadedMessages() == messages)
    }

    @Test func queuedMessagesAreSentInOrder() async throws {
        let session = try Session(script: [.text("First."), .text("Second."), .text("Third.")])
        session.viewModel.send("1")
        session.viewModel.send("2")
        session.viewModel.send("3")
        #expect(session.viewModel.queuedPrompts.map(\.text) == ["2", "3"])

        try await session.wait("every reply") { session.lastReply == "Third." && !session.viewModel.isGenerating }
        #expect(session.viewModel.queuedPrompts.isEmpty)
        #expect(session.viewModel.messages.map(\.content) == ["1", "First.", "2", "Second.", "3", "Third."])
    }

    @Test func stoppingKeepsTheQueue() async throws {
        let session = try Session(script: [.hang, .text("Second.")])
        session.viewModel.send("1")
        session.viewModel.send("2")
        try await session.wait("the request") { ScriptedProvider.requests.count == 1 }
        // Sent while the agent works, it's set to join the work.
        #expect(session.viewModel.queuedPrompts.map(\.sendsAtNextStep) == [true])
        session.viewModel.cancel()
        try await Task.sleep(for: .milliseconds(200))

        #expect(!session.viewModel.isGenerating)
        #expect(session.viewModel.turnError == nil, "Stopping isn't an error")
        #expect(session.viewModel.queuedPrompts.map(\.text) == ["2"])
        // With the agent stopped, it waits as usual, and won't join some later turn.
        #expect(session.viewModel.queuedPrompts.map(\.sendsAtNextStep) == [false])
        #expect(session.viewModel.messages.map(\.content) == ["1"], "The empty reply should be removed")

        session.viewModel.sendQueuedPromptNow(session.viewModel.queuedPrompts[0])
        try await session.finish()
        #expect(session.lastReply == "Second.")
    }

    /// A message sent while the agent works doesn't stop it, or wait for it to finish: it joins
    /// the work at the agent's next step, and the agent reads it, told
    /// when it arrived, before carrying on.
    @Test func aMessageSentWhileWorkingJoinsTheNextStep() async throws {
        let session = try Session(["a.txt": "one"], script: [
            .tools([("read_file", ["path": "a.txt"])]),
            .text("Read it, and checked b too.")
        ])
        session.viewModel.send("Read a.txt")
        session.viewModel.send("Also check b")

        // It's still working, with the message waiting for the next step.
        #expect(session.viewModel.isGenerating)
        #expect(session.viewModel.queuedPrompts.map(\.text) == ["Also check b"])
        #expect(session.viewModel.queuedPrompts.map(\.sendsAtNextStep) == [true])

        try await session.wait("the reply") { session.lastReply == "Read it, and checked b too." && !session.viewModel.isGenerating }

        // The second request has the tool's result, then the message, and nothing was stopped.
        let second = ScriptedProvider.messages(inRequest: 1)
        let roles = second.compactMap { $0["role"] as? String }
        #expect(Array(roles.suffix(2)) == ["tool", "user"])
        let joined = try #require(second.last?["content"] as? String)
        #expect(joined.contains("Also check b"))
        #expect(joined.contains("while you were working"), "The agent should know when it arrived")
        #expect(session.viewModel.turnError == nil)

        // The chat shows it as written, where it joined: after the step and before the answer.
        let messages = session.viewModel.messages
        let index = try #require(messages.firstIndex { $0.content == "Also check b" })
        #expect(messages[..<index].contains { $0.role == .tool })
        #expect(messages[(index + 1)...].map(\.content).filter { !$0.isEmpty } == ["Read it, and checked b too."])
        #expect(session.viewModel.queuedPrompts.isEmpty)
        #expect(ScriptedProvider.requests.count == 2)
    }

    /// Send now doesn't wait for a long think to end: the reply is cut short, and the step
    /// starts again with the message, which the agent is told cut it short.
    @Test func sendNowCutsAThinkingReplyShort() async throws {
        let session = try Session(mode: .ask, script: [.hang, .text("Drew three kinds.")])
        session.viewModel.send("Draw a man eating steak")
        session.viewModel.send("Make 3 different types")
        try await session.wait("the request") { ScriptedProvider.requests.count == 1 }
        try await session.wait("the reply to start") { session.viewModel.canInterruptReply }

        session.viewModel.sendQueuedPromptNow(session.viewModel.queuedPrompts[0])
        try await session.wait("the reply") { session.lastReply == "Drew three kinds." && !session.viewModel.isGenerating }

        #expect(session.viewModel.turnError == nil)
        #expect(session.viewModel.queuedPrompts.isEmpty)
        // The reply that was only thinking is gone; the message comes before the new one.
        #expect(session.viewModel.messages.map(\.content) == ["Draw a man eating steak", "Make 3 different types", "Drew three kinds."])

        let second = ScriptedProvider.messages(inRequest: 1)
        let joined = try #require(second.last?["content"] as? String)
        #expect(second.last?["role"] as? String == "user")
        #expect(joined.contains("Make 3 different types"))
        #expect(joined.contains("cut your last reply short"))
        #expect(ScriptedProvider.requests.count == 2)
    }

    /// What the reply had written before it was cut short stays, and the model is sent it.
    @Test func sendNowKeepsWhatTheReplyHadWritten() async throws {
        let session = try Session(mode: .ask, script: [
            // A whole line: models that write tools as text have a line's end held back.
            .hangAfter([ScriptedProvider.delta(["content": "I'll draw one steak dinner.\n"])]),
            .text("Three kinds, then.")
        ])
        session.viewModel.send("Draw a steak dinner")
        session.viewModel.send("Make 3 different types")
        try await session.wait("the partial reply") { session.lastReply?.hasPrefix("I'll draw one steak dinner.") == true }

        session.viewModel.sendQueuedPromptNow(session.viewModel.queuedPrompts[0])
        try await session.wait("the reply") { session.lastReply == "Three kinds, then." && !session.viewModel.isGenerating }

        #expect(session.viewModel.turnError == nil)
        #expect(session.viewModel.messages.map { $0.content.trimmingCharacters(in: .whitespacesAndNewlines) } == [
            "Draw a steak dinner", "I'll draw one steak dinner.", "Make 3 different types", "Three kinds, then."
        ])

        let second = ScriptedProvider.messages(inRequest: 1)
        #expect(Array(second.compactMap { $0["role"] as? String }.suffix(2)) == ["assistant", "user"])
        #expect((second.dropLast().last?["content"] as? String) == "I'll draw one steak dinner.")
        #expect(!session.viewModel.canInterruptReply)
    }

    /// Return while the reply is only thinking starts it again with both messages, so the
    /// answer takes the second into account: one ant-and-lion joke, not a joke and then another.
    @Test func returnWhileTheReplyIsThinkingStartsItAgain() async throws {
        let session = try Session(mode: .ask, script: [.hang, .text("An ant and a lion walk into a bar.")])
        session.viewModel.send("Tell me a joke in 10 lines")
        // Once the request has arrived too. Before that, the second would get the first's reply.
        try await session.wait("the reply to start") { session.viewModel.isReplyStillThinking && ScriptedProvider.requests.count == 1 }

        session.viewModel.send("It should be about an ant and a lion")
        try await session.wait("the reply") { session.lastReply == "An ant and a lion walk into a bar." && !session.viewModel.isGenerating }

        #expect(session.viewModel.turnError == nil)
        #expect(session.viewModel.queuedPrompts.isEmpty)
        #expect(session.viewModel.messages.map(\.content) == [
            "Tell me a joke in 10 lines", "It should be about an ant and a lion", "An ant and a lion walk into a bar."
        ])
        #expect(ScriptedProvider.requests.count == 2)

        let second = ScriptedProvider.messages(inRequest: 1)
        #expect(second.compactMap { $0["content"] as? String }.contains { $0.contains("Tell me a joke in 10 lines") })
        #expect((second.last?["content"] as? String)?.contains("about an ant and a lion") == true)
    }

    /// Once the reply has words on screen, Return waits as before: nothing the user is
    /// reading disappears.
    @Test func returnAfterTheReplyHasWordsWaits() async throws {
        let session = try Session(mode: .ask, script: [
            .hangAfter([ScriptedProvider.delta(["content": "Here's one about a guy at a job interview.\n"])])
        ])
        session.viewModel.send("Tell me a joke")
        try await session.wait("the partial reply") { session.lastReply?.hasPrefix("Here's one") == true }
        #expect(!session.viewModel.isReplyStillThinking)

        session.viewModel.send("About an ant and a lion")
        try await Task.sleep(for: .milliseconds(300))

        #expect(session.viewModel.queuedPrompts.map(\.text) == ["About an ant and a lion"])
        #expect(session.lastReply?.hasPrefix("Here's one") == true)
        #expect(ScriptedProvider.requests.count == 1)

        session.viewModel.cancel()
    }

    /// The agent makes a document, even in Ask mode: it shows in the chat, and the model is
    /// told it's there instead of being sent it.
    @Test func theAgentMakesADocument() async throws {
        let session = try Session(mode: .ask, script: [
            .tools([(DocumentTools.toolName, ["title": "Project Summary", "content": "## Overview\n\nA movie app.\n\n| A | B |\n| - | - |\n| 1 | 2 |"])]),
            .text("Here's the summary.")
        ])
        session.viewModel.send("Make a PDF summary of the project")
        try await session.finish()

        #expect(session.viewModel.turnError == nil)
        let result = try #require(session.viewModel.messages.first { $0.role == .tool })
        let document = try #require(result.attachments?.first)
        #expect(document.kind == .document)
        #expect(document.name == "Project Summary.pdf")
        #expect(PDFDocument(data: document.data)?.string?.contains("A movie app.") == true)
        #expect(result.content.hasPrefix("Created “Project Summary.pdf”"))
        #expect(session.lastReply == "Here's the summary.")

        // The second request has the result's text, not the file.
        let second = ScriptedProvider.messages(inRequest: 1)
        let tool = try #require(second.last { $0["role"] as? String == "tool" })
        #expect((tool["content"] as? String)?.hasPrefix("Created") == true)
        #expect(ScriptedProvider.requests.first.map { Self.offers(DocumentTools.toolName, in: $0) } == true)
    }

    /// A report asked for in the chat comes back in the reply: the file tool isn't offered.
    @Test func aReportStaysInTheChat() async throws {
        let session = try Session(mode: .ask, script: [.text("Here's the report.")])
        session.viewModel.send("Scan the whole codebase and give me a detailed report of memory leaks")
        try await session.finish()

        #expect(session.lastReply == "Here's the report.")
        #expect(ScriptedProvider.requests.first.map { Self.offers(DocumentTools.toolName, in: $0) } == false)
    }

    private static func offers(_ tool: String, in request: [String: Any]) -> Bool {
        (request["tools"] as? [[String: Any]] ?? []).contains { entry in
            (entry["function"] as? [String: Any])?["name"] as? String == tool
        }
    }

    /// If the agent finishes before its next step, the message is simply the next one sent.
    @Test func aMessageSentWhileWorkingGoesNextIfTheAgentFinishesFirst() async throws {
        let session = try Session(script: [.text("First."), .text("Second."), .text("Third.")])
        session.viewModel.send("1")
        session.viewModel.send("2")
        session.viewModel.send("3")
        #expect(session.viewModel.queuedPrompts.map(\.sendsAtNextStep) == [true, true])

        try await session.wait("every reply") { session.lastReply == "Third." && !session.viewModel.isGenerating }
        #expect(session.viewModel.messages.map(\.content) == ["1", "First.", "2", "Second.", "3", "Third."])
        #expect(session.viewModel.turnError == nil)
    }

    @Test func errorsStayOutOfTheChatAndCanBeRetried() async throws {
        let session = try Session(["a.txt": "one"], script: [
            .tools([("read_file", ["path": "a.txt"])]),
            .error(400, "The server broke"),
            .text("Recovered.")
        ])
        session.viewModel.send("Read it")
        // A message joins the work at the next step, so it's in the chat before the error. A
        // command can't join, so it waits for the agent to finish.
        session.viewModel.send("Next")
        session.viewModel.send("$ ls")
        try await session.finish()

        #expect(session.viewModel.turnError == "The server broke")
        #expect(!session.viewModel.messages.contains { $0.content.contains("server broke") })
        #expect(session.viewModel.messages.contains { $0.role == .user && $0.content == "Next" })
        #expect(session.viewModel.queuedPrompts.map(\.text) == ["$ ls"], "The queue should wait after an error")

        session.viewModel.removeQueuedPrompt(session.viewModel.queuedPrompts[0])
        session.viewModel.retry()
        try await session.finish()
        #expect(session.viewModel.turnError == nil)
        #expect(session.lastReply == "Recovered.")
        // The retry kept the work that had already been done.
        #expect(ScriptedProvider.messages(inRequest: 2).contains { $0["role"] as? String == "tool" })
    }

    /// "The network connection was lost" used to end the turn. Now the step is tried again,
    /// and what arrived before the drop is replaced.
    @Test func triesAgainWhenTheConnectionDrops() async throws {
        let session = try Session(["a.txt": "one"], mode: .ask, script: [
            .tools([("read_file", ["path": "a.txt"])]),
            .dropConnection([ScriptedProvider.delta(["content": "Half an ans"])]),
            .text("It says one.")
        ])
        session.viewModel.send("Read it")
        try await session.finish()

        #expect(session.viewModel.turnError == nil)
        #expect(session.lastReply == "It says one.")
        #expect(!session.viewModel.messages.contains { $0.content.contains("Half an ans") })
        #expect(session.viewModel.notice == nil)
        // The step after the tool was sent again with the same work.
        #expect(ScriptedProvider.requests.count == 3)
        #expect(ScriptedProvider.messages(inRequest: 2).contains { $0["role"] as? String == "tool" })
    }

    @Test func showsGeminisThinkingSeparately() async throws {
        let thought: [String: Any] = ["google": ["thought": true]]
        let session = try Session(script: [
            .events([
                ScriptedProvider.delta(["content": "**Counting**\n\nFirst idea.", "extra_content": thought]),
                ScriptedProvider.delta(["content": "**Checking**\n\nSecond idea.", "extra_content": thought]),
                ScriptedProvider.delta(["content": "43"])
            ])
        ])
        session.viewModel.send("How many?")
        try await session.finish()

        let reply = try #require(session.viewModel.messages.last)
        #expect(reply.content == "43")
        #expect(reply.reasoning == "**Counting**\n\nFirst idea.\n\n**Checking**\n\nSecond idea.")
    }

    @Test func errorsPartwayThroughAndEmptyRepliesAreReported() async throws {
        let session = try Session(script: [
            .events([ScriptedProvider.delta(["content": "Partial"]), #"{"error":{"message":"Overloaded"}}"#]),
            .events([])
        ])
        session.viewModel.send("Hi")
        try await session.finish()
        #expect(session.viewModel.turnError == "Overloaded")
        #expect(session.lastReply == "Partial")

        session.viewModel.retry()
        try await session.finish()
        #expect(session.viewModel.turnError?.contains("empty") == true)
        #expect(session.viewModel.messages.map(\.content) == ["Hi"])
    }

    @Test func adaptsToServersThatRejectTools() async throws {
        let call = "Reading.\n```tool_call\n{\"name\":\"read_file\",\"arguments\":{\"path\":\"a.txt\"}}\n```"
        let session = try Session(["a.txt": "CONTENT"], script: [
            .error(400, "Unknown parameter: stream_options"),
            .error(400, "this model does not support tools"),
            .text(call),
            .text("It says CONTENT.")
        ])
        session.viewModel.send("Read a.txt")
        try await session.finish()

        #expect(session.lastReply == "It says CONTENT.")
        #expect(session.viewModel.messages.contains { $0.content == "Reading." || $0.content == "Reading.\n" })
        let requests = ScriptedProvider.requests
        #expect(requests.count == 4, "The last request should already know what works")
        #expect(requests.last?["tools"] == nil && requests.last?["stream_options"] == nil)
    }

    @Test func showsThinkingSeparately() async throws {
        let session = try Session(script: [
            .events([
                ScriptedProvider.delta(["reasoning_content": "Let me "]),
                ScriptedProvider.delta(["reasoning": "think."]),
                ScriptedProvider.delta(["content": "42"]),
                #"{"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":7}}"#
            ]),
            .text("Again.")
        ])
        session.viewModel.send("Answer?")
        try await session.finish()

        let reply = try #require(session.viewModel.messages.last)
        #expect(reply.reasoning == "Let me think.")
        #expect(reply.content == "42")
        #expect(session.viewModel.generationStats[reply.id]?.outputTokens == 7)
        #expect(session.viewModel.generationStats[reply.id]?.isEstimated == false)
        #expect(try session.reloadedMessages().last?.reasoning == "Let me think.")

        session.viewModel.send("And again?")
        try await session.finish()
        #expect(!ScriptedProvider.json(ScriptedProvider.messages(inRequest: 1)).contains("Let me think"))
    }

    @Test func compactingShortensLaterRequestsButKeepsTheChat() async throws {
        let session = try Session(script: [.text("OLD ANSWER"), .text("## Goal\nSUMMARY"), .text("New answer.")])
        session.viewModel.send("OLD QUESTION")
        try await session.finish()
        session.viewModel.send("/compact")
        #expect(session.viewModel.isCompacting)
        try await session.finish()

        #expect(session.viewModel.messages.count == 3)
        #expect(session.viewModel.messages.last.map(ConversationHistory.isSummary) == true)

        session.viewModel.send("Next")
        try await session.finish()
        let sent = ScriptedProvider.json(ScriptedProvider.messages(inRequest: 2))
        #expect(sent.contains("SUMMARY") && !sent.contains("OLD ANSWER"))
        #expect(try session.reloadedMessages() == session.viewModel.messages)
    }

    @Test func commandsAndTodosWork() async throws {
        let session = try Session([".mayu/commands/hello.md": "Say hello to $ARGUMENTS."], script: [
            .tools([(AgentTodoList.toolName, ["todos": [["content": "Greet", "status": "in_progress"]]])]),
            .text("Hello, Sam.")
        ])
        try await session.wait("custom commands") { session.viewModel.slashCommands.contains { $0.name == "hello" } }

        session.viewModel.send("/hello Sam")
        try await session.finish()

        #expect(session.viewModel.messages.first?.content == "/hello Sam")
        #expect((ScriptedProvider.messages(inRequest: 0).last?["content"] as? String)?.contains("Say hello to Sam.") == true)
        #expect(session.viewModel.todos.map(\.content) == ["Greet"])

        session.viewModel.send("/clear")
        #expect(session.viewModel.isConfirmingClear)
        #expect(!session.viewModel.messages.isEmpty, "/clear must ask first")
        session.viewModel.clearMessages()
        #expect(session.viewModel.messages.isEmpty && session.viewModel.todos.isEmpty)
        #expect(try session.reloadedMessages().isEmpty)
    }

    /// The agent asks the user to decide, waits whatever the mode, and gets the answer back.
    @Test func theAgentCanAskTheUserAndWaitForTheAnswer() async throws {
        let session = try Session(mode: .auto, script: [
            .tools([(UserQuestions.toolName, [
                "question": "Which database should I use?",
                "options": [["label": "SQLite (Recommended)", "description": "Simple and local"], ["label": "Postgres"]]
            ])]),
            .text("Going with SQLite.")
        ])

        session.viewModel.send("Set up storage")
        try await session.wait("the question") { !session.viewModel.pendingProposals.isEmpty }

        guard case .question(let question)? = session.viewModel.pendingProposals.first else {
            Issue.record("Expected a question")
            return
        }

        #expect(question.question.text == "Which database should I use?")
        #expect(question.question.options.map(\.label) == ["SQLite (Recommended)", "Postgres"])
        #expect(session.viewModel.isGenerating, "The turn waits for the answer, even in Auto")

        session.viewModel.answer(session.viewModel.pendingProposals[0], choices: ["SQLite (Recommended)"], note: "keep it in the app folder")
        try await session.finish()

        let result = session.viewModel.messages.first { $0.role == .tool && $0.toolName == UserQuestions.toolName }?.content
        #expect(result == "The user chose: SQLite (Recommended)\nThey added: keep it in the app folder")
        #expect(session.lastReply == "Going with SQLite.")
        // The question is offered to the model as a tool.
        let tools = (ScriptedProvider.requests.first?["tools"] as? [[String: Any]] ?? []).compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
        #expect(tools.contains(UserQuestions.toolName))
    }

    @Test func skippingAQuestionLetsTheAgentCarryOn() async throws {
        let session = try Session(script: [
            .tools([(UserQuestions.toolName, ["question": "Tabs or spaces?", "options": ["Tabs", "Spaces"]])]),
            .text("Spaces, then.")
        ])

        session.viewModel.send("Format the file")
        try await session.wait("the question") { !session.viewModel.pendingProposals.isEmpty }
        session.viewModel.reject(session.viewModel.pendingProposals[0])
        try await session.finish()

        let result = session.viewModel.messages.first { $0.role == .tool && $0.toolName == UserQuestions.toolName }?.content
        #expect(result == UserQuestions.skippedText)
    }

    @Test func terminalCommandsCanBeFollowedByAQuestion() async throws {
        let session = try Session(["a.txt": "x"], script: [.text("One file.")])
        session.viewModel.send("$ ls")
        try await session.finish()
        #expect(session.viewModel.messages.last?.content.contains("a.txt") == true)

        // Before, strict APIs rejected this request.
        session.viewModel.send("How many files?")
        try await session.finish()
        let sent = ScriptedProvider.messages(inRequest: 0)
        #expect(sent.map { $0["role"] as? String } == ["system", "user"])
        #expect((sent.last?["content"] as? String)?.contains("a.txt") == true)
    }

    @Test func switchingChatsDoesNotMixThemUp() async throws {
        let session = try Session(["a.txt": "one"], script: [
            .tools([("run_terminal_command", ["command": "sleep 1; echo LATE"])])
        ])
        session.viewModel.send("Run it")
        session.viewModel.send("Queued in the first chat")
        try await session.wait("the command") { session.viewModel.pendingProposals.count == 1 }
        session.viewModel.approve(session.viewModel.pendingProposals[0])
        try await session.wait("the command to start") { session.viewModel.liveCommand != nil }

        let context = session.container.mainContext
        let firstChat = try #require(try context.fetch(FetchDescriptor<Item>()).first)
        let other = Item(timestamp: Date(), title: "Other")
        context.insert(other)
        try context.save()
        session.viewModel.configure(item: other, modelContext: context)
        #expect(session.viewModel.queuedPrompts.isEmpty)

        try await Task.sleep(for: .seconds(2))
        #expect(session.viewModel.messages.isEmpty, "The first chat's result appeared in the second")

        session.viewModel.configure(item: firstChat, modelContext: context)
        #expect(session.viewModel.queuedPrompts.map(\.text) == ["Queued in the first chat"])
        #expect(session.viewModel.messages.first?.content == "Run it")
        expectValid(ConversationHistory.prepared(from: session.viewModel.messages))
    }

    @Test func writesCommitMessages() async throws {
        let session = try Session(script: [.text("```\nAdd login\n```")])
        #expect(try await session.viewModel.generateCommitMessage(for: "+login") == "Add login")
        #expect(session.viewModel.messages.isEmpty)

        await #expect(throws: LLMEngineError.self) {
            try await session.viewModel.generateCommitMessage(for: "  ")
        }
    }

    // MARK: Thinking and reply limits

    private static let claudeInfo = """
    {"max_input_tokens":1000000,"max_tokens":128000,"capabilities":{
      "thinking":{"supported":true,"types":{"adaptive":{"supported":true}}},
      "effort":{"supported":true,"low":{"supported":true},"medium":{"supported":true},"high":{"supported":true},"max":{"supported":true}}}}
    """

    /// A Claude reply that thinks, says something, thinks again, then reads a file.
    private static func claudeToolReply(_ id: String) -> ScriptedProvider.Reply {
        func start(_ index: Int, _ block: [String: Any]) -> String {
            ScriptedProvider.json(["type": "content_block_start", "index": index, "content_block": block])
        }
        func delta(_ index: Int, _ delta: [String: Any]) -> String {
            ScriptedProvider.json(["type": "content_block_delta", "index": index, "delta": delta])
        }

        return .events([
            start(0, ["type": "thinking", "thinking": "", "signature": ""]),
            delta(0, ["type": "thinking_delta", "thinking": "Plan "]),
            delta(0, ["type": "thinking_delta", "thinking": id]),
            delta(0, ["type": "signature_delta", "signature": "sig-\(id)"]),
            start(1, ["type": "text", "text": ""]),
            delta(1, ["type": "text_delta", "text": "Reading."]),
            start(2, ["type": "redacted_thinking", "data": "hidden-\(id)"]),
            start(3, ["type": "tool_use", "id": "call-\(id)", "name": "read_file", "input": [String: Any]()]),
            delta(3, ["type": "input_json_delta", "partial_json": "{\"path\":"]),
            delta(3, ["type": "input_json_delta", "partial_json": "\"a.txt\"}"]),
            ScriptedProvider.json(["type": "message_stop"])
        ])
    }

    private static func claudeText(_ text: String) -> ScriptedProvider.Reply {
        .events([
            ScriptedProvider.json(["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]]),
            ScriptedProvider.json(["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": text]]),
            ScriptedProvider.json(["type": "message_stop"])
        ])
    }

    @Test func claudeGetsItsThinkingBackDuringATurnOnly() async throws {
        let session = try Session(
            ["a.txt": "CONTENT"], mode: .ask, format: .anthropicCompatible, modelInfo: Self.claudeInfo,
            script: [Self.claudeToolReply("one"), Self.claudeToolReply("two"), Self.claudeText("Done."), Self.claudeText("Hi.")]
        )
        session.viewModel.generationOptions.applyIntelligencePreset(.max)
        session.viewModel.send("Read a.txt twice")
        try await session.finish()
        #expect(session.lastReply == "Done.")
        #expect(session.viewModel.turnError == nil)

        let requests = ScriptedProvider.requests
        try #require(requests.count == 3)

        for request in requests {
            #expect((request["output_config"] as? [String: Any])?["effort"] as? String == "max")
            #expect((request["thinking"] as? [String: Any])?["type"] as? String == "adaptive")
            #expect(request["max_tokens"] as? Int == 128_000)
            #expect(request["temperature"] == nil)
            // If these changed partway through, Claude could reject its own thinking.
            #expect(request["system"] != nil)
            #expect(ScriptedProvider.json(request["system"] ?? "") == ScriptedProvider.json(requests[0]["system"] ?? ""))
            #expect(ScriptedProvider.json(request["tools"] ?? "") .count == ScriptedProvider.json(requests[0]["tools"] ?? "").count)
        }

        let replies = ScriptedProvider.messages(inRequest: 2).filter { $0["role"] as? String == "assistant" }
        try #require(replies.count == 2)

        for (reply, id) in zip(replies, ["one", "two"]) {
            let blocks = try #require(reply["content"] as? [[String: Any]])
            #expect(blocks.map { $0["type"] as? String } == ["thinking", "text", "redacted_thinking", "tool_use"])
            #expect(blocks[0]["thinking"] as? String == "Plan \(id)")
            #expect(blocks[0]["signature"] as? String == "sig-\(id)")
            #expect(blocks[2]["data"] as? String == "hidden-\(id)")
            #expect(blocks[3]["id"] as? String == "call-\(id)")
            #expect(blocks[3]["input"] as? [String: String] == ["path": "a.txt"])
        }

        // It isn't saved, or sent in later turns, when other parts of the request may change.
        #expect(try session.reloadedMessages() == session.viewModel.messages)
        #expect(session.viewModel.messages.allSatisfy { $0.providerReply == nil })
        session.viewModel.send("Thanks")
        try await session.finish()
        #expect(session.lastReply == "Hi.")
        let later = ScriptedProvider.json(ScriptedProvider.messages(inRequest: 3))
        #expect(!later.contains("sig-") && !later.contains("hidden-") && later.contains("call-one"))
    }

    @Test func recoversIfClaudeRejectsItsThinking() async throws {
        let session = try Session(
            ["a.txt": "CONTENT"], mode: .ask, format: .anthropicCompatible, modelInfo: Self.claudeInfo,
            script: [
                Self.claudeToolReply("one"),
                .error(400, "messages.1.content.0: Invalid `signature` in `thinking` block. The block is bound to a different conversation."),
                Self.claudeText("Done.")
            ]
        )
        session.viewModel.send("Read a.txt")
        try await session.finish()
        #expect(session.lastReply == "Done.")

        let retry = try #require(ScriptedProvider.requests.last)
        #expect(!ScriptedProvider.json(retry["messages"] ?? "").contains("sig-one"))
        #expect(retry["thinking"] != nil && retry["output_config"] != nil, "Only the old thinking should be left out")
    }

    // MARK: Prompt caching

    /// Where a request's cache breakpoints are in its conversation, as "message.block".
    private static func cacheMarks(_ request: [String: Any]) -> [String] {
        (request["messages"] as? [[String: Any]] ?? []).enumerated().flatMap { index, message in
            (message["content"] as? [[String: Any]] ?? []).enumerated()
                .filter { $0.element["cache_control"] as? [String: String] == ["type": "ephemeral"] }
                .map { "\(index).\($0.offset)" }
        }
    }

    @Test func claudeReadsEachStepFromTheCache() async throws {
        let usage: [String: Any] = [
            "input_tokens": 50, "cache_read_input_tokens": 4_000, "cache_creation_input_tokens": 300, "output_tokens": 1
        ]
        let session = try Session(
            ["a.txt": "CONTENT"], mode: .ask, format: .anthropicCompatible, modelInfo: Self.claudeInfo,
            script: [Self.claudeToolReply("one"), Self.claudeToolReply("two"), .events([
                ScriptedProvider.json(["type": "message_start", "message": ["usage": usage]]),
                ScriptedProvider.json(["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]]),
                ScriptedProvider.json(["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "Done."]]),
                ScriptedProvider.json(["type": "message_delta", "delta": ["stop_reason": "end_turn"], "usage": ["output_tokens": 12]]),
                ScriptedProvider.json(["type": "message_stop"])
            ])]
        )
        session.viewModel.send("Read a.txt twice")
        try await session.finish()
        #expect(session.lastReply == "Done." && session.viewModel.turnError == nil)

        let requests = ScriptedProvider.requests
        try #require(requests.count == 3)

        for request in requests {
            #expect(ScriptedProvider.json(request).components(separatedBy: "\"cache_control\"").count - 1 <= 4)
            #expect((request["tools"] as? [[String: Any]])?.last?["cache_control"] != nil)
            #expect((request["system"] as? [[String: Any]])?.last?["cache_control"] != nil)
        }

        // The first request ends at the user's message. Each later one ends at the results of
        // the step before, and marks where the last request ended, to read up to there.
        #expect(requests.map(Self.cacheMarks) == [["0.0"], ["0.0", "2.0"], ["2.0", "4.0"]])

        let reply = try #require(session.viewModel.messages.last { $0.role == .assistant })
        let stats = try #require(session.viewModel.generationStats[reply.id])
        #expect(stats.inputTokens == 4_350 && stats.outputTokens == 12)
        #expect(stats.cachedInputTokens == 4_000 && stats.cacheWriteTokens == 300)
        #expect(stats.details.contains("\(4_000.formatted()) of them read from the provider's cache"))
    }

    @Test func stopsCachingForAServerThatRejectsIt() async throws {
        let session = try Session(format: .anthropicCompatible, script: [
            .error(400, "system.0.cache_control: Extra inputs are not permitted"),
            Self.claudeText("One."),
            Self.claudeText("Two.")
        ])
        session.viewModel.send("Hello")
        try await session.finish()
        #expect(session.lastReply == "One." && session.viewModel.turnError == nil)

        // The next request to this connection doesn't have to fail first.
        session.viewModel.send("Again")
        try await session.finish()
        #expect(session.lastReply == "Two.")

        let requests = ScriptedProvider.requests.map { ScriptedProvider.json($0) }
        #expect(requests.map { $0.contains("cache_control") } == [true, false, false])
        #expect(ScriptedProvider.requests.dropFirst().allSatisfy { $0["system"] is String })
    }

    @Test func remembersAModelsReplyLimitAndThinkingLevels() async throws {
        let session = try Session(script: [
            .error(400, "max_tokens is too large: 100000. This model supports at most 16,384 completion tokens."),
            .error(400, "Unsupported value: 'max' is not supported with this model. Supported values are: 'low', 'medium', and 'high'. (reasoning_effort)"),
            .text("One."),
            .text("Two.")
        ])
        session.viewModel.generationOptions.applyIntelligencePreset(.max)
        session.viewModel.send("Hello")
        try await session.finish()
        #expect(session.lastReply == "One.")

        session.viewModel.send("Again")
        try await session.finish()
        #expect(session.lastReply == "Two.")

        let requests = ScriptedProvider.requests
        #expect(requests.map { $0["max_tokens"] as? Int }.dropFirst() == [16_384, 16_384, 16_384])
        #expect((requests.first?["max_tokens"] as? Int ?? 0) > 100_000)
        #expect(requests.map { $0["reasoning_effort"] as? String } == ["max", "max", "high", "high"])
    }

    @Test func commitMessagesLeaveRoomForThinking() async throws {
        let session = try Session(script: [.text("Add login")])
        session.viewModel.generationOptions.applyIntelligencePreset(.max)
        _ = try await session.viewModel.generateCommitMessage(for: "+login")

        let request = try #require(ScriptedProvider.requests.first)
        #expect(request["reasoning_effort"] as? String == "low")
        #expect(request["max_tokens"] as? Int == 8_192)
        #expect(session.viewModel.generationOptions.intelligence == .max)
    }

    // MARK: Responses API

    /// A reply that thinks, says something, thinks again, then reads a file.
    private static func responsesItems(_ id: String) -> [[String: Any]] {
        [
            ["type": "reasoning", "id": "rs-\(id)", "summary": [["type": "summary_text", "text": "Plan \(id)"]],
             "encrypted_content": "secret-\(id)"],
            ["type": "message", "id": "msg-\(id)", "role": "assistant", "status": "completed", "phase": "commentary",
             "content": [["type": "output_text", "text": "Reading.", "annotations": [String]()] as [String: Any]]],
            ["type": "reasoning", "id": "rs2-\(id)", "summary": [String](), "encrypted_content": "more-\(id)"],
            ["type": "function_call", "id": "fc-\(id)", "call_id": "call-\(id)", "name": "read_file",
             "arguments": "{\"path\":\"a.txt\"}", "status": "completed"]
        ]
    }

    private static func responsesEvents(_ events: [[String: Any]]) -> ScriptedProvider.Reply {
        .events(events.enumerated().map { index, event in
            ScriptedProvider.json(event.merging(["sequence_number": index]) { $1 })
        })
    }

    private static let responsesEnd: [String: Any] = [
        "type": "response.completed",
        "response": ["status": "completed", "error": NSNull(), "usage": ["input_tokens": 120, "output_tokens": 45]]
    ]

    private static func responsesToolReply(_ id: String) -> ScriptedProvider.Reply {
        let items = responsesItems(id)
        var started = items[3]
        started["arguments"] = ""

        func delta(_ type: String, _ output: Int, _ delta: String) -> [String: Any] {
            ["type": "response.\(type).delta", "output_index": output, "delta": delta]
        }
        func done(_ output: Int) -> [String: Any] {
            ["type": "response.output_item.done", "output_index": output, "item": items[output]]
        }

        return responsesEvents([
            ["type": "response.created", "response": ["status": "in_progress", "error": NSNull()]],
            delta("reasoning_summary_text", 0, "Plan "), delta("reasoning_summary_text", 0, id), done(0),
            delta("output_text", 1, "Reading."), done(1),
            done(2),
            ["type": "response.output_item.added", "output_index": 3, "item": started],
            delta("function_call_arguments", 3, "{\"path\":"), delta("function_call_arguments", 3, "\"a.txt\"}"), done(3),
            responsesEnd
        ])
    }

    private static func responsesText(_ text: String) -> ScriptedProvider.Reply {
        responsesEvents([["type": "response.output_text.delta", "output_index": 0, "delta": text], responsesEnd])
    }

    private static let toolsNeedResponses = ScriptedProvider.Reply.error(
        400, ResponsesErrors.toolsNeedResponses, parameter: "reasoning_effort"
    )

    private func input(_ request: [String: Any]) -> [[String: Any]] {
        request["input"] as? [[String: Any]] ?? []
    }

    @Test func switchesToTheResponsesAPIForAWholeTurn() async throws {
        let session = try Session(["a.txt": "CONTENT"], mode: .ask, script: [
            Self.toolsNeedResponses, Self.responsesToolReply("one"), Self.responsesToolReply("two"),
            Self.responsesText("Done."), Self.responsesText("Hi.")
        ])
        session.viewModel.generationOptions.applyIntelligencePreset(.max)
        session.viewModel.send("Read a.txt twice")
        try await session.finish()
        #expect(session.lastReply == "Done.")
        #expect(session.viewModel.turnError == nil)
        #expect(ScriptedProvider.endpoints == ["completions", "responses", "responses", "responses"])

        let requests = Array(ScriptedProvider.requests.dropFirst())
        try #require(requests.count == 3)

        for request in requests {
            #expect(request["store"] as? Bool == false)
            #expect(request["include"] as? [String] == ["reasoning.encrypted_content"])
            #expect(request["reasoning"] as? [String: String] == ["effort": "max", "summary": "auto"])
            #expect((request["max_output_tokens"] as? Int ?? 0) > 25_000)
            #expect(request["messages"] == nil && request["previous_response_id"] == nil)

            // Real tools, not ones described in the prompt.
            let tools = try #require(request["tools"] as? [[String: Any]])
            #expect(tools.contains { $0["name"] as? String == "read_file" && $0["strict"] as? Bool == false })
            #expect(!ScriptedProvider.json(input(request)).contains("# Calling tools"))

            // If these changed partway through, OpenAI could ignore the thinking.
            #expect((tools as NSArray).isEqual(to: requests[0]["tools"] as? [Any] ?? []))
            #expect((Array(input(request).prefix(2)) as NSArray).isEqual(to: input(requests[0])))
        }

        // Everything goes back exactly as it arrived, followed by its result.
        let returned = Array(input(requests[2]).dropFirst(2))
        try #require(returned.count == 10)

        for (start, id) in [(0, "one"), (5, "two")] {
            #expect((Array(returned[start..<start + 4]) as NSArray).isEqual(to: Self.responsesItems(id)))
            let result = returned[start + 4]
            #expect(result["type"] as? String == "function_call_output")
            #expect(result["call_id"] as? String == "call-\(id)")
            #expect((result["output"] as? String)?.contains("CONTENT") == true)
        }

        let replies = session.viewModel.messages.filter { $0.role == .assistant }
        #expect(replies.map(\.reasoning) == ["Plan one", "Plan two", nil])
        #expect(replies.map(\.content) == ["Reading.", "Reading.", "Done."])
        let stats = try #require(session.viewModel.generationStats[replies[0].id])
        #expect(stats.inputTokens == 120 && stats.outputTokens == 45 && !stats.isEstimated)

        // It isn't saved, or sent in later turns. The API that worked is remembered.
        #expect(try session.reloadedMessages() == session.viewModel.messages)
        #expect(session.viewModel.messages.allSatisfy { $0.providerReply == nil })
        session.viewModel.send("Thanks")
        try await session.finish()
        #expect(session.lastReply == "Hi.")
        #expect(ScriptedProvider.endpoints.last == "responses" && ScriptedProvider.endpoints.count == 5)

        let later = ScriptedProvider.json(input(try #require(ScriptedProvider.requests.last)))
        #expect(!later.contains("secret-") && !later.contains("more-") && !later.contains("rs-") && !later.contains("fc-"))
        #expect(later.contains("call-one") && later.contains("function_call_output"))
    }

    @Test func goesBackIfTheServerDoesNotOfferTheResponsesAPI() async throws {
        let session = try Session(["a.txt": "x"], mode: .ask, script: [
            Self.toolsNeedResponses, .error(404, "Not Found"), Self.toolsNeedResponses, Self.toolsNeedResponses,
            .text("Done."), .text("Hi.")
        ])
        session.viewModel.send("Hello")
        try await session.finish()
        #expect(session.lastReply == "Done.")
        #expect(ScriptedProvider.endpoints == ["completions", "responses", "completions", "completions", "completions"])

        // Prompted tools are the last resort.
        #expect(ScriptedProvider.requests.map { $0["tools"] != nil } == [true, true, true, true, false])
        #expect(ScriptedProvider.json(ScriptedProvider.messages(inRequest: 4)).contains("# Calling tools"))

        session.viewModel.send("Again")
        try await session.finish()
        #expect(session.lastReply == "Hi.")
        #expect(ScriptedProvider.endpoints.count == 6 && ScriptedProvider.endpoints.last == "completions")
    }

    @Test func responsesConnectionsRecoverFromRejectedThinking() async throws {
        let session = try Session(["a.txt": "CONTENT"], mode: .ask, format: .openAIResponses, script: [
            .error(400, ResponsesErrors.unsupportedEffort, parameter: "reasoning.effort"),
            Self.responsesToolReply("one"),
            .error(400, ResponsesErrors.unverifiedThinking),
            Self.responsesText("Done.")
        ])
        session.viewModel.generationOptions.applyIntelligencePreset(.max)
        session.viewModel.send("Read a.txt")
        try await session.finish()
        #expect(session.lastReply == "Done.")
        #expect(ScriptedProvider.endpoints == Array(repeating: "responses", count: 4))

        let requests = ScriptedProvider.requests
        #expect(requests.map { ($0["reasoning"] as? [String: String])?["effort"] } == ["max", "xhigh", "xhigh", "xhigh"])
        #expect(ScriptedProvider.json(input(requests[2])).contains("secret-one"))

        let retry = ScriptedProvider.json(input(requests[3]))
        #expect(!retry.contains("secret-one") && !retry.contains("fc-one"), "Only the old thinking should be left out")
        #expect(retry.contains("call-one") && retry.contains("CONTENT") && retry.contains("Reading."))
    }

    @Test func responsesErrorsPartwayThroughKeepTheText() async throws {
        let half: [String: Any] = ["type": "response.output_text.delta", "output_index": 0, "delta": "Half an answer"]
        let endings: [(event: [String: Any]?, error: String)] = [
            (["type": "error", "code": "ERR_SOMETHING", "message": "It broke", "param": NSNull()], "It broke"),
            (["type": "response.failed", "response": ["error": ["code": "invalid_prompt", "message": "It failed"]]], "It failed")
        ]

        for (event, error) in endings {
            let session = try Session(format: .openAIResponses, script: [
                Self.responsesEvents([half] + (event.map { [$0] } ?? []))
            ])
            session.viewModel.send("Hello")
            try await session.finish()
            #expect(session.viewModel.turnError == error)
            #expect(session.lastReply == "Half an answer")
        }
    }

    /// The server's own faults, and replies that just stop, used to end the turn here.
    @Test func responsesRepliesTheServerDropsAreAskedForAgain() async throws {
        let half: [String: Any] = ["type": "response.output_text.delta", "output_index": 0, "delta": "Half an answer"]
        let session = try Session(format: .openAIResponses, script: [
            Self.responsesEvents([half, ["type": "response.failed", "response": ["error": ["code": "server_error", "message": "It failed"]]]]),
            Self.responsesEvents([half]),
            Self.responsesText("A whole answer.")
        ])
        session.viewModel.send("Hello")
        try await session.finish()
        #expect(session.lastReply == "A whole answer." && session.viewModel.turnError == nil)
        #expect(ScriptedProvider.requests.count == 3)
    }

    @Test func aReplyTheFilterStoppedSaysSo() async throws {
        for (reason, error) in [("content_filter", "content filter"), ("refusal", "declined to answer")] {
            let session = try Session(script: [.events([
                ScriptedProvider.delta(["content": "Half"]),
                ScriptedProvider.json(["choices": [["delta": [:] as [String: Any], "finish_reason": reason]]]),
                // Counts come after the reason, and still arrive.
                ScriptedProvider.json(["choices": [], "usage": ["prompt_tokens": 7, "completion_tokens": 1]])
            ])])
            session.viewModel.send("Hello")
            try await session.finish()
            #expect(session.viewModel.turnError?.contains(error) == true)
            #expect(session.lastReply == "Half")
        }
    }

    @Test func anAnswerThatIsntAReplyPointsAtTheAddress() async throws {
        // How LM Studio answers an address with no /v1.
        let session = try Session(script: [.error(200, "Unexpected endpoint or method")])
        session.viewModel.send("Hello")
        try await session.finish()
        let error = try #require(session.viewModel.turnError)
        #expect(error.contains("Unexpected endpoint or method") && error.contains("base URL"))
    }

    @Test func aCommandThatCantRunChangesNothing() async throws {
        let session = try Session(script: [.text("Hi."), .text("Again.")])
        session.viewModel.send("Hello")
        try await session.finish()
        let before = session.viewModel.messages

        #expect(session.viewModel.refusal(of: "/terminal") != nil)
        #expect(session.viewModel.refusal(of: "/terminal ls") == nil && session.viewModel.refusal(of: "Hello") == nil)

        let settings = AppSettings(defaults: try #require(UserDefaults(suiteName: "refused-\(UUID().uuidString)")))
        settings.allowTerminalCommands = false
        session.viewModel.applyPermissions(from: settings)
        #expect(session.viewModel.refusal(of: "$ ls") != nil)
        #expect(!session.viewModel.updateUserMessageAndRegenerate(id: before[0].id, content: "$ ls"))
        #expect(session.viewModel.messages == before)
        #expect(session.viewModel.notice?.contains("turned off") == true)
    }

    /// The reply used to answer only the message the summary was made for.
    @Test func messagesSentWhileSummarizingAreAnsweredToo() async throws {
        let session = try Session(["a.txt": "SECRET"], script: [
            .text("First answer"), .text("SUMMARY OF EARLIER"), .text("Second answer")
        ])
        var small = session.config.asLLMModel
        small.contextLength = 4_096
        session.viewModel.selectedModel = small
        session.viewModel.send("Remember this: " + String(repeating: "filler ", count: 1_500))
        try await session.finish()

        session.viewModel.send("What does @a.txt say?")
        #expect(session.viewModel.isCompacting)
        session.viewModel.send("And be brief")
        try await session.wait("the reply") { !session.viewModel.isGenerating && session.viewModel.queuedPrompts.isEmpty }

        #expect(session.viewModel.messages.map(\.role) == [.user, .assistant, .system, .user, .user, .assistant])
        #expect(ScriptedProvider.requests.count == 3)
        let sent = ScriptedProvider.json(ScriptedProvider.messages(inRequest: 2))
        #expect(sent.contains("What does @a.txt say?") && sent.contains("And be brief") && sent.contains("SECRET"))
        #expect(try session.reloadedMessages() == session.viewModel.messages)
    }

    @Test func clearingForgetsHowFullTheChatWas() async throws {
        let session = try Session(script: [.text("Hi.")])
        session.viewModel.send("Hello")
        try await session.finish()
        #expect(session.viewModel.requestOverhead != nil)
        session.viewModel.clearMessages()
        #expect(session.viewModel.requestOverhead == nil && session.viewModel.backgroundCommands.isEmpty)
    }

    @Test func responsesRepliesThatReachTheLimitSaySo() async throws {
        let session = try Session(format: .openAIResponses, script: [Self.responsesEvents([
            ["type": "response.output_text.delta", "output_index": 0, "delta": "Half"],
            ["type": "response.incomplete", "response": ["incomplete_details": ["reason": "max_output_tokens"]]]
        ])])
        session.viewModel.send("Hello")
        try await session.finish()
        #expect(session.lastReply == "Half" && session.viewModel.turnError == nil)
        #expect(session.viewModel.notice?.contains("length limit") == true)
    }

    /// For servers that offer the Responses API with models that can't call tools.
    @Test func promptedToolsWorkWithTheResponsesAPI() async throws {
        let call = "```\(LocalToolProtocol.fenceTag)\n{\"name\": \"read_file\", \"arguments\": {\"path\": \"a.txt\"}}\n```"
        let session = try Session(["a.txt": "CONTENT"], mode: .ask, format: .openAIResponses, script: [
            .error(400, "This model does not support tools"),
            Self.responsesText("Reading.\n\n" + call), Self.responsesText("Done.")
        ])
        session.viewModel.send("Read a.txt")
        try await session.finish()
        #expect(session.lastReply == "Done." && session.viewModel.turnError == nil)
        #expect(session.viewModel.messages.contains { $0.role == .tool && $0.content.contains("CONTENT") })
        #expect(session.viewModel.messages.allSatisfy { !$0.content.contains("```") })
        #expect(ScriptedProvider.requests.map { $0["tools"] != nil } == [true, false, false])
    }

    // MARK: Chat and Code side by side

    @Test func sessionsDoNotCutOffEachOther() async throws {
        let first = try Session(script: [.hang, .text("From the second.")])
        let container = first.container
        let other = Item(timestamp: Date(), title: "Other")
        container.mainContext.insert(other)
        try container.mainContext.save()

        // Both use the same models in memory, as Chat and Code do.
        let firstSession = AgentSession().viewModel
        let secondSession = AgentSession().viewModel
        let item = try #require(try container.mainContext.fetch(FetchDescriptor<Item>()).first { $0.title != "Other" })

        for (session, chat) in [(firstSession, item), (secondSession, other)] {
            session.configure(item: chat, modelContext: container.mainContext)
            session.selectedModel = first.config.asLLMModel
        }

        firstSession.send("Wait")
        try await first.wait("the first request") { ScriptedProvider.requests.count == 1 }

        secondSession.send("Hello")
        try await first.wait("the second reply") { !secondSession.isGenerating }
        #expect(secondSession.messages.last?.content == "From the second.")
        #expect(firstSession.isGenerating, "The second reply cut off the first")

        // Nor does stopping one stop the other.
        ScriptedProvider.start([.hang])
        secondSession.send("Wait too")
        try await first.wait("the third request") { ScriptedProvider.requests.count == 1 }
        secondSession.cancel()
        try await Task.sleep(for: .milliseconds(300))
        #expect(firstSession.isGenerating, "Stopping the second stopped the first")
        #expect(firstSession.turnError == nil)

        firstSession.cancel()
        #expect(!firstSession.isGenerating)
    }

    /// Opening another chat, a blank page, or the other side of the sidebar while a reply is
    /// being written doesn't stop it. Only Stop does.
    @Test func aReplyKeepsGoingWhileOtherChatsAreOpen() async throws {
        let first = try Session(script: [.hang])
        let context = first.container.mainContext
        let busy = try #require(try context.fetch(FetchDescriptor<Item>()).first)
        let other = Item(timestamp: Date(), title: "Other", parentProjectPath: busy.parentProjectPath)
        context.insert(other)
        try context.save()

        let sessions = WindowSessions()
        defer { sessions.close() }
        let busySession = sessions.session(for: busy, in: .code)
        busySession.viewModel.configure(item: busy, modelContext: context)
        busySession.viewModel.selectedModel = first.config.asLLMModel
        busySession.viewModel.send("Wait")
        try await first.wait("the request") { ScriptedProvider.requests.count == 1 }

        let otherSession = sessions.session(for: other, in: .code)
        #expect(otherSession !== busySession)
        otherSession.viewModel.configure(item: other, modelContext: context)
        _ = sessions.session(for: nil, in: .code)
        _ = sessions.session(for: nil, in: .chat)
        // Long enough for idle sessions to be dropped.
        try await Task.sleep(for: .milliseconds(300))

        #expect(busySession.viewModel.isGenerating, "Opening another chat stopped the reply")
        #expect(busySession.viewModel.turnError == nil)
        #expect(sessions.status(for: .code).activity(for: busy) == .working)
        #expect(sessions.session(for: busy, in: .code) === busySession, "Coming back started over")

        busySession.viewModel.cancel()
        #expect(!busySession.viewModel.isGenerating)
        #expect(sessions.status(for: .code).busyChats.isEmpty)
    }

    /// Sending on a blank page makes a chat, and the page's session carries on as that chat's.
    @Test func aBlankPageSessionBecomesItsChats() throws {
        let container = try ModelContainer(
            for: Item.self, ChatMessageRecord.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let sessions = WindowSessions()
        defer { sessions.close() }
        let blank = sessions.session(for: nil, in: .chat)
        let chat = Item(timestamp: Date(), title: "New chat 1")
        container.mainContext.insert(chat)
        blank.viewModel.configure(item: chat, modelContext: container.mainContext)

        #expect(sessions.session(for: chat, in: .chat) === blank)
        #expect(sessions.session(for: nil, in: .chat) !== blank)
    }

    // MARK: The same chat in two windows

    /// What's sent in one window shows in the other, and joins the agent that's already
    /// working instead of starting a second one.
    @Test func aChatInTwoWindowsHasOneAgent() async throws {
        let first = try Session(script: [.hang, .hang])
        let context = first.container.mainContext
        let chat = try #require(try context.fetch(FetchDescriptor<Item>()).first)
        let (window, other) = (WindowSessions(), WindowSessions())
        defer { [window, other].forEach { $0.close() } }

        let session = window.session(for: chat, in: .code)
        session.viewModel.configure(item: chat, modelContext: context)
        session.viewModel.selectedModel = first.config.asLLMModel
        session.viewModel.send("Wait")
        try await first.wait("the request") { ScriptedProvider.requests.count == 1 }

        // As the other window does when the chat is opened in it.
        let otherSession = other.session(for: chat, in: .code)
        otherSession.viewModel.configure(item: chat, modelContext: context)
        #expect(otherSession === session, "The other window made a copy of the chat")
        #expect(otherSession.viewModel.isGenerating, "Opening it in another window hid or stopped the reply")
        #expect(other.status(for: .code).activity(for: chat) == .working)

        otherSession.viewModel.send("/plan")
        #expect(session.viewModel.queuedPrompts.map(\.text) == ["/plan"])
        #expect(ScriptedProvider.requests.count == 1, "A second agent started in the same chat")

        session.viewModel.cancel()
        #expect(!otherSession.viewModel.isGenerating)
    }

    /// Each window drops what it's done with, but never for the others.
    @Test func droppingAnIdleChatLeavesItInTheOtherWindow() async throws {
        let first = try Session(script: [])
        let context = first.container.mainContext
        let chat = try #require(try context.fetch(FetchDescriptor<Item>()).first)
        let (window, other) = (WindowSessions(), WindowSessions())
        defer { [window, other].forEach { $0.close() } }
        weak var session: AgentSession?

        do {
            let shared = window.session(for: chat, in: .code)
            #expect(other.session(for: chat, in: .code) === shared)
            session = shared
        }

        // Another chat is opened in the first window, long enough ago for idle ones to go.
        _ = window.session(for: nil, in: .code)
        try await Task.sleep(for: .milliseconds(300))
        #expect(session != nil, "One window dropped a chat the other still shows")
        #expect(other.session(for: chat, in: .code) === session)
        #expect(window.session(for: chat, in: .code) === session, "Coming back made a copy")

        // Once neither shows it, it goes.
        _ = window.session(for: nil, in: .code)
        _ = other.session(for: nil, in: .code)
        try await Task.sleep(for: .milliseconds(300))
        #expect(session == nil)
    }

    /// Closing one of two windows leaves the work going in the other, without asking. Closing
    /// the last one asks, then stops it.
    @Test func onlyClosingTheLastWindowStopsAChat() async throws {
        let first = try Session(script: [.hang, .hang])
        let context = first.container.mainContext
        let chat = try #require(try context.fetch(FetchDescriptor<Item>()).first)
        let alone = Item(timestamp: Date(), title: "Alone", parentProjectPath: chat.parentProjectPath)
        context.insert(alone)
        try context.save()

        let (window, other) = (WindowSessions(), WindowSessions())
        defer { [window, other].forEach { $0.close() } }
        let shared = window.session(for: chat, in: .code).viewModel
        _ = other.session(for: chat, in: .code)
        let single = window.session(for: alone, in: .code).viewModel

        for (viewModel, item) in [(shared, chat), (single, alone)] {
            viewModel.configure(item: item, modelContext: context)
            viewModel.selectedModel = first.config.asLLMModel
            viewModel.send("Wait")
        }

        shared.send("/plan")
        try await first.wait("both requests") { ScriptedProvider.requests.count == 2 }

        #expect(window.runningWork == RunningWork(busyChats: 1), "It should only count the chat nobody else has")
        #expect(other.runningWork == RunningWork())

        // Both are still around, as they are when every window is closed at once.
        window.close()
        #expect(!single.isGenerating, "Closing the only window with a chat left its agent working")
        #expect(shared.isGenerating, "Closing one window stopped the other's agent")
        #expect(shared.queuedPrompts.count == 1)
        #expect(other.status(for: .code).activity(for: chat) == .working)
        #expect(other.runningWork == RunningWork(busyChats: 1, queuedMessages: 1))

        other.close()
        #expect(!shared.isGenerating, "Closing the last window left the agent working")
    }

    /// Work left going in the background of a window counts as that window's too.
    @Test func aChatWorkingInTheBackgroundKeepsGoingWhenTheWindowShowingItCloses() async throws {
        let first = try Session(script: [.hang])
        let context = first.container.mainContext
        let chat = try #require(try context.fetch(FetchDescriptor<Item>()).first)
        let (window, other) = (WindowSessions(), WindowSessions())
        defer { [window, other].forEach { $0.close() } }
        let session = window.session(for: chat, in: .code).viewModel
        session.configure(item: chat, modelContext: context)
        session.selectedModel = first.config.asLLMModel
        session.send("Wait")
        try await first.wait("the request") { ScriptedProvider.requests.count == 1 }

        _ = window.session(for: nil, in: .code)
        _ = other.session(for: chat, in: .code)
        try await Task.sleep(for: .milliseconds(300))
        #expect(other.runningWork == RunningWork())

        other.close()
        #expect(session.isGenerating)
        #expect(window.status(for: .code).activity(for: chat) == .working)
    }

    @Test func deletingAChatEndsItInEveryWindow() async throws {
        let first = try Session(script: [.hang])
        let context = first.container.mainContext
        let chat = try #require(try context.fetch(FetchDescriptor<Item>()).first)
        let (window, other) = (WindowSessions(), WindowSessions())
        defer { [window, other].forEach { $0.close() } }
        let session = window.session(for: chat, in: .code)
        let viewModel = session.viewModel
        viewModel.configure(item: chat, modelContext: context)
        viewModel.selectedModel = first.config.asLLMModel
        viewModel.send("Wait")
        try await first.wait("the request") { ScriptedProvider.requests.count == 1 }
        // Text that hasn't been sent would keep a session that was only idle.
        session.draft.text = "Not sent"
        #expect(other.session(for: chat, in: .code) === session)

        window.end(chats: [chat.persistentModelID], modelContext: context)
        #expect(!viewModel.isGenerating)
        #expect(viewModel.messages.isEmpty)
        #expect(other.status(for: .code).busyChats.isEmpty)
        #expect(other.shownChatID(in: .code) == nil)
        #expect(other.session(for: chat, in: .code) !== session, "The other window kept a deleted chat")
    }

    /// Two windows can each be starting a different chat, in the same project too.
    @Test func blankPagesAreNotShared() throws {
        let container = try ModelContainer(
            for: Item.self, ChatMessageRecord.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        let project = Item(timestamp: Date(), title: "app", isProject: true, projectPath: "/a/app")
        let second = Item(timestamp: Date(), title: "web", isProject: true, projectPath: "/a/web")
        context.insert(project)
        context.insert(second)
        try context.save()

        let (window, other) = (WindowSessions(), WindowSessions())
        defer { [window, other].forEach { $0.close() } }
        #expect(window.session(for: nil, in: .chat) !== other.session(for: nil, in: .chat))

        let page = window.session(for: project, in: .code)
        let otherPage = other.session(for: project, in: .code)
        page.viewModel.configure(item: project, modelContext: context)
        #expect(page !== otherPage)

        // What's written moves between projects in its own window only.
        page.draft.text = "Fix the login"
        otherPage.draft.text = "Something else"
        window.moveDraft(from: project, to: second)
        #expect(window.session(for: second, in: .code).draft.text == "Fix the login")
        #expect(other.session(for: second, in: .code).draft.isEmpty)
        #expect(otherPage.draft.text == "Something else")

        // Once its first message makes a chat, that chat is shared like any other. Also before
        // the window that started it is drawn again.
        let chat = Item(timestamp: Date(), title: "New chat 1", parentProjectPath: "/a/app")
        context.insert(chat)
        try context.save()
        page.viewModel.configure(item: chat, modelContext: context)
        #expect(other.session(for: chat, in: .code) === page)
        #expect(window.session(for: chat, in: .code) === page)
        #expect(window.session(for: project, in: .code) !== page)
        #expect(other.session(for: project, in: .code) === otherPage)
        #expect(otherPage.draft.text == "Something else")
    }

    @Test func aClosingWindowSaysSo() {
        final class Original: NSObject, NSWindowDelegate {
            var closed = false
            func windowWillClose(_ notification: Notification) { closed = true }
        }

        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let original = Original()
        var mayClose = false
        var closed = false
        let delegate = WindowCloseDelegate(
            original: original, shouldClose: { mayClose }, willClose: { closed = true }
        )
        window.delegate = delegate

        window.performClose(nil)
        #expect(!closed && !original.closed)

        mayClose = true
        window.performClose(nil)
        #expect(closed)
        #expect(original.closed, "SwiftUI has to hear about it too")
    }

    @Test func onlyOneSessionUsesALocalModelAtATime() async throws {
        let use = LocalModelUse()
        let (chat, code) = (UUID(), UUID())
        let (first, second, third) = (UUID(), UUID(), UUID())

        #expect(await use.begin(first, for: chat))
        #expect(await !use.begin(second, for: code))
        #expect(await use.isUsed(by: chat))
        #expect(await !use.isUsed(by: code))

        // A session can replace its own reply. The old one ending late changes nothing.
        #expect(await use.begin(third, for: chat))
        await use.end(first)
        #expect(await use.isWriting(third))
        #expect(await !use.begin(second, for: code))

        await use.end(third)
        #expect(await use.begin(second, for: code))
    }

    @Test func aBusyLocalModelExplainsWhyItCannotReply() async throws {
        let use = LocalModelUse()
        _ = await use.begin(UUID(), for: UUID())
        let router = LocalAIEngineRouter(localModelUse: use)

        for model in [LLMModel.qwen35_9B4Bit, .llamaCppQwen3_4B] {
            let events = await router.streamChat(
                messages: [LLMMessage(role: .user, content: "Hi")],
                model: model, options: LLMGenerationOptions(), toolAccess: .none
            )

            do {
                for try await _ in events {}
                Issue.record("It should have failed")
            } catch {
                #expect(error.localizedDescription.contains("one reply at a time"))
            }
        }
    }
}
