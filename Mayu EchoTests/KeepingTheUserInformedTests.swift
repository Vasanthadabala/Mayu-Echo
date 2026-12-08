import Foundation
import Testing
@testable import Mayu_Echo

/// The agent says what it's doing as Claude does: a one-line plan with its task list, what
/// each helper covers, and what's happening in the step it's on.
struct KeepingTheUserInformedTests {
    private func update(_ json: String) -> LLMMessage {
        LLMMessage(role: .assistant, content: "", toolCalls: [
            ToolCallRequest(id: UUID().uuidString, name: AgentTodoList.toolName, argumentsJSON: json)
        ])
    }

    @Test func theListKeepsItsPlanThroughLaterUpdates() {
        let first = update(#"{"summary":" I'll map the code, scan it, and report. ","todos":[{"content":"Map","status":"in_progress"}]}"#)
        let later = update(#"{"todos":[{"content":"Map","status":"completed"},{"content":"Scan","status":"in_progress"}]}"#)

        #expect(AgentTodoList.latestSummary(in: [first]) == "I'll map the code, scan it, and report.")
        #expect(AgentTodoList.latestSummary(in: [first, later]) == "I'll map the code, scan it, and report.")
    }

    @Test func aNewRequestDoesntReuseAnOldPlan() {
        let old = update(#"{"summary":"An old plan","todos":[{"content":"Old","status":"completed"}]}"#)
        let request = LLMMessage(role: .user, content: "Now something else")
        let new = update(#"{"todos":[{"content":"New","status":"in_progress"}]}"#)

        #expect(AgentTodoList.latestSummary(in: [old, request, new]) == nil)
        // Until there's a new list, the old one is still the current one.
        #expect(AgentTodoList.latestSummary(in: [old, request]) == "An old plan")
    }

    @Test func aBlankPlanIsNoPlan() {
        #expect(AgentTodoList.summary(argumentsJSON: #"{"summary":"  ","todos":[]}"#) == nil)
        #expect(AgentTodoList.summary(argumentsJSON: "not json") == nil)
    }

    @Test func theStepSaysHowManyHelpersAreStillWorking() {
        let start = Date()
        var done = SubAgentStatus(id: "1", title: "One", startedAt: start)
        done.report = SubAgents.Report(title: "One", status: .done, text: "ok", duration: 1, steps: 1)
        let working = SubAgentStatus(id: "2", title: "Two", startedAt: start)
        let alsoWorking = SubAgentStatus(id: "3", title: "Three", startedAt: start)

        #expect(TranscriptView.stepProgress(helpers: []) == nil)
        #expect(TranscriptView.stepProgress(helpers: [done]) == nil)
        #expect(TranscriptView.stepProgress(helpers: [done, working]) == "1 helper agent working")
        #expect(TranscriptView.stepProgress(helpers: [done, working, alsoWorking]) == "2 helper agents working")
    }

    @Test(arguments: [AgentToolAccess.readOnly, .full])
    func agentsAreToldToKeepTheUserInformed(access: AgentToolAccess) throws {
        let project = try TemporaryProject(["a.swift": "let a = 1\n"])
        let messages = ProjectContextBuilder.requestMessages(
            chatMessages: [LLMMessage(role: .user, content: "Find the bugs")],
            projectPath: project.context.rootPath,
            bookmarkData: nil,
            projectTokenLimit: 8_000,
            inputTokenBudget: 32_000,
            instructions: PromptInstructions(toolAccess: access, canRunAgents: true)
        )
        let prompt = try #require(messages.first { $0.role == .system }).content

        #expect(prompt.contains("# Keeping the user informed"))
        #expect(prompt.contains("one-sentence summary of the whole plan"))
        // What each helper covers, before they start.
        #expect(prompt.contains("a short numbered list with what each helper covers"))
    }

    @Test func theToolOffersThePlan() throws {
        let schemas = ProjectAgentTools.toolSchemas(for: .readOnly, images: false, web: false, agents: false)
        let todos = try #require(schemas.compactMap { $0["function"] as? [String: Any] ?? $0 }.first { $0["name"] as? String == AgentTodoList.toolName })
        let properties = (todos["parameters"] as? [String: Any])?["properties"] as? [String: Any]

        #expect(properties?["summary"] != nil)
    }
}
