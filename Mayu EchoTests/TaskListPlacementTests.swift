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

    @Test func whileAReplyIsWrittenItGoesAboveIt() {
        let reply = LLMMessage(role: .assistant, content: "Here's what I found")
        let items: [TranscriptItem] = [.message(question), .activity(step), .message(reply)]

        #expect(TaskListPlacement.placement(in: items, isGenerating: true) == .before(reply.id.uuidString))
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
