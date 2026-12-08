import Foundation

/// What a chat can do beyond writing: draw pictures and search the web.
///
/// Every connection works on its own: a chat only ever uses its own model's connection, never
/// another one's key. A Google chat draws and searches with Google, through that connection,
/// and an OpenAI chat draws with OpenAI's. No other chat draws, including chats with a model
/// on this Mac. Those, and every chat that can't search through its own connection, search
/// DuckDuckGo from this Mac, with no key at all.
nonisolated enum ChatFeatures {
    struct Choice: Equatable, Sendable {
        /// The chat's own connection, if it draws.
        var imageConnection: APIProviderConfig?
        var search: WebAccess.SearchMethod?
    }

    static func choose(
        for model: LLMModel,
        connections: [APIProviderConfig],
        isOnline: Bool,
        allowWebAccess: Bool
    ) -> Choice {
        // Both need the internet.
        guard isOnline else {
            return Choice()
        }

        let own = model.provider == .api
            ? model.apiProviderConfigID.flatMap { id in connections.first { $0.id == id } }
            : nil
        var choice = Choice()

        if let own, ImageGeneration.canDraw(with: own) {
            choice.imageConnection = own
        }

        if allowWebAccess {
            if let own, own.isGoogleGemini {
                choice.search = .google(own)
            } else {
                choice.search = .withoutKey
            }
        }

        return choice
    }
}
