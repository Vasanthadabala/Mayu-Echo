import Foundation
import Testing
@testable import Mayu_Echo

/// The agent's task list sits just above what the agent is doing now.
struct TaskListPlacementTests {
    private let question = LLMMessage(role: .user, content: "Find the bugs")
    private let step = ActivityGroup(
        id: "activity-1",
        steps: [ActivityStep(call: ToolCallRequest(id: "1", name: "read_file", argumentsJSON: "{}"), result: nil)]
    )

    @Test func whileStepsRunItGoesInTheirGroup() {
        let items: [TranscriptItem] = [.message(question), .activity(step)]

        #expect(TaskListPlacement.placement(in: items, isGenerating: true) == .inGroup("activity-1"))
    }

    @Test func whileAReplyIsThinkingItGoesAboveIt() {
        let reply = LLMMessage(role: .assistant, content: "")
        let items: [TranscriptItem] = [.message(question), .activity(step), .message(reply)]

        #expect(TaskListPlacement.placement(in: items, isGenerating: true) == .before(reply.id.uuidString))
    }

    @Test func onceTheReplyHasWordsItGoesAboveTheWorkingRow() {
        let reply = LLMMessage(role: .assistant, content: "I'll split the scan across six helpers.")
        let items: [TranscriptItem] = [.message(question), .activity(step), .message(reply)]

        #expect(WorkingRow.isShown(after: items, isGenerating: true, isWaitingForUser: false))
        #expect(TaskListPlacement.placement(in: items, isGenerating: true) == .after(reply.id.uuidString))
    }

    @Test func theWorkingRowFillsOnlyTheGaps() {
        let thinking = LLMMessage(role: .assistant, content: "<think>Planning</think>\n\n")
        let reply = LLMMessage(role: .assistant, content: "Mapping the project.")

        // "Thinking" or a running step already says so.
        #expect(!WorkingRow.isShown(after: [.message(question), .message(thinking)], isGenerating: true, isWaitingForUser: false))
        #expect(!WorkingRow.isShown(after: [.message(question), .activity(step)], isGenerating: true, isWaitingForUser: false))
        // A message sent while the agent works, before it picks it up.
        #expect(WorkingRow.isShown(after: [.message(reply), .message(question)], isGenerating: true, isWaitingForUser: false))
        // Waiting for the user, or done.
        #expect(!WorkingRow.isShown(after: [.message(question), .message(reply)], isGenerating: true, isWaitingForUser: true))
        #expect(!WorkingRow.isShown(after: [.message(question), .message(reply)], isGenerating: false, isWaitingForUser: false))
    }

    @Test func onceTheAgentStopsItGoesAtTheEnd() {
        let reply = LLMMessage(role: .assistant, content: "Stopped partway")
        let items: [TranscriptItem] = [.message(question), .activity(step), .message(reply)]

        #expect(TaskListPlacement.placement(in: items, isGenerating: false) == .after(reply.id.uuidString))
        #expect(TaskListPlacement.placement(in: [.message(question), .activity(step)], isGenerating: false) == .after("activity-1"))
    }

    @Test func aMessageFromTheUserIsntWhatTheAgentIsDoing() {
        // Just sent, before the reply has started.
        #expect(TaskListPlacement.placement(in: [.message(question)], isGenerating: true) == .after(question.id.uuidString))
    }

    @Test func anEmptyConversationHasNowhereToPutIt() {
        #expect(TaskListPlacement.placement(in: [], isGenerating: true) == nil)
    }
}

/// Which check marks draw themselves.
@MainActor
struct UnfinishedStepsTests {
    private func step(_ status: AgentTodo.Status) -> AgentTodo {
        AgentTodo(id: 0, content: "Run the tests", status: status)
    }

    @Test func aStepThatFinishesWhileShownDrawsItsCheck() {
        let steps = UnfinishedSteps()
        steps.note(step(.inProgress))
        #expect(steps.hasJustFinished(step(.completed)))

        // Once is enough: it's done from then on, even if the list moves.
        steps.note(step(.completed))
        #expect(!steps.hasJustFinished(step(.completed)))
    }

    @Test func aStepThatWasDoneWhenTheChatOpenedDoesNot() {
        #expect(!UnfinishedSteps().hasJustFinished(step(.completed)))
    }

    @Test func anUnfinishedStepHasNoCheckToDraw() {
        let steps = UnfinishedSteps()
        steps.note(step(.pending))
        #expect(!steps.hasJustFinished(step(.inProgress)))
    }
}
