import Foundation
import SwiftData

/// A part of the sidebar that can be closed. Projects and folders can be closed too.
enum SidebarSection: String {
    case pinned
    case folders
    case recents

    var title: String {
        switch self {
        case .pinned: return "Pinned"
        case .folders: return "Folders"
        case .recents: return "Recents"
        }
    }

    /// How a closed section is saved, alongside closed folders and the paths of closed
    /// projects. Paths start with a slash and folders with "folder:", so they can't be
    /// confused.
    var key: String { rawValue }
}

extension ChatFolder {
    /// How the sidebar remembers whether the folder is open.
    var sidebarKey: String { "folder:\(uuid.uuidString)" }
}

extension Item {
    /// Everything that has to be open for this to show in the sidebar.
    var sidebarKeys: Set<String> {
        if isPinned {
            return [SidebarSection.pinned.key]
        }

        if let path = projectPath ?? parentProjectPath {
            return [path]
        }

        if let folder {
            return [folder.sidebarKey, (folder.isPinned ? SidebarSection.pinned : .folders).key]
        }

        return [SidebarSection.recents.key]
    }
}

/// How a chat's row looks.
enum SidebarChatStyle {
    case plain
    /// Lines up with the folders around it.
    case icon
    /// Under a folder, lined up with its name.
    case inFolder
}

/// One line of the sidebar.
enum SidebarEntry: Identifiable {
    case section(SidebarSection, isExpanded: Bool, chats: [Item])
    case project(Item, isExpanded: Bool, chats: [Item])
    case folder(ChatFolder, isExpanded: Bool, chats: [Item])
    case chat(Item, SidebarChatStyle)
    /// Shows the rest of a project or folder's chats, or hides them again when none are hidden.
    ///
    /// - Parameter key: The project's path, or the folder's key.
    case showMore(key: String, hiddenCount: Int, isInFolder: Bool)
    /// Takes the place of the projects until there are some.
    case noProjects
    /// Takes the place of a project or folder's chats, or the recent chats, until there are some.
    case noChats(key: String, isInFolder: Bool)

    enum ID: Hashable {
        case section(SidebarSection)
        /// A chat, project, or folder.
        case model(PersistentIdentifier)
        case showMore(String)
        case noProjects
        case noChats(String)
    }

    var id: ID {
        switch self {
        case .section(let section, _, _): return .section(section)
        case .project(let item, _, _), .chat(let item, _): return .model(item.persistentModelID)
        case .folder(let folder, _, _): return .model(folder.persistentModelID)
        case .showMore(let key, _, _): return .showMore(key)
        case .noProjects: return .noProjects
        case .noChats(let key, _): return .noChats(key)
        }
    }
}

enum SidebarBuilder {
    /// How many chats show in a project or folder before the rest are hidden.
    static let chatLimit = 5

    /// Lays out one mode's list. Whatever is pinned comes first. Chat then lists folders and
    /// recent chats, and Code lists each project with its chats.
    ///
    /// Each chat appears once, so pinning one moves it out of its usual place.
    ///
    /// - Parameters:
    ///   - items: Every project and chat, newest first.
    ///   - collapsed: The keys of everything that's closed.
    ///   - fullyShown: The keys of projects and folders whose chats are all shown.
    ///   - selectedID: The open chat. It's never one of the chats hidden in a long list.
    static func entries(
        for mode: SidebarMode,
        from items: [Item],
        folders: [ChatFolder] = [],
        collapsed: Set<String> = [],
        fullyShown: Set<String> = [],
        selectedID: PersistentIdentifier? = nil
    ) -> [SidebarEntry] {
        let chats = items.filter { !$0.isProject && SidebarMode(for: $0) == mode }
        let pinned = chats.filter(\.isPinned)
        let unpinned = chats.filter { !$0.isPinned }

        /// The chats in a project or folder, with the rest of a long list hidden.
        func contents(_ chats: [Item], key: String, isEmpty: Bool, isInFolder: Bool) -> [SidebarEntry] {
            if isEmpty {
                return [.noChats(key: key, isInFolder: isInFolder)]
            }

            let isFullyShown = fullyShown.contains(key)
            let shown = chats.enumerated()
                .filter { isFullyShown || $0.offset < chatLimit || $0.element.persistentModelID == selectedID }
                .map(\.element)
            let hiddenCount = chats.count - shown.count
            var entries = shown.map { SidebarEntry.chat($0, isInFolder ? .inFolder : .plain) }

            if hiddenCount > 0 || (isFullyShown && chats.count > chatLimit) {
                entries.append(.showMore(key: key, hiddenCount: hiddenCount, isInFolder: isInFolder))
            }

            return entries
        }

        func section(_ section: SidebarSection, chats: [Item], contents: () -> [SidebarEntry]) -> [SidebarEntry] {
            let isExpanded = !collapsed.contains(section.key)
            return [.section(section, isExpanded: isExpanded, chats: chats)] + (isExpanded ? contents() : [])
        }

        switch mode {
        case .chat:
            let folders = sortedFolders(folders)
            let chatsByFolder = Dictionary(grouping: unpinned) { $0.folder?.persistentModelID }

            func contentsOf(_ folders: [ChatFolder]) -> [Item] {
                folders.flatMap { chatsByFolder[$0.persistentModelID] ?? [] }
            }

            func rows(for folders: [ChatFolder]) -> [SidebarEntry] {
                folders.flatMap { folder -> [SidebarEntry] in
                    let chats = chatsByFolder[folder.persistentModelID] ?? []
                    let key = folder.sidebarKey
                    let isExpanded = !collapsed.contains(key)
                    // A folder with only pinned chats isn't empty.
                    let isEmpty = chats.isEmpty && !pinned.contains { $0.folder == folder }

                    return [.folder(folder, isExpanded: isExpanded, chats: chats)]
                        + (isExpanded ? contents(chats, key: key, isEmpty: isEmpty, isInFolder: true) : [])
                }
            }

            let pinnedFolders = folders.filter(\.isPinned)
            let otherFolders = folders.filter { !$0.isPinned }
            let recents = chatsByFolder[nil] ?? []
            var entries: [SidebarEntry] = []

            if !pinned.isEmpty || !pinnedFolders.isEmpty {
                entries += section(.pinned, chats: pinned + contentsOf(pinnedFolders)) {
                    pinned.map { .chat($0, .icon) } + rows(for: pinnedFolders)
                }
            }

            if !otherFolders.isEmpty {
                entries += section(.folders, chats: contentsOf(otherFolders)) { rows(for: otherFolders) }
            }

            return entries + section(.recents, chats: recents) {
                chats.isEmpty
                    ? [.noChats(key: SidebarSection.recents.key, isInFolder: false)]
                    : recents.map { .chat($0, .plain) }
            }

        case .code:
            let projects = sortedProjects(in: items)
            // Includes pinned chats, so a project with only those doesn't claim to be empty.
            let pathsWithChats = Set(chats.map(\.parentProjectPath))
            let chatsByPath = Dictionary(grouping: unpinned, by: \.parentProjectPath)
            var entries: [SidebarEntry] = []

            if !pinned.isEmpty {
                entries += section(.pinned, chats: pinned) { pinned.map { .chat($0, .plain) } }
            }

            if projects.isEmpty {
                entries.append(.noProjects)
            }

            for project in projects {
                let path = project.projectPath ?? ""
                let chats = chatsByPath[path] ?? []
                let isExpanded = !collapsed.contains(path)

                entries.append(.project(project, isExpanded: isExpanded, chats: chats))

                if isExpanded {
                    entries += contents(chats, key: path, isEmpty: !pathsWithChats.contains(path), isInFolder: false)
                }
            }

            return entries
        }
    }

    /// By name, so projects stay where you expect them.
    static func sortedProjects(in items: [Item]) -> [Item] {
        items.filter(\.isProject).sorted {
            let order = $0.title.localizedStandardCompare($1.title)
            // Two projects can have the same name.
            return order == .orderedSame ? ($0.projectPath ?? "") < ($1.projectPath ?? "") : order == .orderedAscending
        }
    }

    /// By name, like Finder, so numbering folders puts them in order.
    static func sortedFolders(_ folders: [ChatFolder]) -> [ChatFolder] {
        folders.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.uuid.uuidString < $1.uuid.uuidString : order == .orderedAscending
        }
    }

    /// "New folder", or "New folder 2" if that's taken.
    static func newFolderName(in folders: [ChatFolder]) -> String {
        let names = Set(folders.map { $0.name.lowercased() })
        let base = "New folder"

        guard names.contains(base.lowercased()) else {
            return base
        }

        var number = 2

        while names.contains("\(base) \(number)".lowercased()) {
            number += 1
        }

        return "\(base) \(number)"
    }

    /// The chat before or after the open one, in the order the sidebar shows them.
    ///
    /// - Returns: The first chat if none is open, or nil at either end.
    static func chat(
        offsetBy offset: Int,
        from selectedID: PersistentIdentifier?,
        in entries: [SidebarEntry]
    ) -> Item? {
        let chats = entries.compactMap { entry -> Item? in
            if case .chat(let chat, _) = entry {
                return chat
            }

            return nil
        }

        guard let index = chats.firstIndex(where: { $0.persistentModelID == selectedID }) else {
            return chats.first
        }

        return chats.indices.contains(index + offset) ? chats[index + offset] : nil
    }
}
