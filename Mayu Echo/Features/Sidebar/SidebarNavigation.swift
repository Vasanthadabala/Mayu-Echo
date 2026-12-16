import Foundation
import SwiftData

/// The two halves of the app. Each has its own chats and agent, and remembers what was open.
enum SidebarMode: String, CaseIterable, Identifiable {
    /// Chats that aren't in a project.
    case chat
    /// Projects, and the chats in them.
    case code

    var id: Self { self }

    var title: String {
        switch self {
        case .chat: return "Chat"
        case .code: return "Code"
        }
    }

    var systemImage: String {
        switch self {
        case .chat: return "bubble.left.and.bubble.right"
        case .code: return "chevron.left.forwardslash.chevron.right"
        }
    }

    /// Where an item is listed.
    init(for item: Item) {
        self = item.isProject || item.parentProjectPath != nil ? .code : .chat
    }
}

enum SidebarSelection: Hashable {
    /// A blank page. The chat isn't created until a message is sent, so there are never
    /// empty chats to clean up.
    ///
    /// - Parameter projectPath: In Code, the project the chat will be in. Nil for the last
    ///   one used.
    case newChat(projectPath: String?)
    /// A blank page for a chat that will be in a folder.
    case newChatInFolder(PersistentIdentifier)
    case chat(PersistentIdentifier)
    case models
}

struct SidebarPlace: Hashable {
    let mode: SidebarMode
    let selection: SidebarSelection
}

/// What's open in a window, and what was open before.
///
/// A chat or folder can be deleted after it was open, so anything that returns to an earlier
/// place is told which places are still there.
struct SidebarNavigation {
    private(set) var current: SidebarPlace
    private var lastSelections: [SidebarMode: SidebarSelection] = [:]
    private var backPlaces: [SidebarPlace] = []
    private var forwardPlaces: [SidebarPlace] = []

    private static let historyLimit = 50

    init(mode: SidebarMode = .chat) {
        current = SidebarPlace(mode: mode, selection: .newChat(projectPath: nil))
    }

    /// - Parameter mode: Nil to stay in the same one.
    mutating func open(_ selection: SidebarSelection, in mode: SidebarMode? = nil) {
        let place = SidebarPlace(mode: mode ?? current.mode, selection: selection)

        guard place != current else {
            return
        }

        backPlaces = (backPlaces + [current]).suffix(Self.historyLimit)
        forwardPlaces = []
        show(place)
    }

    /// Changes what's open without adding to the history. For example, when a blank page
    /// becomes a chat, or the open chat is deleted.
    mutating func replaceCurrent(with selection: SidebarSelection) {
        show(SidebarPlace(mode: current.mode, selection: selection))
    }

    /// Returns to the chat, or blank page, that was last open in a mode.
    mutating func switchMode(to mode: SidebarMode, where isAvailable: (SidebarPlace) -> Bool) {
        // Models keeps the mode it was opened from, so choosing that mode again leaves Models.
        guard mode != current.mode || current.selection == .models else {
            return
        }

        let last = lastSelections[mode].flatMap { selection in
            isAvailable(SidebarPlace(mode: mode, selection: selection)) ? selection : nil
        }

        open(last ?? .newChat(projectPath: nil), in: mode)
    }

    func canGoBack(where isAvailable: (SidebarPlace) -> Bool) -> Bool {
        backPlaces.contains { $0 != current && isAvailable($0) }
    }

    func canGoForward(where isAvailable: (SidebarPlace) -> Bool) -> Bool {
        forwardPlaces.contains { $0 != current && isAvailable($0) }
    }

    mutating func goBack(where isAvailable: (SidebarPlace) -> Bool) {
        if let place = Self.takeLast(from: &backPlaces, except: current, where: isAvailable) {
            forwardPlaces.append(current)
            show(place)
        }
    }

    mutating func goForward(where isAvailable: (SidebarPlace) -> Bool) {
        if let place = Self.takeLast(from: &forwardPlaces, except: current, where: isAvailable) {
            backPlaces = (backPlaces + [current]).suffix(Self.historyLimit)
            show(place)
        }
    }

    private mutating func show(_ place: SidebarPlace) {
        current = place

        // Both modes share Models, so switching returns to a chat instead.
        if place.selection != .models {
            lastSelections[place.mode] = place.selection
        }
    }

    /// Skips and removes places that are no longer there.
    private static func takeLast(
        from places: inout [SidebarPlace],
        except current: SidebarPlace,
        where isAvailable: (SidebarPlace) -> Bool
    ) -> SidebarPlace? {
        while let place = places.popLast() {
            if place != current, isAvailable(place) {
                return place
            }
        }

        return nil
    }
}
