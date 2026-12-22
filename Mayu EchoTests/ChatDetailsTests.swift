import AppKit
import Foundation
import SwiftData
import Testing
@testable import Mayu_Echo

struct ChatDetailsTests {
    // MARK: - Context

    @Test func contextAddsUpToTheWholeWindow() {
        let breakdown = ContextBreakdown(
            overhead: RequestOverhead(instructions: 3_000, tools: 2_000),
            messages: 5_000,
            replyReserve: 30_000,
            contextLength: 100_000
        )

        #expect(breakdown.used == 10_000)
        #expect(breakdown.fraction == 0.1)
        #expect(breakdown.parts == ContextBreakdown.Part.allCases)
        #expect(breakdown.parts.map { breakdown.tokens(for: $0) }.reduce(0, +) == 100_000)
    }

    @Test func contextLeavesOutWhatIsntKnownYet() {
        let breakdown = ContextBreakdown(overhead: nil, messages: 500, replyReserve: 1_000, contextLength: 8_000)

        #expect(breakdown.parts == [.messages, .reply, .free])
        #expect(breakdown.used == 500)
        #expect(breakdown.free == 6_500)
    }

    @Test func aFullWindowHasNoRoomLeft() {
        let breakdown = ContextBreakdown(
            overhead: RequestOverhead(instructions: 2_000, tools: 0),
            messages: 7_000,
            replyReserve: 4_000,
            contextLength: 8_000
        )

        #expect(breakdown.fraction == 1)
        #expect(breakdown.free == 0)
        #expect(breakdown.tokens(for: .reply) == 0)
        // No tools were offered, so they aren't listed.
        #expect(!breakdown.parts.contains(.tools))
    }

    @Test func countsAreShort() {
        #expect(ContextBreakdown.shortCount(384) == "384")
        #expect(ContextBreakdown.shortCount(64_500) == "64.5K")
        #expect(ContextBreakdown.shortCount(138_000) == "138K")
        #expect(ContextBreakdown.shortCount(1_000_000) == "1M")
    }

    @Test func overheadCountsTheSystemPromptAndTools() {
        let messages = [
            LLMMessage(role: .system, content: String(repeating: "a", count: 4_000)),
            LLMMessage(role: .user, content: String(repeating: "b", count: 40_000))
        ]

        let plain = RequestOverhead.of(requestMessages: messages, toolAccess: .none, images: false)
        let agent = RequestOverhead.of(requestMessages: messages, toolAccess: .full, images: true)

        #expect(plain.tools == 0)
        #expect(plain.instructions > 0)
        // The user's message isn't part of it.
        #expect(plain.instructions < ConversationHistory.estimatedTokens(in: messages[1]))
        #expect(agent.tools > 0)
        #expect(agent.instructions == plain.instructions)
    }

    // MARK: - Outputs

    @Test func outputsListEachFileOnceAndEveryPicture() {
        let picture = MessageAttachment(kind: .image, name: "Picture.png", mimeType: "image/png", data: Data([1]))
        let messages = [
            LLMMessage(role: .user, content: "Make a README and a logo"),
            LLMMessage(role: .tool, content: "Created", toolName: "write_file", diffProposedContent: "# A", diffPath: "/p/README.md"),
            LLMMessage(role: .tool, content: "Drew it", toolName: ImageGeneration.toolName, attachments: [picture]),
            LLMMessage(role: .tool, content: "Edited", toolName: "edit_file", diffOriginalContent: "x", diffProposedContent: "y", diffPath: "/p/main.swift"),
            LLMMessage(role: .tool, content: "Edited", toolName: "edit_file", diffOriginalContent: "# A", diffProposedContent: "# B", diffPath: "/p/README.md")
        ]

        let outputs = ChatOutput.outputs(in: messages)

        #expect(outputs.map(\.name) == ["README.md", "Picture.png", "main.swift"])

        // The README was made in this chat, and Review opens its latest change.
        guard case .file(_, let latest, let isNew) = outputs[0].kind else {
            Issue.record("Expected a file")
            return
        }

        #expect(isNew)
        #expect(latest.diffProposedContent == "# B")

        if case .file(_, _, let isNew) = outputs[2].kind {
            #expect(!isNew)
        }
    }

    // MARK: - Panels

    @Test func detailsHideRatherThanCoverTheConversation() {
        #expect(SidePanelSizing.details.panelWidth(preferred: 290, available: 1_000) == 290)
        #expect(SidePanelSizing.details.panelWidth(preferred: 290, available: 500) == 0)
        #expect(SidePanelSizing.inspector.panelWidth(preferred: 440, available: 500) == 500)
    }
}

struct SettingsSearchTests {
    @Test func searchFindsSectionsByWhatTheyHave() {
        #expect(SettingsPane.matching("").count == SettingsPane.allCases.count)
        #expect(SettingsPane.matching("theme") == [.appearance])
        #expect(SettingsPane.matching("TERMINAL") == [.agent])
        #expect(SettingsPane.matching("tokens").contains(.responses))
        #expect(SettingsPane.matching("agents.md") == [.instructions])
        #expect(SettingsPane.matching("context window") == [.context])
        #expect(SettingsPane.matching("project overview") == [.context])
        #expect(SettingsPane.matching("nothing like this").isEmpty)
    }

    @Test func sectionsAreGroupedInOrder() {
        let groups = SettingsPane.allCases.map(\.group)
        #expect(groups == groups.sorted())
    }
}

@MainActor
struct ChatModelTests {
    /// Choosing a model in one chat used to change it in every chat.
    @Test func eachChatKeepsItsOwnModel() throws {
        let container = try ModelContainer(
            for: Item.self, ChatMessageRecord.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let defaults = try #require(UserDefaults(suiteName: "ChatModelTests.\(UUID().uuidString)"))
        let settings = AppSettings(defaults: defaults)
        let models = LLMModelCatalog.allModels
        try #require(models.count >= 2)

        let chat = Item(timestamp: Date(), title: "Has a model")
        chat.modelID = models[0].id
        let older = Item(timestamp: Date(), title: "From before")
        container.mainContext.insert(chat)
        container.mainContext.insert(older)

        // The model chosen most recently, somewhere else.
        settings.selectModel(models[1])

        let first = ChatSessionViewModel(engine: LocalAIEngineRouter())
        first.configure(item: chat, modelContext: container.mainContext)
        first.apply(settings: settings)
        #expect(first.selectedModel.id == models[0].id)

        // A chat without one, and a blank page, use the one chosen most recently.
        let second = ChatSessionViewModel(engine: LocalAIEngineRouter())
        second.configure(item: older, modelContext: container.mainContext)
        second.apply(settings: settings)
        #expect(second.selectedModel.id == models[1].id)

        let blank = ChatSessionViewModel(engine: LocalAIEngineRouter())
        blank.configure(item: nil, modelContext: container.mainContext)
        blank.apply(settings: settings)
        #expect(blank.selectedModel.id == models[1].id)
    }

    /// Changing Intelligence or the mode in one chat used to change them in every chat.
    @Test func eachChatKeepsItsOwnIntelligenceAndMode() throws {
        let container = try ModelContainer(
            for: Item.self, ChatMessageRecord.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let defaults = try #require(UserDefaults(suiteName: "ChatModelTests.\(UUID().uuidString)"))
        let settings = AppSettings(defaults: defaults)
        settings.generationOptions.applyIntelligencePreset(.low)
        settings.agentMode = .manual

        let chat = Item(timestamp: Date(), title: "Has its own")
        chat.intelligence = LLMGenerationOptions.Intelligence.max.rawValue
        chat.agentMode = AgentMode.plan.rawValue
        let older = Item(timestamp: Date(), title: "From before")
        container.mainContext.insert(chat)
        container.mainContext.insert(older)

        let first = ChatSessionViewModel(engine: LocalAIEngineRouter())
        first.configure(item: chat, modelContext: container.mainContext)
        first.apply(settings: settings)
        #expect(first.generationOptions.intelligence == .max)
        #expect(first.generationOptions.maxTokens == 128_000)
        #expect(first.agentMode == .plan)

        // What's chosen elsewhere, or in Settings, doesn't change it.
        settings.generationOptions.applyIntelligencePreset(.high)
        settings.agentMode = .auto
        first.apply(settings: settings)
        #expect(first.generationOptions.intelligence == .max)
        #expect(first.agentMode == .plan)

        // When the agent changes the mode itself, the chat keeps that.
        first.agentMode = .manual
        #expect(chat.agentMode == AgentMode.manual.rawValue)

        // A chat without its own uses the ones chosen most recently.
        let second = ChatSessionViewModel(engine: LocalAIEngineRouter())
        second.configure(item: older, modelContext: container.mainContext)
        second.apply(settings: settings)
        #expect(second.generationOptions.intelligence == .high)
        #expect(second.agentMode == .auto)
    }
}

struct ImageViewerTests {
    @Test func picturesFitTheWindowButNeverGrow() {
        // A big picture is scaled down to fit, keeping its shape.
        #expect(ImageViewerOverlay.fitted(CGSize(width: 2_000, height: 1_000), in: CGSize(width: 1_000, height: 1_000)) == CGSize(width: 1_000, height: 500))
        // A small one stays its own size.
        #expect(ImageViewerOverlay.fitted(CGSize(width: 300, height: 200), in: CGSize(width: 1_000, height: 800)) == CGSize(width: 300, height: 200))
    }

    @Test func onlyPicturesCanBeViewed() {
        let text = MessageAttachment(kind: .text, name: "notes.txt", mimeType: "text/plain", data: Data("hi".utf8))
        let broken = MessageAttachment(kind: .image, name: "broken.png", mimeType: "image/png", data: Data([0, 1, 2]))

        #expect(ViewedImage(attachment: text) == nil)
        #expect(ViewedImage(attachment: broken) == nil)
    }
}

@MainActor
struct TerminalPanelTests {
    @Test func aTerminalHasColorsAndTheDeveloperTools() {
        let environment = TerminalShell.environment(
            base: ["PATH": "/usr/bin:/bin", "NO_COLOR": "1", "PAGER": "cat", "TERM": "dumb", "HOME": "/Users/me"],
            toolPaths: ["/opt/homebrew/bin"],
            settingsFolder: URL(fileURLWithPath: "/tmp/settings")
        )

        #expect(environment.contains("TERM=xterm-256color"))
        #expect(environment.contains("COLORTERM=truecolor"))
        #expect(environment.contains("PATH=/opt/homebrew/bin:/usr/bin:/bin"))
        #expect(environment.contains("MAYU_TOOL_PATH=/opt/homebrew/bin"))
        #expect(environment.contains("ZDOTDIR=/tmp/settings"))
        #expect(environment.contains("HOME=/Users/me"))
        #expect(!environment.contains { $0.hasPrefix("NO_COLOR=") || $0.hasPrefix("PAGER=") })
    }

    /// Control-C and Control-\\ stand for signals, and nothing else does.
    @Test func knowsWhichKeysAreSignals() {
        #expect(TerminalSignals.signal(for: 3, interrupt: 3, quit: 0x1C) == SIGINT)
        #expect(TerminalSignals.signal(for: 0x1C, interrupt: 3, quit: 0x1C) == SIGQUIT)
        #expect(TerminalSignals.signal(for: 0x61, interrupt: 3, quit: 0x1C) == nil)
        // Typing several characters at once, as pasting does, isn't a key press.
        #expect(TerminalSignals.signal(for: [3, 3], terminal: -1) == nil)
        #expect(TerminalSignals.signal(for: [3], terminal: -1) == SIGINT)
    }

    @Test func runsARealShellInTheProject() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("T-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let session = TerminalSession(projectPath: root.resolvingSymlinksInPath().path, bookmarkData: nil)
        session.startIfNeeded()
        #expect(session.isRunning)
        #expect(session.shellProcessID > 0)

        // The shell works out the sum and the folder, so the text only appears if it ran.
        session.type("echo \"sum=$((40+2)) term=$TERM in=$(basename \"$PWD\")\"\r")
        try await waitFor("the command's output", screen: session) {
            session.screenText.contains("sum=42 term=xterm-256color in=\(root.lastPathComponent)")
        }

        // Control-C stops what's running, so the next command runs at once, not in 30 seconds.
        session.type("sleep 30\r")
        try await Task.sleep(for: .milliseconds(500))
        session.type("\u{3}")
        session.type("echo \"after=$((6*7))\"\r")
        try await waitFor("the prompt after Control-C", screen: session, seconds: 5) {
            session.screenText.contains("after=42")
        }

        session.type("exit\r")
        try await waitFor("the shell to end", screen: session) { session.hasEnded }
        #expect(!session.isRunning)

        session.restart()
        #expect(session.isRunning)
        session.type("exit\r")
        try await waitFor("the restarted shell to end", screen: session) { session.hasEnded }
    }

    private func waitFor(_ what: String, screen session: TerminalSession, seconds: TimeInterval = 15, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)

        while !condition() {
            guard Date() < deadline else {
                let screen = session.screenText.split(separator: "\n").filter { !$0.allSatisfy(\.isWhitespace) }.joined(separator: "\n")
                throw TestFailure("Timed out waiting for \(what). The screen shows:\n\(screen)")
            }

            try await Task.sleep(for: .milliseconds(50))
        }
    }
}

struct AgentLoopGuardTests {
    @Test func notStuckUntilTheSameRequestRepeats() {
        let read = AgentLoopGuard.signature(of: [ToolCallRequest(id: "1", name: "read_file", argumentsJSON: #"{"path":"a"}"#)])
        let other = AgentLoopGuard.signature(of: [ToolCallRequest(id: "2", name: "read_file", argumentsJSON: #"{"path":"b"}"#)])

        #expect(!AgentLoopGuard.isStuck([read, read]))
        #expect(!AgentLoopGuard.isStuck([read, read, other]))
        #expect(!AgentLoopGuard.isStuck([read, other, read]))
        #expect(AgentLoopGuard.isStuck([other, read, read, read]))
    }

    @Test func theOrderOfRequestsInAStepDoesntMatter() {
        let a = ToolCallRequest(id: "1", name: "read_file", argumentsJSON: #"{"path":"a"}"#)
        let b = ToolCallRequest(id: "2", name: "search_files", argumentsJSON: #"{"query":"x"}"#)

        #expect(AgentLoopGuard.signature(of: [a, b]) == AgentLoopGuard.signature(of: [b, a]))
        #expect(AgentLoopGuard.stepLimit > 30)
    }
}

struct WebAccessTests {
    @Test func readsGooglesAnswerAndItsPages() throws {
        let json = #"""
        {"candidates": [{
          "content": {"parts": [
            {"text": "Thinking about Swift releases.", "thought": true},
            {"text": "Swift 6.3 came out in September 2026."},
            {"text": " It adds faster builds.", "thoughtSignature": "s"}
          ]},
          "groundingMetadata": {
            "webSearchQueries": ["latest Swift release"],
            "groundingChunks": [
              {"web": {"uri": "https://vertexaisearch.cloud.google.com/grounding-api-redirect/AAA", "title": "swift.org"}},
              {"web": {"uri": "https://vertexaisearch.cloud.google.com/grounding-api-redirect/AAA", "title": "swift.org"}},
              {"web": {"uri": "https://developer.apple.com/swift/", "title": ""}},
              {"retrievedContext": {"uri": "gs://bucket/file"}},
              {"web": {"uri": "https://example.com/third", "title": "example.com"}}
            ]
          }
        }]}
        """#

        let answer = try WebAccess.parseSearchAnswer(Data(json.utf8), limit: 2)

        // The model's thinking is left out, and the same page is listed once.
        #expect(answer.summary == "Swift 6.3 came out in September 2026. It adds faster builds.")
        #expect(answer.results.map(\.url) == [
            "https://vertexaisearch.cloud.google.com/grounding-api-redirect/AAA",
            "https://developer.apple.com/swift/"
        ])
        // A page without a title is named by its site.
        #expect(answer.results.last?.title == "developer.apple.com")

        let text = WebAccess.resultText(query: "swift", answer: answer)
        #expect(text.hasPrefix("Google results for “swift”:\n\nSwift 6.3 came out"))
        #expect(text.contains("Pages:\n1. swift.org\n   https://vertexaisearch.cloud.google.com/"))
        #expect(WebAccess.resultText(query: "zzz", answer: .init(summary: "", results: [])).hasPrefix("No results"))
        #expect(throws: (any Error).self) { try WebAccess.parseSearchAnswer(Data("<html>".utf8), limit: 8) }
    }

    @Test func searchesGoWhereEachKindOfKeyWorks() throws {
        var vertexKey = Self.config(GoogleAI.vertexBaseURL(project: "p", location: "global"), service: .vertexAI)
        vertexKey.googleCloudAuth = .apiKey
        let withKey = try WebAccess.searchRequest("swift news", model: "google/gemini-3.5-flash", config: vertexKey, credential: "AQ.key")
        #expect(withKey.url?.absoluteString == "https://aiplatform.googleapis.com/v1/publishers/google/models/gemini-3.5-flash:generateContent")
        #expect(withKey.value(forHTTPHeaderField: "x-goog-api-key") == "AQ.key")

        var serviceAccount = Self.config(GoogleAI.vertexBaseURL(project: "p", location: "europe-west4"), service: .vertexAI)
        serviceAccount.googleCloudProject = "p"
        serviceAccount.googleCloudLocation = "europe-west4"
        let withToken = try WebAccess.searchRequest("swift news", model: "gemini-3.5-flash", config: serviceAccount, credential: "ya29.token")
        #expect(withToken.url?.absoluteString == "https://europe-west4-aiplatform.googleapis.com/v1/projects/p/locations/europe-west4/publishers/google/models/gemini-3.5-flash:generateContent")
        #expect(withToken.value(forHTTPHeaderField: "Authorization") == "Bearer ya29.token")

        let gemini = Self.config(GoogleAI.geminiBaseURL, service: .gemini)
        let withGeminiKey = try WebAccess.searchRequest("swift news", model: "models/gemini-3.5-flash", config: gemini, credential: "AIza")
        #expect(withGeminiKey.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-flash:generateContent")

        // Gemini is asked to search Google for the query.
        let bodyData = try #require(withGeminiKey.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        #expect((body["tools"] as? [[String: Any]])?.first?["googleSearch"] != nil)
        let parts = try #require(((body["contents"] as? [[String: Any]])?.first?["parts"]) as? [[String: Any]])
        #expect((parts.first?["text"] as? String)?.hasPrefix("Search Google for: swift news") == true)
    }

    /// A Google chat searches through its own connection. Every other chat searches without a
    /// key, and never borrows the Google connection.
    @Test func eachChatSearchesWithItsOwnConnectionOrNone() {
        let openRouter = Self.config("https://openrouter.ai/api/v1")
        let ollama = Self.config("http://localhost:11434/v1")
        let gemini = Self.config(GoogleAI.geminiBaseURL, service: .gemini)
        let all = [openRouter, ollama, gemini]

        func search(_ model: LLMModel, online: Bool = true, web: Bool = true) -> WebAccess.SearchMethod? {
            ChatFeatures.choose(for: model, connections: all, isOnline: online, allowWebAccess: web).search
        }

        #expect(search(gemini.asLLMModel) == .google(gemini))
        #expect(search(openRouter.asLLMModel) == .withoutKey)
        #expect(search(ollama.asLLMModel) == .withoutKey)
        #expect(search(LLMModel(id: "m", displayName: "MLX", provider: .mlx, repository: "m")) == .withoutKey)
        // Offline, or with web access off, nothing searches.
        #expect(search(gemini.asLLMModel, online: false) == nil)
        #expect(search(openRouter.asLLMModel, web: false) == nil)
    }

    @Test func readsDuckDuckGosResults() {
        let html = """
        <div class="result results_links_deep result--ad"><a rel="nofollow" class="result__a" href="https://ads.example.com/">Ad</a></div>
        <div class="result results_links results_links_deep web-result ">
          <h2 class="result__title"><a rel="nofollow" class="result__a" href="https://www.swift.org/">Official <b>site</b></a></h2>
          <a class="result__snippet" href="https://www.swift.org/">Swift is a general&#x27;purpose &amp; fast language.</a>
        </div>
        <div class="result results_links results_links_deep web-result ">
          <h2 class="result__title"><a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fen.wikipedia.org%2Fwiki%2FSwift&amp;rut=abc">Swift - Wikipedia</a></h2>
        </div>
        <div class="result results_links results_links_deep web-result ">
          <h2 class="result__title"><a rel="nofollow" class="result__a" href="https://www.swift.org/">Official site again</a></h2>
        </div>
        """

        let results = WebAccess.parseDuckDuckGo(html, limit: 8)
        #expect(results.map(\.url) == ["https://www.swift.org/", "https://en.wikipedia.org/wiki/Swift"])
        #expect(results.first?.title == "Official site")
        #expect(results.first?.snippet == "Swift is a general'purpose & fast language.")
        #expect(WebAccess.parseDuckDuckGo(html, limit: 1).count == 1)

        let text = WebAccess.resultText(query: "swift", results: results)
        #expect(text.contains("1. Official site — https://www.swift.org/"))

        // Only the search itself is sent, as a form.
        let request = WebAccess.duckDuckGoRequest("c++ & swift")
        #expect(request.httpMethod == "POST")
        #expect(String(decoding: request.httpBody ?? Data(), as: UTF8.self) == "q=c%2B%2B%20%26%20swift")
    }

    @Test func followsOnlyGooglesRedirects() {
        #expect(WebAccess.isGoogleRedirect("https://vertexaisearch.cloud.google.com/grounding-api-redirect/AUZIYQ"))
        #expect(!WebAccess.isGoogleRedirect("https://vertexaisearch.cloud.google.com/other"))
        #expect(!WebAccess.isGoogleRedirect("https://www.swift.org/blog/"))
    }

    @Test func neverOpensLocalAddresses() {
        for address in ["http://localhost:8080", "http://127.0.0.1/admin", "http://192.168.1.1", "http://10.0.0.5",
                        "http://172.20.1.1", "http://169.254.169.254/latest", "http://printer.local", "http://router",
                        "http://[::1]:3000", "file:///etc/hosts", "ftp://example.com"] {
            #expect(WebAccess.problem(with: URL(string: address)!) != nil, "\(address) should be refused")
        }

        for address in ["https://www.swift.org", "http://example.com/page?q=1", "https://8.8.8.8"] {
            #expect(WebAccess.problem(with: URL(string: address)!) == nil, "\(address) should open")
        }
    }

    @Test func modelsAreOfferedTheWebOnlyWhenItsOn() {
        func names(_ schemas: [[String: Any]]) -> [String] {
            schemas.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
        }

        #expect(names(ProjectAgentTools.toolSchemas(for: .none, web: true)) == ["web_search", "fetch_url"])
        #expect(names(ProjectAgentTools.toolSchemas(for: .none)).isEmpty)
        #expect(names(ProjectAgentTools.toolSchemas(for: .readOnly, web: true)).contains("fetch_url"))

        // Models on this Mac are told how to call them too.
        let local = LocalToolProtocol.systemInstructions(for: .none, web: true)
        #expect(local.contains("web_search") && local.contains("search the web"))

        // A chat without a project no longer says it can't browse.
        #expect(ProjectContextBuilder.chatSystemInstruction(intelligence: .medium, canBrowseWeb: true).contains("You can search the web"))
        #expect(ProjectContextBuilder.chatSystemInstruction(intelligence: .medium).contains("can't browse the web"))
    }

    @Test func refusesBadRequestsWithoutTheNetwork() async {
        let local = await WebAccess.run(
            ToolCallRequest(id: "1", name: WebAccess.fetchToolName, argumentsJSON: #"{"url":"http://localhost:3000"}"#),
            characterLimit: 1_000,
            search: .withoutKey
        )
        let empty = await WebAccess.run(
            ToolCallRequest(id: "2", name: WebAccess.searchToolName, argumentsJSON: #"{"query":"  "}"#),
            characterLimit: 1_000,
            search: .withoutKey
        )

        let noConnection = await WebAccess.run(
            ToolCallRequest(id: "3", name: WebAccess.searchToolName, argumentsJSON: #"{"query":"swift"}"#),
            characterLimit: 1_000,
            search: nil
        )

        #expect(local.hasPrefix("Error") && local.contains("local network"))
        #expect(empty.hasPrefix("Error"))
        #expect(noConnection.hasPrefix("Error") && noConnection.contains("can't be searched"))
    }

    private static func config(_ baseURL: String, service: APIService? = nil) -> APIProviderConfig {
        APIProviderConfig(name: baseURL, baseURL: baseURL, format: .openAICompatible, modelID: "m", service: service)
    }
}

struct ChatGreetingTests {
    @Test func greetsByTimeOfDay() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!

        func at(_ hour: Int) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 12, day: 6, hour: hour))!
        }

        #expect(ChatGreeting.greeting(at: at(8), name: "Sam", calendar: calendar) == "Good morning, Sam")
        #expect(ChatGreeting.greeting(at: at(14), name: "Sam", calendar: calendar) == "Good afternoon, Sam")
        #expect(ChatGreeting.greeting(at: at(19), name: nil, calendar: calendar) == "Good evening")
        #expect(ChatGreeting.greeting(at: at(2), name: "Sam", calendar: calendar) == "Working late, Sam")
    }
}

struct ChangeCountTests {
    @Test func bigCountsAreShortenedOnlyWhereAsked() {
        #expect(ChangeCounts.format(130_151, isCompact: true) == 130_151.formatted(.number.notation(.compactName).precision(.significantDigits(1...3))))
        #expect(ChangeCounts.format(130_151, isCompact: true).count <= 5)
        // Small counts stay exact, so nothing is rounded away.
        #expect(ChangeCounts.format(5_176, isCompact: true) == 5_176.formatted())
        #expect(ChangeCounts.format(130_151, isCompact: false) == 130_151.formatted())
    }
}

struct ElapsedTimeTests {
    @Test func countsUpInReadableSteps() {
        let start = Date(timeIntervalSince1970: 0)

        #expect(ElapsedTime.text(from: start, to: start.addingTimeInterval(45)) == "45s")
        #expect(ElapsedTime.text(from: start, to: start.addingTimeInterval(192)) == "3m 12s")
        #expect(ElapsedTime.text(from: start, to: start.addingTimeInterval(3_900)) == "1h 5m")
        #expect(ElapsedTime.text(from: start, to: start.addingTimeInterval(-5)) == "0s")
    }
}

struct LargeFileReadingTests {
    /// A minified catalog, like a food database on one line.
    private static func catalog(count: Int) -> String {
        let items = (0..<count).map { index -> String in
            let calories = index == 3 ? "" : #","calories":\#(100 + index)"#
            let name = index == 7 ? "Item 1" : "Item \(index)"
            return #"{"id":\#(index),"name":"\#(name)"\#(calories),"notes":"\#(String(repeating: "x", count: 40))"}"#
        }
        return "[" + items.joined(separator: ",") + "]"
    }

    private func text(_ result: ToolExecutionResult) -> String {
        if case .text(let text) = result {
            return text
        }

        Issue.record("Expected text")
        return ""
    }

    @Test func minifiedJSONGetsAnOutline() throws {
        let project = try TemporaryProject(["Foods.json": Self.catalog(count: 200)])
        let outline = text(ProjectAgentTools.execute(
            name: "read_file", argumentsJSON: #"{"path":"Foods.json"}"#,
            toolCallID: "1", context: project.context, access: .readOnly
        ))

        #expect(outline.contains("an array of 200 items"))
        #expect(outline.contains("- calories: 199, missing in 1"))
        #expect(outline.contains("Duplicate name values: 1."))
        #expect(outline.contains("char_offset"))
    }

    @Test func longLinesCanBeReadByCharacter() throws {
        let project = try TemporaryProject(["Foods.json": Self.catalog(count: 200)])
        let window = text(ProjectAgentTools.execute(
            name: "read_file", argumentsJSON: #"{"path":"Foods.json","char_offset":1,"char_count":30}"#,
            toolCallID: "1", context: project.context, access: .readOnly
        ))

        #expect(window.hasPrefix("Characters 1–31 of"))
        #expect(window.contains(#"{"id":0,"name":"Item 0""#))
        #expect(window.contains("Read them with char_offset: 31."))
    }

    @Test func searchShowsTheTextAroundEachMatchInALongLine() throws {
        let project = try TemporaryProject(["Foods.json": Self.catalog(count: 200)])
        let result = text(ProjectAgentTools.execute(
            name: "search_files", argumentsJSON: #"{"query":"Item 150"}"#,
            toolCallID: "1", context: project.context, access: .readOnly
        ))

        #expect(result.contains("Foods.json:1 (char_offset"))
        #expect(result.contains("Item 150"))
        // Not the whole line.
        #expect(result.count < 1_000)
    }

    @Test func snippetsKnowWhereTheyAre() {
        let line = String(repeating: "a", count: 3_000) + "needle" + String(repeating: "b", count: 50) + "needle"
        let snippets = LargeFileReading.matchSnippets(
            in: line,
            matcher: LineMatcher(query: "NEEDLE", regex: nil, deadline: .distantFuture),
            limit: 10
        )

        #expect(snippets.map(\.column) == [3_000, 3_056])
        #expect(snippets.first?.snippet.hasPrefix("…") == true)
        #expect(LargeFileReading.hasLongLines(line))
        #expect(!LargeFileReading.hasLongLines("short\nlines"))
    }

    @Test func aDroppedBigRequestIsTriedSmaller() {
        #expect(NetworkRetry.reducedBudget(afterSending: 20_000) == nil)
        #expect(NetworkRetry.reducedBudget(afterSending: 400_000) == 240_000)
        #expect(NetworkRetry.reducedBudget(afterSending: 70_000) == 42_000)
    }
}

struct TurnProgressTests {
    @Test func showsTimeThenTokens() {
        let start = Date(timeIntervalSince1970: 0)
        var progress = TurnProgress(startedAt: start)

        #expect(progress.summary(at: start.addingTimeInterval(19)) == "19s")

        progress.outputTokens = 75
        #expect(progress.summary(at: start.addingTimeInterval(19)) == "19s · 75 tokens")

        progress.outputTokens = 12_400
        #expect(progress.summary(at: start.addingTimeInterval(200)) == "3m 20s · 12.4K tokens")
    }
}

struct ChatTasksTests {
    private func call(_ id: String, _ name: String, _ arguments: String) -> ToolCallRequest {
        ToolCallRequest(id: id, name: name, argumentsJSON: arguments)
    }

    /// A command result, saved the way the app saves them.
    private func result(_ command: String, exitCode: Int, time: String, output: String) -> String {
        """
        Terminal command finished with exit code \(exitCode) in \(time).

        Working directory: `/tmp/project`

        ```bash
        $ \(command)
        ```

        ```text
        \(output)
        ```
        """
    }

    @Test func runningWorkIsNamedForWhatItDoes() {
        let start = Date()
        let messages = [
            LLMMessage(role: .user, content: "\nFix the login bug\nIt fails on Safari"),
            LLMMessage(role: .assistant, content: "", toolCalls: [call("r1", "read_file", #"{"path":"Sources/Login.swift"}"#)]),
        ]
        let tasks = ChatTasks.make(
            messages: messages, isWorking: true, progress: TurnProgress(startedAt: start, outputTokens: 122),
            todos: [], liveCommand: nil, needsApproval: false
        )

        #expect(tasks.running.count == 1)
        #expect(tasks.running[0].title == "Fix the login bug")
        #expect(tasks.running[0].startedAt == start)
        #expect(tasks.running[0].details == ["Reading Login.swift…", "122 tokens written"])

        // Once it has a task list, the step it's on names it.
        let todos = [
            AgentTodo(id: 0, content: "Find the bug", status: .completed),
            AgentTodo(id: 1, content: "Fix the cookie check", status: .inProgress),
        ]
        let waiting = ChatTasks.make(messages: messages, isWorking: true, progress: nil, todos: todos, liveCommand: nil, needsApproval: true)
        #expect(waiting.running[0].title == "Fix the cookie check")
        #expect(waiting.running[0].details == ["Waiting for your approval", "1 of 2 steps done"])
        #expect(waiting.running[0].needsApproval)

        // Nothing runs while the agent is idle.
        #expect(ChatTasks.make(messages: messages, isWorking: false, progress: nil, todos: [], liveCommand: nil, needsApproval: false).running.isEmpty)
    }

    @Test func aRunningCommandShowsWhatItPrinted() {
        let live = ChatTasks.LiveCommand(id: "c", command: "npm test", output: "PASS", startedAt: Date())
        let tasks = ChatTasks.make(messages: [], isWorking: true, progress: nil, todos: [], liveCommand: live, needsApproval: false)

        #expect(tasks.running.map(\.kind) == [.agent, .command])
        #expect(tasks.running[0].title == "Working on your message")
        #expect(tasks.running[1].title == "npm test")
        #expect(tasks.running[1].output == "PASS")
    }

    @Test func finishedCommandsAreNewestFirstWithTheirFailures() {
        let messages = [
            LLMMessage(role: .assistant, content: "", toolCalls: [
                call("a", "run_terminal_command", #"{"command":"swift build"}"#),
                call("b", "run_terminal_command", #"{"command":"swift test"}"#),
                call("c", "run_terminal_command", #"{"command":"rm -rf build"}"#),
                call("d", "read_file", #"{"path":"Package.swift"}"#),
            ]),
            LLMMessage(role: .tool, content: result("swift build", exitCode: 0, time: "12.3s", output: "Build complete"), toolCallID: "a"),
            LLMMessage(role: .tool, content: result("swift test", exitCode: 1, time: "450ms", output: "1 failure"), toolCallID: "b"),
            // Rejected, so it never ran.
            LLMMessage(role: .tool, content: "The user rejected this command.", toolCallID: "c"),
            LLMMessage(role: .tool, content: "// swift-tools-version: 6.0", toolCallID: "d"),
            // The user ran this one, so there's no call.
            LLMMessage(role: .tool, content: result("git status", exitCode: 0, time: "75.0s", output: "clean")),
        ]
        let finished = ChatTasks.finishedTasks(in: messages)

        #expect(finished.map(\.title) == ["git status", "swift test", "swift build"])
        #expect(finished.allSatisfy { $0.kind == .command })
        #expect(finished.map(\.status) == [.succeeded, .failed, .succeeded])
        #expect(finished.map(\.duration) == ["1m 15s", "<1s", "12s"])
        #expect(finished.last?.output == "Build complete")

        let tasks = ChatTasks.make(messages: messages, isWorking: false, progress: nil, todos: [], liveCommand: nil, needsApproval: false)
        #expect(tasks.finished.count { $0.status == .failed } == 1)
        #expect(tasks.running.isEmpty && !tasks.isEmpty)
    }
}

@MainActor
struct AutoCompactTests {
    private func message(_ role: LLMMessage.Role, _ characters: Int) -> LLMMessage {
        LLMMessage(role: role, content: String(repeating: "a", count: characters))
    }

    @Test func summarizesOnlyWhenNearlyFull() {
        let chat = [message(.user, 4_000), message(.assistant, 2_000), message(.user, 400)]
        let used = ConversationHistory.estimatedTokens(in: chat)

        #expect(AutoCompact.isNeeded(transcript: chat, overheadTokens: 0, inputBudget: used))
        #expect(!AutoCompact.isNeeded(transcript: chat, overheadTokens: 0, inputBudget: used * 2))
        // The instructions and tools count too.
        #expect(AutoCompact.isNeeded(transcript: chat, overheadTokens: used, inputBudget: used * 2))
    }

    @Test func needsAReplyToSummarize() {
        // Just one long message: nothing to summarize.
        #expect(!AutoCompact.isNeeded(transcript: [message(.user, 40_000)], overheadTokens: 0, inputBudget: 100))

        // Right after a summary there's nothing new to summarize, so it can't go round again.
        let summary = LLMMessage(role: .system, content: String(repeating: "s", count: 4_000), toolName: ConversationHistory.summaryMarker)
        let chat = [message(.user, 4_000), message(.assistant, 4_000), summary, message(.user, 400)]
        #expect(!AutoCompact.isNeeded(transcript: chat, overheadTokens: 0, inputBudget: 100))
    }

    @Test func theCardSaysWhatWillHappen() {
        let full = ContextBreakdown(overhead: nil, messages: 95_000, replyReserve: 0, contextLength: 100_000)
        let roomy = ContextBreakdown(overhead: nil, messages: 13_800, replyReserve: 0, contextLength: 128_000)

        #expect(ContextStatus(breakdown: full, autoCompacts: true).caption == "Nearly full. Earlier messages will be summarized with your next message.")
        #expect(ContextStatus(breakdown: full, autoCompacts: false).caption == "Nearly full. The oldest messages will be left out.")
        #expect(ContextStatus(breakdown: roomy, autoCompacts: true).caption == "13.8K of 128K tokens")
    }

    @Test func itsOnUnlessTurnedOff() throws {
        let defaults = try #require(UserDefaults(suiteName: "AutoCompactTests.\(UUID().uuidString)"))
        let settings = AppSettings(defaults: defaults)
        #expect(settings.autoCompact)

        settings.autoCompact = false
        #expect(!AppSettings(defaults: defaults).autoCompact)
        #expect(SettingsPane.matching("summarize") == [.context])
    }
}

struct UnfinishedReplyTests {
    @Test func noticesRepliesThatStopBeforeTheirNextStep() {
        // From a real chat: the turn ended here, without the search.
        #expect(UnfinishedReply.nudge(for: "Since the file is very large, I'll use a different approach - let me search for all occurrences of \"sourceCode\" in the JSON file:") != nil)
        #expect(UnfinishedReply.nudge(for: "I found the struct.\n\nNow let me check the tests.") != nil)
        #expect(UnfinishedReply.nudge(for: "<think>Hmm.</think>I'm going to read MealEntry.swift next.") != nil)
    }

    @Test func leavesFinishedAnswersAlone() {
        #expect(UnfinishedReply.nudge(for: "There are 12,570 items. Let me know if you need the breakdown.") == nil)
        #expect(UnfinishedReply.nudge(for: "Done. I updated ChatView.swift so the list scrolls.") == nil)
        #expect(UnfinishedReply.nudge(for: "Here's the plan:\n1. Read the catalog\n2. Count the items") == nil)
        #expect(UnfinishedReply.nudge(for: "<think>let me look:</think>") == nil)
        #expect(UnfinishedReply.nudge(for: "") == nil)
    }

    @Test func asksAgainForToolCallsItCouldntRead() {
        let nudge = UnfinishedReply.nudge(for: "Searching now.\n<tool_call>{\"name\": \"search_files\", \"arguments\": {\"query\": \"sourceCode")
        #expect(nudge?.contains("couldn’t be read") == true)
    }
}

struct LongThinkingConnectionTests {
    @Test func asksGoogleForALongerDeadline() throws {
        let messages = [LLMMessage(role: .user, content: "Hi")]
        let google = RemoteChatRequest(
            config: APIProviderConfig(name: "", baseURL: "https://aiplatform.googleapis.com/v1/projects/p/locations/global/endpoints/openapi", format: .openAICompatible, modelID: "google/gemini"),
            apiKey: "test-key", messages: messages, options: LLMGenerationOptions(), toolAccess: .none
        )
        let other = RemoteChatRequest(
            config: APIProviderConfig(name: "", baseURL: "https://api.example.com/v1", format: .openAICompatible, modelID: "m"),
            apiKey: "test-key", messages: messages, options: LLMGenerationOptions(), toolAccess: .none
        )

        #expect(try google.urlRequest(adjustments: []).value(forHTTPHeaderField: "X-Server-Timeout") == "600")
        #expect(try other.urlRequest(adjustments: []).value(forHTTPHeaderField: "X-Server-Timeout") == nil)
    }

    @Test func aLongReplyThatDroppedThinksLessNextTime() {
        #expect(NetworkRetry.reducedIntelligence(.high, afterAttemptOf: 214) == .medium)
        #expect(NetworkRetry.reducedIntelligence(.max, afterAttemptOf: 120) == .high)
        #expect(NetworkRetry.reducedIntelligence(.low, afterAttemptOf: 300) == nil)
        // A quick drop is just the network, so it's tried again as it was.
        #expect(NetworkRetry.reducedIntelligence(.high, afterAttemptOf: 5) == nil)
    }
}

struct SubAgentsTests {
    @Test func readsTheAssignments() {
        let assignments = SubAgents.assignments(argumentsJSON: #"{"agents": [{"title": "Memory", "task": "Find leaks in Features"}, {"name": "CPU", "prompt": "Find busy loops"}, {"task": "Check the UI for lag on the main thread"}, "Look at the networking code", {"title": "Empty", "task": "  "}]}"#)

        #expect(assignments.map(\.title) == ["Memory", "CPU", "Check the UI for lag on the main thread", "Look at the networking code"])
        #expect(assignments[1].task == "Find busy loops")

        let many = (1...9).map { #"{"title": "\#($0)", "task": "Part \#($0)"}"# }.joined(separator: ",")
        #expect(SubAgents.assignments(argumentsJSON: "{\"agents\": [\(many)]}").count == SubAgents.maximumAgents)
        #expect(SubAgents.assignments(argumentsJSON: "not json").isEmpty)
    }

    @Test func reportsCanBeReadBack() {
        let text = SubAgents.resultText([
            SubAgents.Report(title: "Memory — Features", status: .done, text: "Leak in A.swift:12", duration: 130, steps: 14),
            SubAgents.Report(title: "CPU", status: .failed, text: "Error: offline", duration: 30, steps: 1)
        ])

        #expect(text.hasPrefix("1 of 2 helper agents finished."))

        let reports = SubAgents.reports(in: text)
        #expect(reports.map(\.title) == ["Memory — Features", "CPU"])
        #expect(reports.map(\.status) == [.done, .failed])
        #expect(reports.map(\.duration) == ["2m 10s", "30s"])
        #expect(reports[0].text == "Leak in A.swift:12")
    }

    @Test func offeredOnlyWhereItCanRun() {
        func names(_ access: AgentToolAccess, agents: Bool) -> [String] {
            ProjectAgentTools.toolSchemas(for: access, agents: agents)
                .compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
        }

        #expect(names(.readOnly, agents: true).contains(SubAgents.toolName))
        #expect(names(.full, agents: true).contains(SubAgents.toolName))
        #expect(!names(.full, agents: false).contains(SubAgents.toolName))
        #expect(!names(.none, agents: true).contains(SubAgents.toolName))
        #expect(LocalToolProtocol.systemInstructions(for: .readOnly, agents: true).contains(SubAgents.toolName))
    }

    @Test func tasksShowHelpersWhileTheyWork() {
        var working = SubAgentStatus(id: "h1", title: "Memory", startedAt: Date())
        working.progress = SubAgentRunner.Progress(activity: "Reading A.swift…", steps: 3, outputTokens: 1_200)
        var reported = SubAgentStatus(id: "h2", title: "CPU", startedAt: Date())
        reported.report = SubAgents.Report(title: "CPU", status: .done, text: "Nothing busy", duration: 45, steps: 5)

        let tasks = ChatTasks.make(
            messages: [], isWorking: true, progress: nil, todos: [], liveCommand: nil,
            needsApproval: false, subAgents: [working, reported]
        )

        #expect(tasks.running.map(\.title) == ["Working on your message", "Memory"])
        #expect(tasks.running[1].details == ["Reading A.swift…", "3 steps", "1.2K tokens written"])
        #expect(tasks.finished.map(\.title) == ["CPU"])
        #expect(tasks.finished.first?.duration == "45s")
        #expect(tasks.finished.first?.kind == .agent)
    }
}

struct ModelInstructionsTests {
    @Test func theModelIsToldWhatItCantDo() {
        // Without an image model, it can still draw illustrations as SVG, which the chat shows.
        let noImages = PromptInstructions(canGenerateImages: false).promptSection
        #expect(noImages.contains("You can't create photos or other pictures in this chat"))
        #expect(noImages.contains("```svg"))
        #expect(!PromptInstructions(canGenerateImages: true).promptSection.contains("You can't create photos"))
        #expect(PromptInstructions(isOffline: true).promptSection.contains("no internet connection"))
    }
}

@MainActor
struct SVGDrawingTests {
    /// While a model writes an SVG, its place shows it's being drawn instead of the code.
    @Test func knowsAnSVGIsBeingWritten() {
        #expect(SVGPicture.isBeingWritten("<svg width=\"400\" height=\"350\" xmlns", language: "svg"))
        #expect(SVGPicture.isBeingWritten("<sv", language: "svg"))
        #expect(SVGPicture.isBeingWritten("", language: "svg"))
        #expect(SVGPicture.isBeingWritten("<svg viewBox=\"0 0 10 10\">", language: ""))
        #expect(SVGPicture.isBeingWritten("<?xml version=\"1.0\"?>\n<svg", language: "xml"))
        // Other code stays code.
        #expect(!SVGPicture.isBeingWritten("let x = 1", language: "swift"))
        #expect(!SVGPicture.isBeingWritten("<div>", language: "html"))
        #expect(!SVGPicture.isBeingWritten("", language: "html"))
    }

    @Test func keepsThePicturesShapeWhileItsDrawn() {
        func isClose(_ ratio: CGFloat?, to expected: Double) -> Bool {
            ratio.map { abs(Double($0) - expected) < 0.0001 } ?? false
        }

        #expect(isClose(SVGPicture.aspectRatio(of: "<svg width=\"400\" height=\"350\" xmlns=\"http://www.w3.org/2000/svg\">"), to: 400.0 / 350.0))
        #expect(isClose(SVGPicture.aspectRatio(of: "<svg viewBox=\"0 0 1600 900\" width=\"100%\">"), to: 1600.0 / 900.0))
        #expect(SVGPicture.aspectRatio(of: "<svg xmlns=\"http://www.w3.org/2000/svg\">") == nil)
        #expect(SVGPicture.aspectRatio(of: "<svg width=\"40") == nil)
    }

    @Test func modelsDontExplainTheirSVG() {
        let note = PromptInstructions(canGenerateImages: false).promptSection
        #expect(note.contains("not as code, so don't explain the code"))
    }
}

@MainActor
struct SelectableTextTests {
    /// Paragraphs, headings, and lists next to each other are one run of text, so they can be
    /// selected together. Code stands on its own.
    @Test func groupsTextBlocksIntoOneRun() {
        let blocks = MarkdownParser.parse("# Title\n\nFirst paragraph.\n\n- one\n- two\n\n```swift\nlet x = 1\n```\n\nAfter the code.")
        let segments = MarkdownView.segments(of: blocks)

        #expect(segments.count == 3)
        if case .text(let run) = segments[0] { #expect(run.count == 4) } else { Issue.record("Expected text first") }
        if case .block(.code) = segments[1] {} else { Issue.record("Expected the code block") }
        if case .text(let run) = segments[2] { #expect(run.count == 1) } else { Issue.record("Expected text last") }
    }

    @Test func keepsTheFormatting() throws {
        let blocks = MarkdownParser.parse("Some **bold** and `code` with a [link](https://example.com).\n\n1. First")
        let text = MarkdownText.attributedString(for: blocks) { _, _ in 12 }

        #expect(text.string == "Some bold and code with a link.\n1.\tFirst")

        let bold = try #require(text.attribute(.font, at: (text.string as NSString).range(of: "bold").location, effectiveRange: nil) as? NSFont)
        #expect(bold.fontDescriptor.symbolicTraits.contains(.bold))
        let code = try #require(text.attribute(.font, at: (text.string as NSString).range(of: "code").location, effectiveRange: nil) as? NSFont)
        #expect(code.isFixedPitch)
        #expect(text.attribute(.link, at: (text.string as NSString).range(of: "link").location, effectiveRange: nil) != nil)
    }

    /// It's measured like the text it shows: narrower means taller, and a bubble hugs its text.
    @Test func measuresItsText() {
        let text = MarkdownText.plain(String(repeating: "word ", count: 60))
        let wide = SelectableText.size(of: text, width: 600)
        let narrow = SelectableText.size(of: text, width: 200)

        #expect(wide.height > 0)
        #expect(narrow.height > wide.height)
        #expect(SelectableText.size(of: MarkdownText.plain("Hi"), width: 600).width < 40)
    }
}

struct GoogleSearchModelsTests {
    /// Not every model can search with Google, so search starts with the one that last worked,
    /// then the chat's own, then the others the connection offers, quick Flash ones first.
    @Test func triesTheModelsInOrder() {
        let offered = ["gemini-3.1-pro", "gemini-3.5-flash", "gemini-4-hydrogen", "gemini-3.5-flash-lite"]

        #expect(SearchModelLists.order(own: "gemini-4-hydrogen", working: nil, offered: offered)
            == ["gemini-4-hydrogen", "gemini-3.5-flash", "gemini-3.5-flash-lite", "gemini-3.1-pro"])
        #expect(SearchModelLists.order(own: "gemini-4-hydrogen", working: "gemini-3.5-flash", offered: offered).prefix(2)
            == ["gemini-3.5-flash", "gemini-4-hydrogen"])
        #expect(SearchModelLists.order(own: "", working: nil, offered: []).isEmpty)
    }
}
