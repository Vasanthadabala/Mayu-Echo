//
//  ContentView.swift
//  Mayu Echo
//
//  Created by Vasanth on 06/05/26.
//

import Combine
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// One open chat, its agent, and any unsent text.
final class AgentSession {
    /// Has its own API connection, so it can't cut off the other session's reply.
    let viewModel = ChatSessionViewModel(engine: .forSession())
    let agentStatus: AgentStatus
    let draft = ComposerDraft()

    init() {
        agentStatus = AgentStatus(following: viewModel)
    }

    /// When its window closes. A running turn holds the view model, so without this it would
    /// keep streaming, editing files and running commands with no window to show or stop it.
    isolated deinit {
        viewModel.cancel()
    }
}

/// Owns a window's two sessions, one for Chat and one for Code. Switching between them
/// doesn't stop either one.
///
/// They live here, not in the chat screen, so agents keep working while another screen is
/// open. It publishes nothing itself, so streaming a reply doesn't redraw the sidebar.
final class WindowSessions: ObservableObject {
    let chat = AgentSession()
    let code = AgentSession()

    subscript(mode: SidebarMode) -> AgentSession {
        switch mode {
        case .chat: return chat
        case .code: return code
        }
    }
}

/// A window: the sidebar, and whatever is selected in it.
struct ChatView: View {
    @Environment(\.modelContext) private var modelContext
    @StateObject private var windowCommands = WindowCommandCenter()
    @StateObject private var sessions = WindowSessions()
    @Query(sort: \Item.timestamp, order: .reverse) private var items: [Item]
    @Query private var folders: [ChatFolder]
    @State private var navigation = SidebarNavigation()
    /// These are remembered for each window.
    @SceneStorage("sidebarMode") private var savedMode = SidebarMode.chat
    @SceneStorage("lastProject") private var lastProjectPath = ""
    /// The keys of closed sections, folders, and projects, one per line.
    @SceneStorage("collapsedProjects") private var collapsedKeys = ""
    /// The keys of long folders and projects that show all of their chats.
    @State private var fullyShown: Set<String> = []
    @State private var isPickingProject = false
    @State private var isSearchPresented = false
    @State private var itemToDelete: Item?
    @State private var folderToDelete: ChatFolder?

    private var projects: [Item] {
        SidebarBuilder.sortedProjects(in: items)
    }

    private var mode: SidebarMode {
        navigation.current.mode
    }

    var body: some View {
        NavigationSplitView {
            SidebarView(
                items: items,
                folders: folders,
                mode: mode,
                selection: navigation.current.selection,
                agentStatus: sessions[mode].agentStatus,
                collapsed: collapsed,
                fullyShown: $fullyShown,
                currentProject: currentProject,
                select: { navigation.open($0) },
                newChat: startNewChat,
                newProjectChat: startNewChat,
                search: { isSearchPresented = true },
                addProject: { isPickingProject = true },
                togglePin: togglePin,
                rename: rename,
                delete: confirmDeletion,
                folderActions: .init(
                    create: createFolder,
                    newChat: { navigation.open(.newChatInFolder($0.persistentModelID), in: .chat) },
                    togglePin: togglePin,
                    rename: rename,
                    delete: confirmDeletion,
                    move: move
                ),
                controls: { sidebarControls }
            )
            .mayuSplitColumn(minWidth: 220)
            .navigationSplitViewColumnWidth(min: 220, ideal: 280, max: 400)
        } detail: {
            if navigation.current.selection == .models {
                AIModelsView()
            } else if mode == .code, projects.isEmpty {
                OpenProjectView { isPickingProject = true }
            } else {
                ChatDetailView(
                    viewModel: sessions[mode].viewModel,
                    draft: sessions[mode].draft,
                    item: selectedItem,
                    projectTitle: currentProject?.title,
                    placePicker: placePicker,
                    ensureChat: ensureChat,
                    openModels: { navigation.open(.models) }
                )
                // Each session has its own screen, so nothing from one shows in the other.
                .id(mode)
            }
        }
        .frame(minWidth: 860, minHeight: 560)
        .overlay {
            if isSearchPresented {
                SearchPaletteOverlay(
                    items: items,
                    isPresented: $isSearchPresented,
                    selectItem: open
                )
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.12), value: isSearchPresented)
        .environmentObject(windowCommands)
        .background { WindowCommandRegistrar(center: windowCommands) }
        .onReceive(windowCommands.commands, perform: handle)
        .onAppear {
            if savedMode != mode {
                navigation = SidebarNavigation(mode: savedMode)
            }
        }
        .onChange(of: mode) { savedMode = mode }
        .onChange(of: currentProject?.projectPath) { _, path in
            if mode == .code, let path {
                lastProjectPath = path
            }
        }
        .fileImporter(
            isPresented: $isPickingProject,
            allowedContentTypes: [.folder],
            onCompletion: addProject
        )
        .confirmationDialog(
            itemToDelete.map { $0.isProject ? "Remove “\($0.title)”?" : "Delete “\($0.title)”?" } ?? "",
            isPresented: Binding(
                get: { itemToDelete != nil },
                set: { if !$0 { itemToDelete = nil } }
            ),
            titleVisibility: .visible,
            presenting: itemToDelete
        ) { item in
            Button(item.isProject ? "Remove" : "Delete", role: .destructive) { delete(item) }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text(deletionMessage(for: item))
        }
        .confirmationDialog(
            folderToDelete.map { "Delete the folder “\($0.name)”?" } ?? "",
            isPresented: Binding(
                get: { folderToDelete != nil },
                set: { if !$0 { folderToDelete = nil } }
            ),
            titleVisibility: .visible,
            presenting: folderToDelete
        ) { folder in
            Button("Delete Folder", role: .destructive) { delete(folder) }
            Button("Cancel", role: .cancel) {}
        } message: { folder in
            Text(deletionMessage(for: folder))
        }
    }

    private var sidebarControls: some View {
        HStack(spacing: 8) {
            SidebarHistoryButtons(
                canGoBack: navigation.canGoBack(where: isAvailable),
                canGoForward: navigation.canGoForward(where: isAvailable),
                goBack: { navigation.goBack(where: isAvailable) },
                goForward: { navigation.goForward(where: isAvailable) }
            )

            Spacer(minLength: 0)

            SidebarModeSwitch(
                mode: mode,
                chatStatus: sessions.chat.agentStatus,
                codeStatus: sessions.code.agentStatus,
                select: switchMode
            )
        }
        // Lines the arrow up with the icons below it.
        .padding(.leading, 5)
    }

    private func handle(_ command: WindowCommand) {
        switch command {
        case .newChat:
            isSearchPresented = false
            startNewChat()
        case .search:
            isSearchPresented.toggle()
        case .showChat:
            isSearchPresented = false
            switchMode(to: .chat)
        case .showCode:
            isSearchPresented = false
            switchMode(to: .code)
        case .goBack:
            navigation.goBack(where: isAvailable)
        case .goForward:
            navigation.goForward(where: isAvailable)
        case .focusComposer, .toggleChanges, .toggleFiles:
            // These happen in the chat, so show it first.
            if navigation.current.selection == .models {
                windowCommands.saveForNextChat(command)
                navigation.open(sessionSelection)
            }
        case .previousChat:
            openChat(offsetBy: -1)
        case .nextChat:
            openChat(offsetBy: 1)
        case .stop:
            break
        }
    }

    // MARK: - Selection

    /// The open chat. In Code, a blank page uses its project instead.
    private var selectedItem: Item? {
        switch navigation.current.selection {
        case .chat(let id):
            // It may have been deleted in another window.
            return items.first { $0.persistentModelID == id } ?? currentProject
        case .newChat, .newChatInFolder:
            return currentProject
        case .models:
            return nil
        }
    }

    /// The folder a new chat will be in. Nil if it won't be in one.
    private var currentFolder: ChatFolder? {
        if case .newChatInFolder(let id) = navigation.current.selection {
            return folders.first { $0.persistentModelID == id }
        }

        return nil
    }

    /// In Code, the project that's open, or else the last one used. Nil in Chat.
    private var currentProject: Item? {
        guard mode == .code else {
            return nil
        }

        let path: String?

        switch navigation.current.selection {
        case .chat(let id):
            path = items.first { $0.persistentModelID == id }?.parentProjectPath
        case .newChat(let projectPath):
            path = projectPath
        case .newChatInFolder, .models:
            path = nil
        }

        let projects = projects
        return projects.first { $0.projectPath == path }
            ?? projects.first { $0.projectPath == lastProjectPath }
            ?? projects.first
    }

    /// What this mode's session is working on, which may not be on screen.
    private var sessionSelection: SidebarSelection {
        let item = sessions[mode].viewModel.activeChatID.flatMap { id in
            items.first { $0.persistentModelID == id }
        }

        return item.map(selection) ?? .newChat(projectPath: nil)
    }

    private func selection(for item: Item) -> SidebarSelection {
        item.isProject ? .newChat(projectPath: item.projectPath) : .chat(item.persistentModelID)
    }

    /// False for a chat or folder that's been deleted.
    private func isAvailable(_ place: SidebarPlace) -> Bool {
        switch place.selection {
        case .chat(let id): return items.contains { $0.persistentModelID == id }
        case .newChatInFolder(let id): return folders.contains { $0.persistentModelID == id }
        case .newChat, .models: return true
        }
    }

    private func switchMode(to mode: SidebarMode) {
        navigation.switchMode(to: mode, where: isAvailable)
    }

    private func open(_ item: Item) {
        reveal(item)
        navigation.open(selection(for: item), in: SidebarMode(for: item))
    }

    /// Makes sure an item can be seen in the sidebar.
    private func reveal(_ item: Item) {
        collapsed.wrappedValue.subtract(item.sidebarKeys)
    }

    /// Opens the previous or next chat in the sidebar, skipping chats it's hiding.
    private func openChat(offsetBy offset: Int) {
        var selectedID: PersistentIdentifier?

        if case .chat(let id) = navigation.current.selection {
            selectedID = id
        }

        let entries = SidebarBuilder.entries(
            for: mode,
            from: items,
            folders: folders,
            collapsed: collapsed.wrappedValue,
            fullyShown: fullyShown,
            selectedID: selectedID
        )

        if let chat = SidebarBuilder.chat(offsetBy: offset, from: selectedID, in: entries) {
            isSearchPresented = false
            navigation.open(.chat(chat.persistentModelID))
        }
    }

    private var collapsed: Binding<Set<String>> {
        Binding {
            Set(collapsedKeys.split(separator: "\n").map(String.init))
        } set: { keys in
            collapsedKeys = keys.sorted().joined(separator: "\n")
        }
    }

    // MARK: - Creating

    /// Opens a blank page. In Code, it's for the project that's open.
    private func startNewChat() {
        navigation.open(.newChat(projectPath: currentProject?.projectPath))
    }

    private func startNewChat(in project: Item) {
        navigation.open(.newChat(projectPath: project.projectPath), in: .code)
    }

    /// Lets the user choose where a new chat goes. In Chat, that's only if they started it
    /// in a folder.
    private var placePicker: PlacePicker? {
        if let currentProject {
            return PlacePicker(
                kind: "Project",
                places: projects.map { .init(id: $0.persistentModelID, title: $0.title) },
                currentID: currentProject.persistentModelID,
                select: { id in
                    if let project = projects.first(where: { $0.persistentModelID == id }) {
                        startNewChat(in: project)
                    }
                },
                openProject: { isPickingProject = true }
            )
        }

        guard let currentFolder else {
            return nil
        }

        return PlacePicker(
            kind: "Folder",
            places: SidebarBuilder.sortedFolders(folders).map { .init(id: $0.persistentModelID, title: $0.name) }
                + [.init(id: nil, title: "No folder")],
            currentID: currentFolder.persistentModelID,
            select: { id in
                navigation.replaceCurrent(with: id.map(SidebarSelection.newChatInFolder) ?? .newChat(projectPath: nil))
            }
        )
    }

    /// The chat to send a message to. If a blank page is open, it becomes a new chat.
    private func ensureChat() -> Item? {
        if let selectedItem, !selectedItem.isProject {
            return selectedItem
        }

        return createChat(in: selectedItem, folder: currentFolder)
    }

    private func createChat(in project: Item?, folder: ChatFolder?) -> Item {
        let siblings = items.filter { !$0.isProject && $0.parentProjectPath == project?.projectPath }
        let chat = Item(
            timestamp: Date(),
            title: "New chat \(siblings.count + 1)",
            parentProjectPath: project?.projectPath,
            projectBookmarkData: project?.projectBookmarkData
        )

        modelContext.insert(chat)
        chat.folder = folder
        saveContext()
        reveal(chat)
        // Going back shouldn't return to the blank page it came from.
        navigation.replaceCurrent(with: .chat(chat.persistentModelID))
        return chat
    }

    private func addProject(_ result: Result<URL, Error>) {
        guard case .success(let url) = result else {
            return
        }

        // Opening a folder that's already a project just shows it.
        if let existing = projects.first(where: { $0.projectPath == url.path }) {
            open(existing)
            return
        }

        let isAccessing = url.startAccessingSecurityScopedResource()

        defer {
            if isAccessing {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let project = Item(
            timestamp: Date(),
            title: url.lastPathComponent,
            isProject: true,
            projectPath: url.path,
            projectBookmarkData: try? url.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        )

        modelContext.insert(project)
        saveContext()
        open(project)
    }

    // MARK: - Changing

    private func rename(_ item: Item, to title: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)

        if !title.isEmpty, title != item.title {
            item.title = title
            saveContext()
        }
    }

    private func togglePin(_ chat: Item) {
        withAnimation(.easeOut(duration: 0.15)) {
            chat.isPinned.toggle()
        }

        saveContext()
    }

    // MARK: - Folders

    private func createFolder(for chat: Item?) -> ChatFolder {
        let folder = ChatFolder(name: SidebarBuilder.newFolderName(in: folders))
        modelContext.insert(folder)
        // Saving gives it its permanent ID, which the sidebar needs to rename it.
        saveContext()
        collapsed.wrappedValue.subtract([SidebarSection.folders.key, folder.sidebarKey])

        if let chat {
            move(chat.persistentModelID, to: folder)
        }

        return folder
    }

    /// Only changes where the chat is listed, so it doesn't stop its agent.
    private func move(_ chatID: PersistentIdentifier, to folder: ChatFolder?) {
        // Anything can be dropped here, including a chat that's since been deleted.
        guard let chat = items.first(where: { $0.persistentModelID == chatID }),
              !chat.isProject, SidebarMode(for: chat) == .chat else {
            return
        }

        withAnimation(.easeOut(duration: 0.15)) {
            chat.folder = folder

            // Pinned chats aren't listed in their folder, so it would look as if nothing
            // had happened.
            if folder != nil {
                chat.isPinned = false
            }

            reveal(chat)
        }

        saveContext()
    }

    private func rename(_ folder: ChatFolder, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)

        if !name.isEmpty, name != folder.name {
            folder.name = name
            saveContext()
        }
    }

    private func togglePin(_ folder: ChatFolder) {
        withAnimation(.easeOut(duration: 0.15)) {
            folder.isPinned.toggle()
            collapsed.wrappedValue.remove((folder.isPinned ? SidebarSection.pinned : .folders).key)
        }

        saveContext()
    }

    /// Asks first, unless the folder is empty and nothing would move. Ignored while already
    /// asking, so the question and its button are always about the same folder.
    private func confirmDeletion(of folder: ChatFolder) {
        guard folderToDelete == nil else {
            return
        }

        if folder.chats.isEmpty {
            delete(folder)
        } else {
            folderToDelete = folder
        }
    }

    private func deletionMessage(for folder: ChatFolder) -> String {
        let count = folder.chats.count

        return count == 1
            ? "Its chat won’t be deleted. It will move out of the folder."
            : "Its \(count) chats won’t be deleted. They’ll move out of the folder."
    }

    private func delete(_ folder: ChatFolder) {
        if navigation.current.selection == .newChatInFolder(folder.persistentModelID) {
            navigation.replaceCurrent(with: .newChat(projectPath: nil))
        }

        withAnimation(.easeOut(duration: 0.15)) {
            collapsed.wrappedValue.remove(folder.sidebarKey)
            modelContext.delete(folder)
            saveContext()
        }
    }

    // MARK: - Deleting

    private func chats(in project: Item) -> [Item] {
        items.filter { !$0.isProject && $0.parentProjectPath == project.projectPath }
    }

    private func deletionMessage(for item: Item) -> String {
        guard item.isProject else {
            return "This deletes the chat and all its messages. You can't undo this."
        }

        let count = chats(in: item).count
        let keepsFiles = "The folder and its files stay on your Mac."

        return count == 0
            ? keepsFiles
            : "This also deletes its \(count) chat\(count == 1 ? "" : "s"), which you can't undo. \(keepsFiles)"
    }

    /// Asks before deleting. A second request is ignored while the first is still being
    /// asked about: macOS updates an open dialog's buttons but not its title, so the
    /// question could name one item and the button delete another.
    private func confirmDeletion(of item: Item) {
        if itemToDelete == nil {
            itemToDelete = item
        }
    }

    private func delete(_ item: Item) {
        let deleted = [item] + (item.isProject ? chats(in: item) : [])
        let deletedIDs = Set(deleted.map(\.persistentModelID))

        // Stop first, so the agent can't keep writing to a chat that's being deleted. It
        // may not be the mode that's open.
        for session in [sessions.chat, sessions.code] {
            if let activeID = session.viewModel.activeChatID, deletedIDs.contains(activeID) {
                session.viewModel.configure(item: nil, modelContext: modelContext)
            }
        }

        if navigation.current.selection != .models,
           let selectedItem, deletedIDs.contains(selectedItem.persistentModelID) {
            // After deleting a chat, stay in its project.
            let path = item.isProject ? nil : item.parentProjectPath
            navigation.replaceCurrent(with: .newChat(projectPath: path))
        }

        deleted.forEach(modelContext.delete)
        saveContext()
    }

    private func saveContext() {
        do {
            try modelContext.save()
        } catch {
            assertionFailure("Failed to save sidebar changes: \(error.localizedDescription)")
        }
    }
}
