import SwiftData
import SwiftUI

/// The main actions stay at the top and Settings at the bottom, while the chats scroll.
/// Chat lists folders and recent chats, and Code lists projects with their chats.
///
/// This isn't a `List`, so that rows can line up, and show buttons when the pointer is over
/// them. The message box takes focus whenever a chat opens, which stopped the arrow keys
/// working in a list anyway. The Chat menu has shortcuts for the previous and next chat.
struct SidebarView<Controls: View>: View {
    let items: [Item]
    /// Only used in Chat.
    let folders: [ChatFolder]
    let mode: SidebarMode
    let selection: SidebarSelection
    @ObservedObject var agentStatus: AgentStatus
    /// The keys of closed sections, folders, and projects.
    @Binding var collapsed: Set<String>
    /// The keys of long folders and projects that show all of their chats.
    @Binding var fullyShown: Set<String>
    /// In Code, the project a new chat will be in.
    let currentProject: Item?
    let select: (SidebarSelection) -> Void
    let newChat: () -> Void
    let newProjectChat: (Item) -> Void
    let search: () -> Void
    let addProject: () -> Void
    let togglePin: (Item) -> Void
    let rename: (Item, String) -> Void
    let delete: (Item) -> Void
    let folderActions: FolderActions
    /// The history buttons and the mode switch. They aren't in the toolbar, because when the
    /// sidebar is narrow, macOS moves toolbar items into a menu at the other end of the window.
    @ViewBuilder let controls: Controls

    @State private var renamingID: PersistentIdentifier?

    struct FolderActions {
        /// Creates a folder, with a chat in it if there is one.
        let create: (Item?) -> ChatFolder
        let newChat: (ChatFolder) -> Void
        let togglePin: (ChatFolder) -> Void
        let rename: (ChatFolder, String) -> Void
        let delete: (ChatFolder) -> Void
        /// Moves a chat into a folder, or out of its folder.
        let move: (PersistentIdentifier, ChatFolder?) -> Void
    }

    private var selectedID: PersistentIdentifier? {
        if case .chat(let id) = selection {
            return id
        }

        return nil
    }

    private var isNewChat: Bool {
        switch selection {
        case .newChat, .newChatInFolder: return true
        case .chat, .models: return false
        }
    }

    var body: some View {
        // Not bars on top of the list, because macOS draws a line under them even when
        // nothing is behind them.
        VStack(spacing: 0) {
            header
            list
            Hairline()
            SidebarSettingsRow()
                .padding(SidebarMetrics.edgePadding)
        }
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: SidebarMetrics.rowSpacing) {
                    ForEach(entries) { entry in
                        row(for: entry)
                    }
                }
                .padding(.horizontal, SidebarMetrics.edgePadding)
                .padding(.bottom, 12)
            }
            // Each mode starts at the top, instead of wherever the other one was scrolled to.
            .id(mode)
            .onChange(of: selectedID) {
                // It may have been opened from search, or with a shortcut.
                if let selectedID {
                    proxy.scrollTo(SidebarEntry.ID.model(selectedID))
                }
            }
            .onChange(of: renamingID) {
                // It may be a new folder that's out of sight.
                if let renamingID {
                    proxy.scrollTo(SidebarEntry.ID.model(renamingID))
                }
            }
        }
    }

    private var header: some View {
        VStack(spacing: SidebarMetrics.rowSpacing) {
            controls
                .padding(.bottom, 8)

            SidebarActionRow(
                title: "New",
                systemImage: "plus",
                keys: "⌘N",
                help: currentProject.map { "Start a chat in \($0.title)" } ?? "Start a chat",
                isSelected: isNewChat,
                action: newChat
            )

            SidebarActionRow(
                title: "Search",
                systemImage: "magnifyingglass",
                keys: "⌘K",
                help: "Search chats and projects",
                action: search
            )

            if mode == .chat {
                SidebarActionRow(
                    title: "New folder",
                    systemImage: "folder.badge.plus",
                    help: "Create a folder for your chats"
                ) {
                    createFolder()
                }
            }

            if mode == .code {
                SidebarActionRow(
                    title: "Open project",
                    systemImage: "folder.badge.plus",
                    help: "Choose a folder to work in",
                    action: addProject
                )
            }

            SidebarActionRow(
                title: "Models",
                systemImage: "cpu",
                help: "Add and manage models",
                isSelected: selection == .models
            ) {
                select(.models)
            }
        }
        .padding(.horizontal, SidebarMetrics.edgePadding)
        .padding(.top, 2)
        .padding(.bottom, 4)
    }

    private var entries: [SidebarEntry] {
        SidebarBuilder.entries(
            for: mode,
            from: items,
            folders: folders,
            collapsed: collapsed,
            fullyShown: fullyShown,
            selectedID: selectedID
        )
    }

    // MARK: - Rows

    @ViewBuilder
    private func row(for entry: SidebarEntry) -> some View {
        switch entry {
        case .section(let section, let isExpanded, let chats):
            SidebarSectionRow(
                title: section.title,
                isExpanded: isExpanded,
                activity: isExpanded ? nil : activity(in: chats),
                toggle: { toggle(section.key, in: $collapsed) },
                addTitle: section == .folders ? "New folder" : nil,
                add: { createFolder() },
                // Dropping a chat here takes it out of its folder.
                move: section == .recents ? { folderActions.move($0.id, nil) } : nil
            )

        case .folder(let folder, let isExpanded, let chats):
            SidebarFolderRow(
                folder: folder,
                isExpanded: isExpanded,
                activity: isExpanded ? nil : activity(in: chats),
                renamingID: $renamingID,
                toggle: { toggle(folder.sidebarKey, in: $collapsed) },
                newChat: { folderActions.newChat(folder) },
                togglePin: { folderActions.togglePin(folder) },
                rename: { folderActions.rename(folder, $0) },
                delete: { folderActions.delete(folder) },
                move: { folderActions.move($0.id, folder) }
            )

        case .project(let project, let isExpanded, let chats):
            SidebarProjectRow(
                project: project,
                isExpanded: isExpanded,
                activity: isExpanded ? nil : activity(in: chats),
                renamingID: $renamingID,
                toggle: { toggle(project.projectPath ?? "", in: $collapsed) },
                newChat: { newProjectChat(project) },
                rename: { rename(project, $0) },
                remove: { delete(project) }
            )

        case .chat(let chat, let style):
            if mode == .chat {
                chatRow(chat, style: style)
                    .draggable(DraggedChat(id: chat.persistentModelID))
            } else {
                chatRow(chat, style: style)
            }

        case .showMore(let key, let hiddenCount, let isInFolder):
            SidebarShowMoreRow(hiddenCount: hiddenCount, isInFolder: isInFolder) {
                toggle(key, in: $fullyShown)
            }

        case .noProjects:
            SidebarNote(text: "No projects yet")
                .padding(.top, SidebarMetrics.headingSpacing)

        case .noChats(_, let isInFolder):
            SidebarNote(text: "No chats yet", isInFolder: isInFolder)
        }
    }

    private func chatRow(_ chat: Item, style: SidebarChatStyle) -> some View {
        let id = chat.persistentModelID

        return SidebarChatRow(
            chat: chat,
            style: style,
            placeName: chat.isPinned ? chat.folder?.name ?? projectName(for: chat) : nil,
            folderMenu: mode == .chat ? folderMenu(for: chat) : nil,
            isSelected: selectedID == id,
            activity: agentStatus.activity(for: chat),
            renamingID: $renamingID,
            open: { select(.chat(id)) },
            togglePin: { togglePin(chat) },
            rename: { rename(chat, $0) },
            delete: { delete(chat) }
        )
    }

    private func folderMenu(for chat: Item) -> SidebarFolderMenu {
        SidebarFolderMenu(
            folders: SidebarBuilder.sortedFolders(folders),
            current: chat.folder,
            move: { folderActions.move(chat.persistentModelID, $0) },
            moveToNewFolder: { createFolder(for: chat) }
        )
    }

    /// Creates a folder, ready for the user to type its name.
    private func createFolder(for chat: Item? = nil) {
        renamingID = folderActions.create(chat).persistentModelID
    }

    /// When a section, folder, or project is closed, its chats can't show what the agent is doing.
    private func activity(in chats: [Item]) -> AgentStatus.Activity? {
        chats.lazy.compactMap(agentStatus.activity).first
    }

    private func projectName(for chat: Item) -> String? {
        chat.parentProjectPath.flatMap { path in
            items.first { $0.isProject && $0.projectPath == path }?.title
        }
    }

    private func toggle(_ key: String, in keys: Binding<Set<String>>) {
        withAnimation(.easeOut(duration: 0.15)) {
            keys.wrappedValue = keys.wrappedValue.symmetricDifference([key])
        }
    }
}
