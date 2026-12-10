import Foundation

/// Something sent along with a user message: an image, a text file, or the instructions
/// behind a slash command. The bytes are captured when attached, so it still works after the
/// original file moves, or when the app's sandbox no longer has access to it.
nonisolated struct MessageAttachment: Identifiable, Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable {
        case image
        case text
        /// The expanded prompt behind a `/command`. The user's own text stays readable in
        /// the transcript while the model still receives the full instructions.
        case command
        /// A document the agent made with `create_document`, like a PDF. It stays in the chat
        /// and isn't sent back to the model.
        case document
    }

    let id: UUID
    let kind: Kind
    let name: String
    let mimeType: String
    let data: Data

    init(id: UUID = UUID(), kind: Kind, name: String, mimeType: String, data: Data) {
        self.id = id
        self.kind = kind
        self.name = name
        self.mimeType = mimeType
        self.data = data
    }

    static func text(name: String, content: String) -> MessageAttachment {
        MessageAttachment(kind: .text, name: name, mimeType: "text/plain", data: Data(content.utf8))
    }

    static func command(name: String, instructions: String) -> MessageAttachment {
        MessageAttachment(kind: .command, name: name, mimeType: "text/plain", data: Data(instructions.utf8))
    }

    var textContent: String? {
        kind == .image || kind == .document ? nil : String(data: data, encoding: .utf8)
    }

    var base64: String {
        data.base64EncodedString()
    }
}
