import Foundation
import Testing
@testable import Mayu_Echo

struct ActivityLayoutTests {
    private struct Frame {
        let description: String
        let items: [TranscriptItem]
        let layout: ActivityLayout?
    }

    private func layout(
        of items: [TranscriptItem],
        isExpanded: Bool = false,
        pending: Set<String> = []
    ) -> ActivityLayout? {
        guard case .activity(let group)? = items.last else {
            return nil
        }

        return ActivityLayout(group: group, isActive: true, isExpanded: isExpanded, pendingApprovalIDs: pending)
    }

    /// Everything the conversation shows while the agent reads files one at a time.
    private func run(steps: Int) -> [Frame] {
        var messages = [LLMMessage(role: .user, content: "Go")]
        var frames: [Frame] = []

        func record(_ description: String) {
            let items = TranscriptBuilder.items(from: messages, isGenerating: true)
            frames.append(Frame(description: description, items: items, layout: layout(of: items)))
        }

        for step in 1...steps {
            let name = step.isMultiple(of: 3) ? "search_files" : "read_file"
            messages.append(LLMMessage(role: .assistant, content: ""))
            record("thinking before step \(step)")

            messages[messages.count - 1].reasoning = "Hidden."
            record("still thinking before step \(step)")

            messages[messages.count - 1].toolCalls = [
                ToolCallRequest(id: "\(step)", name: name, argumentsJSON: #"{"path":"\#(step).swift"}"#)
            ]
            record("step \(step) running")

            messages.append(LLMMessage(role: .tool, content: "Done", toolCallID: "\(step)"))
            record("step \(step) finished")
        }

        return frames
    }

    @Test func theSummaryNeverComesAndGoes() throws {
        let frames = run(steps: 12).drop { $0.layout == nil }
        var hadSummary = false

        for frame in frames {
            let layout = try #require(frame.layout, "The steps weren't last: \(frame.description)")
            #expect(layout.hasSummary || !hadSummary, "The summary disappeared: \(frame.description)")
            hadSummary = hadSummary || layout.hasSummary

            // There's always one row that says what's happening, and nothing else changes.
            if layout.hasSummary {
                #expect(layout.steps.isEmpty, "Steps appeared under the summary: \(frame.description)")
                #expect(layout.current != nil, "Nothing said what's happening: \(frame.description)")
            }
        }

        #expect(hadSummary)
    }

    @Test func theSameBlocksStayOnScreen() {
        let frames = run(steps: 12).drop { $0.layout == nil }
        // If an ID changed, SwiftUI would remove that block and make a new one.
        #expect(Set(frames.map { $0.items.map(\.id) }).count == 1)
    }

    @Test func theNumbersOnlyGoUp() {
        let summaries = run(steps: 12).compactMap { frame -> String? in
            guard case .activity(let group)? = frame.items.last else {
                return nil
            }
            return group.summary
        }
        let reads = summaries.compactMap { $0.firstMatch(of: #/Read (\d+)/#).flatMap { Int($0.1) } }

        #expect(reads == reads.sorted())
        #expect(summaries.last == "Read 8 files, searched 4 times")
    }

    @Test func showsWhatIsHappeningNow() throws {
        func current(_ description: String) -> ActivityLayout.Current? {
            run(steps: 6).first { $0.description == description }?.layout?.current
        }

        #expect(current("step 6 finished") == .thinking)
        #expect(current("thinking before step 6") == .thinking)

        guard case .step(let step)? = current("step 6 running") else {
            Issue.record("It should show step 6")
            return
        }
        #expect(step.id == "6")
        // A short list already shows the running step.
        #expect(current("step 2 running") == nil)
        #expect(current("step 2 finished") == .thinking)
    }

    private func group(_ results: [String?]) -> ActivityGroup {
        ActivityGroup(id: "g", steps: results.enumerated().map { index, result in
            ActivityStep(
                call: ToolCallRequest(id: "\(index)", name: "run_terminal_command", argumentsJSON: "{}"),
                result: result.map { LLMMessage(role: .tool, content: $0, toolCallID: "\(index)") }
            )
        })
    }

    @Test func failuresStayVisibleAndEveryStepCanBeShown() {
        let finished: String? = "Terminal command finished with exit code 0 in 1s."
        let group = group([finished, "Error: broken", finished, finished, finished, nil])

        func ids(isActive: Bool, isExpanded: Bool = false) -> [String] {
            ActivityLayout(group: group, isActive: isActive, isExpanded: isExpanded, pendingApprovalIDs: []).steps.map(\.id)
        }

        #expect(ids(isActive: true) == ["1"])
        #expect(ids(isActive: true, isExpanded: true) == ["0", "1", "2", "3", "4", "5"])
        // The agent stopped before the last step finished, so that's worth showing.
        #expect(ids(isActive: false) == ["1", "5"])
    }

    @Test func doesNotSayItIsThinkingWhileWaitingForApproval() {
        let finished: String? = "Terminal command finished with exit code 0 in 1s."
        let layout = ActivityLayout(
            group: group([finished, finished, finished, finished, nil]),
            isActive: true, isExpanded: false, pendingApprovalIDs: ["4"]
        )
        #expect(layout.current == nil)
        #expect(layout.steps.isEmpty, "It has its own card")
    }

    @Test func aReplyAfterTheStepsIsShown() {
        let step = run(steps: 1).last
        var messages = [
            LLMMessage(role: .user, content: "Go"),
            LLMMessage(role: .assistant, content: "", toolCalls: [ToolCallRequest(id: "1", name: "read_file", argumentsJSON: "{}")]),
            LLMMessage(role: .tool, content: "Done", toolCallID: "1"),
            LLMMessage(role: .assistant, content: "")
        ]
        #expect(step != nil)
        #expect(TranscriptBuilder.items(from: messages, isGenerating: true).count == 2)

        messages[3].content = "Here's what I found."
        #expect(TranscriptBuilder.items(from: messages, isGenerating: true).count == 3)

        // With no steps before it, the empty reply is what says it's thinking.
        let first = [LLMMessage(role: .user, content: "Go"), LLMMessage(role: .assistant, content: "")]
        #expect(TranscriptBuilder.items(from: first, isGenerating: true).count == 2)
    }
}
