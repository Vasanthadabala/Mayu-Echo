import Foundation
import Testing
@testable import Mayu_Echo

struct UserQuestionsTests {
    @Test func readsAQuestionAndItsChoices() throws {
        let question = try #require(UserQuestions.parse(argumentsJSON: #"""
        {"question": " Which way? ", "options": [{"label": "Fast", "description": "Less careful"}, "Careful", {"label": "Fast"}, {"label": " "}], "multi_select": true}
        """#))

        #expect(question.text == "Which way?")
        #expect(question.options.map(\.label) == ["Fast", "Careful"])
        #expect(question.options.first?.detail == "Less careful")
        #expect(question.allowsSeveral)
    }

    @Test func needsAQuestionAndTwoChoices() {
        #expect(UserQuestions.parse(argumentsJSON: #"{"question": "Which?", "options": ["Only one"]}"#) == nil)
        #expect(UserQuestions.parse(argumentsJSON: #"{"options": ["A", "B"]}"#) == nil)
        #expect(UserQuestions.parse(argumentsJSON: "nope") == nil)
    }

    @Test func tellsTheModelWhatTheUserSaid() {
        #expect(UserQuestions.answerText(choices: ["A"], note: "") == "The user chose: A")
        #expect(UserQuestions.answerText(choices: ["A", "B"], note: " soon ") == "The user chose: A; B\nThey added: soon")
        #expect(UserQuestions.answerText(choices: [], note: "Neither") == "The user answered: Neither")
        #expect(UserQuestions.answerText(choices: [], note: "  ") == UserQuestions.skippedText)
    }

    @Test func isOfferedLikeAnyOtherTool() {
        let schemas = ProjectAgentTools.anthropicToolSchemas(for: .readOnly, external: [UserQuestions.spec])
        let tool = schemas.first { $0["name"] as? String == UserQuestions.toolName }
        let input = tool?["input_schema"] as? [String: Any]

        #expect((input?["required"] as? [String]) == ["question", "options"])
        #expect(ToolCallSummary(call: ToolCallRequest(id: "1", name: UserQuestions.toolName, argumentsJSON: #"{"question":"Tabs or spaces?","options":["Tabs","Spaces"]}"#)).title == "Asked: Tabs or spaces?")
    }
}
