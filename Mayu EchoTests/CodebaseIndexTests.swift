import Foundation
import Testing
@testable import Mayu_Echo

struct CodebaseIndexTests {
    private func search(_ query: String, in project: TemporaryProject) -> String {
        if case .text(let text) = ProjectAgentTools.execute(
            name: "semantic_search",
            argumentsJSON: #"{"query": "\#(query)"}"#,
            toolCallID: "1",
            context: project.context,
            access: .readOnly
        ) {
            return text
        }

        Issue.record("Expected text")
        return ""
    }

    private var project: TemporaryProject {
        get throws {
            try TemporaryProject([
                "Sources/Security/KeychainStore.swift": """
                import Security

                /// Saves API keys and tokens in the user's keychain, never in a file.
                enum KeychainStore {
                    static func saveSecret(_ value: String, forAccount account: String) {
                        let query = [kSecClass: kSecClassGenericPassword, kSecAttrAccount: account]
                        SecItemAdd(query as CFDictionary, nil)
                    }
                }
                """,
                "Sources/Chat/ChatHistory.swift": """
                /// Writes each conversation to the database so chats survive a restart.
                final class ChatHistory {
                    func persistConversation(_ messages: [String]) {
                        database.insert(messages)
                    }
                }
                """,
                "Sources/UI/ColorTheme.swift": """
                /// The app's colours in light and dark appearance.
                enum ColorTheme {
                    static let accent = "blue"
                }
                """
            ])
        }
    }

    @Test func splitsIdentifiersIntoWords() {
        #expect(CodebaseIndex.words(in: "saveChatMessages(save_chat_messages) URLSession") == ["save", "chat", "messages", "save", "chat", "messages", "urlsession"])
    }

    @Test func findsCodeByWhatItDoes() throws {
        let project = try project
        let result = search("where are api keys stored", in: project)

        #expect(result.hasPrefix("3 sections") || result.contains("sections for"))
        // The keychain file is the best match, though "stored" appears nowhere in it.
        let firstResult = result.components(separatedBy: "\n\n").dropFirst().first ?? ""
        #expect(firstResult.hasPrefix("Sources/Security/KeychainStore.swift:1-"))
    }

    @Test func findsByNamesSplitIntoWords() throws {
        let project = try project
        let result = search("persist conversation", in: project)
        let firstResult = result.components(separatedBy: "\n\n").dropFirst().first ?? ""

        #expect(firstResult.hasPrefix("Sources/Chat/ChatHistory.swift"))
    }

    @Test func seesChangesSinceTheLastSearch() throws {
        let project = try project
        _ = search("colours", in: project)

        project.write("Sources/Payments/Invoice.swift", "/// Charges the customer's card and emails a receipt.\nstruct InvoiceCharger {}\n")
        let result = search("charge card receipt", in: project)
        let firstResult = result.components(separatedBy: "\n\n").dropFirst().first ?? ""

        #expect(firstResult.hasPrefix("Sources/Payments/Invoice.swift"))
    }

    @Test func isOfferedInReadOnlyModes() {
        #expect(ProjectAgentTools.isPermitted("semantic_search", access: .readOnly))
        #expect(!ProjectAgentTools.isPermitted("semantic_search", access: .none))
    }
}
