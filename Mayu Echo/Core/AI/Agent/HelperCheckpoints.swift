import Foundation
import SwiftData

/// What helper agents had read when they were cut short, by chat. When the agent runs a
/// helper with the same title again, it carries on from there instead of starting over.
///
/// Kept in memory, for the few chats used most recently: a conversation with everything a
/// helper read can be large. After the app quits, a helper starts again; the reports of the
/// ones that finished are in the chat either way.
enum HelperCheckpoints {
    static let maximumChats = 4

    private static var byChat: [PersistentIdentifier: [String: SubAgents.Checkpoint]] = [:]
    /// Oldest first.
    private static var recentChats: [PersistentIdentifier] = []

    static func save(_ checkpoint: SubAgents.Checkpoint, chat: PersistentIdentifier?, title: String) {
        guard let chat else {
            return
        }

        byChat[chat, default: [:]][SubAgents.key(for: title)] = checkpoint
        recentChats.removeAll { $0 == chat }
        recentChats.append(chat)

        while recentChats.count > maximumChats {
            byChat[recentChats.removeFirst()] = nil
        }
    }

    /// The checkpoint for a helper, which is then no longer kept: it's being used.
    static func take(chat: PersistentIdentifier?, title: String) -> SubAgents.Checkpoint? {
        guard let chat else {
            return nil
        }

        return byChat[chat]?.removeValue(forKey: SubAgents.key(for: title))
    }

    static func clear(chat: PersistentIdentifier?) {
        guard let chat else {
            return
        }

        byChat[chat] = nil
        recentChats.removeAll { $0 == chat }
    }
}
