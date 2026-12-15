import Foundation
import SwiftData
import Testing
@testable import Mayu_Echo

/// Errors from model servers, retries, and the agent's file tools at their edges.
struct RobustnessTests {
    // MARK: - Server errors

    @Test func aUsedUpQuotaIsNotWaitedOut() {
        let quota = #"{"error":{"message":"You exceeded your current quota, please check your plan and billing details.","type":"insufficient_quota","code":"insufficient_quota"}}"#
        let busy = #"{"error":{"message":"Rate limit reached for requests per minute. Try again in 2s.","type":"rate_limit_error"}}"#

        #expect(RemoteAPIEngine.isHardLimit(quota, statusCode: 429))
        #expect(RemoteAPIEngine.isHardLimit(#"{"error":{"message":"Free tier limit of 50 requests per day reached"}}"#, statusCode: 429))
        #expect(!RemoteAPIEngine.isHardLimit(busy, statusCode: 429))
        #expect(!RemoteAPIEngine.isHardLimit(quota, statusCode: 503))
    }

    @Test func theReasonSurvivesAnUnusualErrorBody() {
        // Cut off before the JSON ends, as a long body is.
        #expect(RemoteAPIEngine.explanation(in: #"{"error":{"message":"Field \"model\" is required","input":{"messages":[{"#) == "Field \"model\" is required")
        #expect(RemoteAPIEngine.explanation(in: #"{"success":false,"errors":[{"code":7003,"message":"No route for that URI"}]}"#) == "No route for that URI")
        #expect(RemoteAPIEngine.explanation(in: "upstream connect error or disconnect/reset before headers") == "upstream connect error or disconnect/reset before headers")
        #expect(RemoteAPIEngine.explanation(in: "<html><body>502 Bad Gateway</body></html>") == nil)
        #expect(RemoteAPIEngine.friendlyErrorMessage(from: "", statusCode: 502) == "The request failed (HTTP 502).")
    }

    @Test func aServerFaultMidReplyIsWorthAnotherTry() throws {
        func json(_ text: String) throws -> [String: Any] {
            try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        }

        #expect(RemoteAPIEngine.isServerFault(try json(#"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#)))
        #expect(RemoteAPIEngine.isServerFault(try json(#"{"error":{"code":502,"message":"Upstream error"}}"#)))
        #expect(!RemoteAPIEngine.isServerFault(try json(#"{"error":{"type":"invalid_request_error","message":"Bad tool"}}"#)))
    }

    @Test func aTooLongRequestIsRecognised() {
        #expect(RemoteAPIEngine.isContextOverflow("prompt is too long: 208431 tokens > 200000 maximum", statusCode: 400))
        #expect(RemoteAPIEngine.isContextOverflow("This model's maximum context length is 128000 tokens.", statusCode: 400))
        #expect(!RemoteAPIEngine.isContextOverflow("Invalid API key", statusCode: 400))
        #expect(!RemoteAPIEngine.isContextOverflow("prompt is too long", statusCode: 500))
    }

    @Test func aServerErrorIsTriedOnceMore() throws {
        let url = try #require(URL(string: "https://example.com"))

        func response(_ status: Int) throws -> HTTPURLResponse {
            try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
        }

        #expect(RemoteAPIEngine.retryDelay(for: try response(500), attempt: 0) != nil)
        #expect(RemoteAPIEngine.retryDelay(for: try response(500), attempt: 1) == nil)
        #expect(RemoteAPIEngine.retryDelay(for: try response(400), attempt: 0) == nil)
    }

    // MARK: - Retries

    @Test func failuresThatMightPassAreTriedForMinutesThenStop() throws {
        let url = try #require(URL(string: "http://localhost:1234/v1/chat/completions"))
        let refused = URLError(.cannotConnectToHost, userInfo: [NSURLErrorFailingURLErrorKey: url])
        let dropped = URLError(.networkConnectionLost)
        let busy = LLMEngineError.serverBusy("Rate limit reached for requests per minute")
        let patience = NetworkRetry.patience

        #expect(patience >= 180, "A few minutes at least")

        // Whatever went wrong, it keeps trying until nothing has got through for that long.
        for error in [refused, dropped, busy] as [Error] {
            #expect(NetworkRetry.isTransient(error))
            #expect(NetworkRetry.failure(for: error, stalledFor: patience - 1, isOnline: true) == nil)
            #expect(NetworkRetry.failure(for: error, stalledFor: patience - 1, isOnline: false) == nil)
        }

        // Then it stops, saying why, and that the work is kept.
        func message(_ error: Error, isOnline: Bool = true) -> String {
            NetworkRetry.failure(for: error, stalledFor: patience, isOnline: isOnline)?.localizedDescription ?? ""
        }

        #expect(message(refused).contains("localhost:1234"))
        #expect(message(busy).contains("Rate limit reached"))
        #expect(message(dropped).contains("kept dropping"))
        #expect(message(dropped, isOnline: false).contains("no internet"))

        for text in [message(refused), message(busy), message(dropped), message(dropped, isOnline: false)] {
            #expect(text.contains("Nothing done so far is lost."))
        }

        if case .stalled? = NetworkRetry.failure(for: busy, stalledFor: patience, isOnline: true) {} else {
            Issue.record("Expected a stalled failure")
        }
    }

    @Test func aRefusalThatMayPassIsNotTheSameAsAWrongKey() {
        for status in [408, 429, 500, 502, 503, 504, 529] {
            #expect(RemoteAPIEngine.mayPass(statusCode: status), "\(status)")
        }

        // A wrong key, a missing model or a bad request won't fix itself.
        for status in [400, 401, 403, 404, 422] {
            #expect(!RemoteAPIEngine.mayPass(statusCode: status), "\(status)")
        }
    }

    @Test func theNoticeSaysWhatWentWrong() {
        #expect(NetworkRetry.reason(for: URLError(.networkConnectionLost), isOnline: true) == "The connection dropped.")
        #expect(NetworkRetry.reason(for: URLError(.cannotConnectToHost), isOnline: true) == "Couldn’t reach the server.")
        #expect(NetworkRetry.reason(for: URLError(.cannotConnectToHost), isOnline: false) == "No internet connection.")
        #expect(NetworkRetry.reason(for: LLMEngineError.serverBusy("Too many requests"), isOnline: true) == "The server said: Too many requests.")
    }

    // MARK: - Helpers that carry on

    @Test func aHelperCarriesOnFromWhatItRead() {
        let call = ToolCallRequest(id: "c1", name: "read_file", argumentsJSON: #"{"path":"a.txt"}"#)
        let second = ToolCallRequest(id: "c2", name: "read_file", argumentsJSON: #"{"path":"b.txt"}"#)
        let start = [LLMMessage(role: .system, content: "You are a helper."), LLMMessage(role: .user, content: "Audit it.")]
        let step = [
            LLMMessage(role: .assistant, content: "", toolCalls: [call]),
            LLMMessage(role: .tool, content: "contents of a", toolCallID: "c1", toolName: "read_file")
        ]

        // A whole step is kept.
        #expect(SubAgents.resumable(start + step).count == 4)

        // A step cut short between its tools is dropped, so no call is left without a result.
        let half = [
            LLMMessage(role: .assistant, content: "", toolCalls: [call, second]),
            LLMMessage(role: .tool, content: "contents of a", toolCallID: "c1", toolName: "read_file")
        ]
        #expect(SubAgents.resumable(start + step + half).count == 4)
        #expect(SubAgents.resumable(start).count == 2)
    }

    @Test func theResultSaysWhichHelpersCanCarryOn() {
        let reports = [
            SubAgents.Report(title: "Memory leaks", status: .done, text: "Found two.", duration: 30, steps: 4),
            SubAgents.Report(title: "UI lags", status: .failed, text: "Cut short. The server kept refusing.", duration: 320, steps: 6)
        ]

        let text = SubAgents.resultText(reports, resumable: [SubAgents.key(for: "ui  LAGS")])
        #expect(text.hasPrefix("1 of 2 helper agents finished."))
        #expect(text.contains("\"UI lags\""))
        #expect(text.contains("exactly the same title"))
        #expect(!text.contains("\"Memory leaks\""))

        // The panel still reads both reports back.
        #expect(SubAgents.reports(in: text).map(\.title) == ["Memory leaks", "UI lags"])
        #expect(!SubAgents.resultText(reports).contains("exactly the same title"))
    }

    @Test @MainActor func checkpointsAreKeptByChatAndTitleAndUsedOnce() throws {
        let container = try ModelContainer(
            for: Item.self, ChatMessageRecord.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let chat = Item(timestamp: Date(), title: "Audit")
        container.mainContext.insert(chat)
        let id = chat.persistentModelID
        let checkpoint = SubAgents.Checkpoint(messages: [LLMMessage(role: .user, content: "Audit it.")], steps: 3)

        HelperCheckpoints.save(checkpoint, chat: id, title: "UI lags")
        #expect(HelperCheckpoints.take(chat: id, title: "Other") == nil)
        #expect(HelperCheckpoints.take(chat: id, title: " ui  lags ")?.steps == 3)
        #expect(HelperCheckpoints.take(chat: id, title: "UI lags") == nil)
        #expect(HelperCheckpoints.take(chat: nil, title: "UI lags") == nil)
    }

    @Test func checkingABackgroundCommandIsNotBeingStuck() {
        let poll = ToolCallRequest(id: "1", name: BackgroundCommandTools.readToolName, argumentsJSON: #"{"id":"bg1"}"#)
        let read = ToolCallRequest(id: "2", name: "read_file", argumentsJSON: #"{"path":"a.txt"}"#)

        #expect(!AgentLoopGuard.isStuck((0..<5).map { _ in AgentLoopGuard.signature(of: [poll]) }))
        #expect(AgentLoopGuard.isStuck((0..<3).map { _ in AgentLoopGuard.signature(of: [read]) }))
    }

    @Test @MainActor func anEditedCommandRunsInsteadOfGoingToTheModel() {
        let commands = SlashCommandCatalog.builtIns

        #expect(ChatSessionViewModel.runsWithoutTheModel("$ git status", commands: commands))
        #expect(ChatSessionViewModel.runsWithoutTheModel("/compact", commands: commands))
        #expect(!ChatSessionViewModel.runsWithoutTheModel("What does $ mean in a shell?", commands: commands))
        #expect(!ChatSessionViewModel.runsWithoutTheModel("Fix the bug", commands: commands))
    }

    // MARK: - File tools

    @Test func pathsOutsideTheProjectAreNotMovedIntoIt() throws {
        let project = try TemporaryProject(["src/a.txt": "x"])

        for path in ["~/.zshrc", "~", "/tmp/notes.txt", "/etc/hosts"] {
            #expect(ProjectAgentTools.resolveSafePath(path, context: project.context) == nil, "\(path) was taken into the project")
        }

        // A leading slash still means the project's root.
        for path in ["/src/a.txt", "/src/new.txt", "/NewFolder-\(UUID().uuidString)/a.txt"] {
            #expect(ProjectAgentTools.resolveSafePath(path, context: project.context) != nil, "\(path) was refused")
        }
    }

    @Test func dotfilesThatBelongToTheProjectAreSeen() {
        #expect(!ProjectAgentTools.isHiddenEntry(".gitlab-ci.yml", isDirectory: false))
        #expect(!ProjectAgentTools.isHiddenEntry(".swiftlint.yml", isDirectory: false))
        #expect(!ProjectAgentTools.isHiddenEntry(".github", isDirectory: true))
        #expect(!ProjectAgentTools.isHiddenEntry("Sources", isDirectory: true))

        // Secrets, Finder's files, and tool state stay out.
        #expect(ProjectAgentTools.isHiddenEntry(".env", isDirectory: false))
        #expect(ProjectAgentTools.isHiddenEntry(".env.local", isDirectory: false))
        #expect(ProjectAgentTools.isHiddenEntry(".DS_Store", isDirectory: false))
        #expect(ProjectAgentTools.isHiddenEntry(".git", isDirectory: true))
        #expect(ProjectAgentTools.isHiddenEntry(".venv", isDirectory: true))
    }
}
