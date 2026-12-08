import Foundation
import Testing
@testable import Mayu_Echo

struct ConversationFindTests {
    private let messages = [
        LLMMessage(role: .user, content: "How do I parse JSON in Swift?"),
        LLMMessage(role: .assistant, content: "<think>The user wants JSON help.</think>Use JSONDecoder."),
        LLMMessage(role: .tool, content: "json output from a tool", toolCallID: "call-1"),
        LLMMessage(role: .user, content: "And YAML?"),
        LLMMessage(role: .assistant, content: "There's no built-in YAML parser. For JSON, see above.")
    ]

    private func find(_ query: String) -> ConversationFind {
        var find = ConversationFind()
        find.isPresented = true
        find.query = query
        find.update(messages: messages)
        return find
    }

    @Test func findsMessagesWhateverTheCase() {
        let find = find("json")

        // The tool result isn't shown as text, so it isn't a match.
        #expect(find.matches == [messages[0].id, messages[1].id, messages[4].id])
    }

    @Test func startsAtTheNewestMatch() {
        let find = find("json")

        #expect(find.current == messages[4].id)
        #expect(find.countLabel == "3 of 3")
    }

    @Test func stepsGoRoundAtEitherEnd() {
        var find = find("json")

        find.step(by: -1)
        #expect(find.current == messages[1].id)

        find.step(by: -1)
        find.step(by: -1)
        #expect(find.current == messages[4].id)

        find.step(by: 1)
        #expect(find.current == messages[0].id)
    }

    @Test func theModelsThinkingIsntSearched() {
        let find = find("wants")

        #expect(find.matches.isEmpty)
        #expect(find.countLabel == "No matches")
        #expect(find.current == nil)
    }

    @Test func staysOnTheSameMessageWhenTheConversationGrows() {
        var find = find("json")
        find.step(by: -1)

        find.update(messages: messages + [LLMMessage(role: .user, content: "More JSON please")])

        #expect(find.current == messages[1].id)
        #expect(find.countLabel == "2 of 4")
    }

    @Test func nothingIsMarkedWhileItsClosed() {
        var find = find("json")
        find.isPresented = false

        #expect(find.highlight.isEmpty)
        #expect(find.current == nil)
    }

    @Test func aBlankQueryMatchesNothing() {
        let find = find("   ")

        #expect(find.matches.isEmpty)
        #expect(find.countLabel.isEmpty)

        var stepped = find
        stepped.step(by: 1)
        #expect(stepped.current == nil)
    }
}
