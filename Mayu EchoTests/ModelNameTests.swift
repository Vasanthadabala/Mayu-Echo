import Foundation
import Testing
@testable import Mayu_Echo

/// Models used to say they were "Mayu Echo", because that's what the app told them.
struct ModelNameTests {
    private func systemPrompt(
        projectPath: String? = nil,
        access: AgentToolAccess = .none,
        mode: AgentMode = .manual,
        modelName: String = "vendor/model-1"
    ) throws -> String {
        let messages = ProjectContextBuilder.requestMessages(
            chatMessages: [LLMMessage(role: .user, content: "What's your model name?")],
            projectPath: projectPath,
            bookmarkData: nil,
            projectTokenLimit: 8_000,
            inputTokenBudget: 32_000,
            instructions: PromptInstructions(modelName: modelName, mode: mode, toolAccess: access)
        )
        let systemMessages = messages.filter { $0.role == .system }
        #expect(systemMessages.count == 1)
        return try #require(systemMessages.first).content
    }

    private func expectRealName(_ prompt: String, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(prompt.contains("You are the model `vendor/model-1`"), sourceLocation: sourceLocation)
        #expect(!prompt.contains("You are Mayu Echo"), sourceLocation: sourceLocation)
    }

    @Test func plainChatsKnowTheModel() throws {
        expectRealName(try systemPrompt())
    }

    /// The date, how to answer well, the user's language, and how thorough to be.
    @Test func plainChatsKnowHowToAnswer() throws {
        let date = try #require(Calendar(identifier: .gregorian).date(
            from: DateComponents(timeZone: .current, year: 2026, month: 12, day: 4, hour: 12)
        ))
        let medium = ProjectContextBuilder.chatSystemInstruction(intelligence: .medium, date: date)

        #expect(medium.contains("Today is Friday, December 4, 2026."))
        #expect(medium.contains("Never invent facts"))
        #expect(medium.contains("Reply in the language the user writes in"))
        #expect(!medium.contains("Keep answers short"))
        #expect(ProjectContextBuilder.chatSystemInstruction(intelligence: .low, date: date)
            .hasSuffix("Keep answers short and to the point."))
        #expect(ProjectContextBuilder.chatSystemInstruction(intelligence: .max, date: date)
            .contains("as thorough and careful as you can"))
        #expect(try systemPrompt().contains("How to give a good answer"))
    }

    @Test(arguments: [
        (AgentToolAccess.none, AgentMode.manual), (.readOnly, .ask), (.readOnly, .plan), (.full, .manual)
    ])
    func projectChatsKnowTheModel(access: AgentToolAccess, mode: AgentMode) throws {
        let project = try TemporaryProject(["a.txt": "A"])
        let prompt = try systemPrompt(projectPath: project.root.path, access: access, mode: mode)
        expectRealName(prompt)
        #expect(prompt.contains("a.txt"))
    }

    @Test func chatsKnowTheModelWhenTheProjectCannotBeRead() throws {
        let project = try TemporaryProject(["a.txt": "A"])
        let folder = project.root.path
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }

        let prompt = try systemPrompt(projectPath: folder, access: .full)
        #expect(prompt.contains("could not read the folder"))
        expectRealName(prompt)
    }

    @Test func localToolsDoNotRenameTheModel() {
        let prepared = LocalToolProtocol.prepare([LLMMessage(role: .user, content: "Hi")], access: .full)
        #expect(prepared.first?.role == .system)
        #expect(prepared.first?.content.contains("You are Mayu Echo") == false)
    }

    @Test func saysNothingWithoutAName() throws {
        #expect(!(try systemPrompt(modelName: "")).contains("You are the model"))
    }

    /// A connection's name could be anything, including something private.
    @Test func apiModelsUseTheirIDInsteadOfTheConnectionName() {
        let api = LLMModel(
            id: "1", displayName: "Secret client", provider: .api, repository: "nvidia/nemotron:free"
        )
        let local = LLMModel(
            id: "2", displayName: "Qwen2.5 Coder 7B", provider: .mlx, repository: "mlx-community/Qwen2.5-Coder-7B"
        )
        #expect(PromptInstructions.name(of: api) == "nvidia/nemotron:free")
        #expect(PromptInstructions.name(of: local) == "Qwen2.5 Coder 7B")
    }
}
