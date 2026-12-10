import Foundation
import SwiftData

/// A folder for organizing chats in Chat. Unlike a project in Code, it isn't a folder on the
/// Mac, and the agent doesn't know about it.
///
/// It's separate from `Item` because much of the app treats any item that isn't a project as
/// a chat.
@Model
final class ChatFolder {
    /// Stays the same between launches, so a window can remember whether the folder is open.
    var uuid: UUID = UUID()
    var name: String = "New folder"
    var isPinned: Bool = false
    /// Deleting a folder from the sidebar deletes its chats too (see `ChatView`). The rule
    /// only matters for a folder deleted some other way: its chats are kept.
    @Relationship(deleteRule: .nullify, inverse: \Item.folder)
    var chats: [Item] = []

    init(name: String) {
        self.name = name
    }
}
