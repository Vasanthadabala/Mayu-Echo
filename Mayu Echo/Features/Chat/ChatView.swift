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

/// One chat, its agent, and any unsent text. Every window the chat is open in shows this one.
final class AgentSession {
    /// Has its own API connection, so it can't cut off another session's reply.
    let viewModel: ChatSessionViewModel
    let draft = ComposerDraft()

    /// - Parameter models: What another session already knows about the models, so a new
    ///   session doesn't read every model's files from disk again.
    init(models: [LLMModel]? = nil) {
        viewModel = ChatSessionViewModel(engine: .forSession(), models: models)
    }

    /// Whether dropping it would lose something: a reply being written, messages waiting to
    /// be sent, text the user hasn't sent, an error with a way to carry on from it, or a
    /// command the agent left running in the background, like a dev server, which would stop
    /// with it.
    var hasWork: Bool {
        viewModel.isGenerating || !viewModel.queuedPrompts.isEmpty || !draft.isEmpty
            || viewModel.turnError != nil
            || viewModel.backgroundCommands.contains(where: \.isRunning)
    }

    /// When the last window that has it drops it or closes. A running turn holds the view
    /// model, so without this it would keep streaming, editing files and running commands with
    /// nothing to show or stop it. Open windows only drop idle sessions.
    isolated deinit {
        viewModel.cancel()
        viewModel.stopAllBackgroundCommands()
    }
}

/// A window's agents. Each chat that's open, or still has work, has its own session, so a
/// reply keeps going while another chat, screen, or side of the sidebar is shown. A reply
/// ends only when the user stops it, deletes its chat, or closes the last window that has it.
///
/// Windows with the same chat share its session, so they show the same conversation and only
/// one agent works in it. The session ends when none of them has it any more. Blank pages
/// aren't shared, since each window can be starting a different chat.
///
/// It publishes nothing itself, so streaming a reply doesn't redraw the window.
final class WindowSessions: ObservableObject {
    /// What a session shows: a chat, or a blank page (keyed by its project in Code).
    struct Key: Hashable {
        let mode: SidebarMode
        let itemID: PersistentIdentifier?
    }

    let chatStatus = AgentStatus()
    let codeStatus = AgentStatus()
    private var sessions: [Key: AgentSession] = [:]
    /// What each side of the sidebar showed last. Kept even when idle, so switching sides
    /// comes back to the same session.
    private var shown: [SidebarMode: Key] = [:]
    private var isRemovalScheduled = false
    /// The sessions of every open window, to find the ones they share.
    private static let openWindows = NSHashTable<WindowSessions>.weakObjects()

    init() {
        Self.openWindows.add(self)
    }

    func status(for mode: SidebarMode) -> AgentStatus {
        switch mode {
        case .chat: return chatStatus
        case .code: return codeStatus
        }
    }

    /// The session for `item`, made if no window has one: a chat, a project's blank page, or
    /// nil for a blank page in Chat.
    ///
    /// Called while the window is drawn, so it never stops or drops a session right away
    /// (that saves the chat, which would redraw it again). Idle ones are dropped just after.
    func session(for item: Item?, in mode: SidebarMode) -> AgentSession {
        let key = Key(mode: mode, itemID: item?.persistentModelID)
        followChatsStartedOnBlankPages()

        if shown[mode] != key {
            shown[mode] = key
            scheduleRemovingIdleSessions()
        }

        if let session = sessions[key] {
            return session
        }

        let session = item.flatMap(sessionInAnotherWindow)
            ?? AgentSession(models: sessions.values.first?.viewModel.availableModels)
        sessions[key] = session
        status(for: mode).follow(session.viewModel)
        return session
    }

    /// The session another window has for a chat. Nil for a project, because its blank page
    /// isn't shared.
    private func sessionInAnotherWindow(for chat: Item) -> AgentSession? {
        guard !chat.isProject else {
            return nil
        }

        let id = chat.persistentModelID

        // A chat just started on a blank page is still kept as that page's until its window is
        // drawn again, so this also looks at which chat each session is in.
        return Self.openWindows.allObjects.lazy.flatMap(\.sessions).first { key, session in
            key.itemID == id || session.viewModel.activeChatID == id
        }?.value
    }

    /// The chat that the session last shown on `mode`'s side is in, if any.
    func shownChatID(in mode: SidebarMode) -> PersistentIdentifier? {
        shown[mode].flatMap { sessions[$0] }?.viewModel.activeChatID
    }

    /// Stops and drops the sessions of chats being deleted, in every window, so an agent
    /// can't keep writing to them.
    func end(chats ids: Set<PersistentIdentifier>, modelContext: ModelContext) {
        for (key, session) in Self.openWindows.allObjects.flatMap(\.sessions) {
            let isDeleted = [key.itemID, session.viewModel.activeChatID]
                .contains { $0.map(ids.contains) == true }

            if isDeleted {
                session.viewModel.configure(item: nil, modelContext: modelContext)
                Self.removeFromEveryWindow(session)
            }
        }
    }

    /// Stops and drops the sessions of chats that were deleted without `end`. Their agents
    /// would otherwise keep working with nothing to show or stop them.
    func endDeletedChats() {
        for session in sessions.values where session.viewModel.isChatDeleted {
            session.viewModel.detachFromDeletedChat()
            Self.removeFromEveryWindow(session)
        }
    }

    private static func removeFromEveryWindow(_ session: AgentSession) {
        for window in openWindows.allObjects {
            for (key, other) in window.sessions where other === session {
                window.remove(key)
            }
        }
    }

    /// What closing the window would stop: work in chats that no other window has.
    var runningWork: RunningWork {
        let elsewhere = Self.openWindows.allObjects.filter { $0 !== self }.flatMap(\.sessions.values)
        let onlyHere = sessions.values.filter { session in !elsewhere.contains { $0 === session } }
        return RunningWork(in: onlyHere.map(\.viewModel))
    }

    /// Lets go of every session as the window closes. Those another window has carry on there,
    /// and the rest stop.
    ///
    /// SwiftUI can take a while to let go of a closed window. Closing them all at once would
    /// otherwise count the first as still showing its chats, and stop them without asking.
    func close() {
        Self.openWindows.remove(self)
        sessions.keys.forEach(remove)
    }

    /// Takes an unsent message along to another project's blank page, unless one is already
    /// being written there. Only this window's pages.
    func moveDraft(from project: Item, to other: Item) {
        let from = session(for: project, in: .code).draft
        let to = session(for: other, in: .code).draft

        guard from !== to, !from.isEmpty, to.isEmpty else {
            return
        }

        to.text = from.text
        to.attachments = from.attachments
        from.text = ""
        from.attachments = []
    }

    /// Passes on the settings that say what agents may do to every session, not only the
    /// one on screen.
    func applyPermissions(from settings: AppSettings) {
        for session in sessions.values {
            session.viewModel.applyPermissions(from: settings)
        }
    }

    /// Sending on a blank page makes a chat. Its session carries on as that chat's.
    private func followChatsStartedOnBlankPages() {
        for (key, session) in sessions {
            guard let chatID = session.viewModel.activeChatID, chatID != key.itemID else {
                continue
            }

            let chatKey = Key(mode: key.mode, itemID: chatID)

            guard sessions[chatKey] == nil else {
                continue
            }

            sessions[key] = nil
            sessions[chatKey] = session

            if shown[key.mode] == key {
                shown[key.mode] = chatKey
            }
        }
    }

    private func scheduleRemovingIdleSessions() {
        guard !isRemovalScheduled else {
            return
        }

        isRemovalScheduled = true

        Task { @MainActor [weak self] in
            self?.isRemovalScheduled = false
            self?.removeIdleSessions()
        }
    }

    /// Drops sessions that aren't on screen here and have nothing left to do. A finished
    /// reply's session goes the next time another chat is opened. One that another window has
    /// stays there.
    private func removeIdleSessions() {
        let kept = Set(shown.values)

        for (key, session) in sessions where !kept.contains(key) && !session.hasWork {
            remove(key)
        }
    }

    private func remove(_ key: Key) {
        guard let session = sessions.removeValue(forKey: key) else {
            return
        }

        status(for: key.mode).stopFollowing(session.viewModel)
    }
}

/// Watches the settings that say what agents may do, and passes changes on to every session
/// in the window. Its own view, so the rest of the window isn't redrawn for other settings.
private struct PermissionSettingsObserver: View {
    @EnvironmentObject private var appSettings: AppSettings
    let sessions: WindowSessions

    private var permissions: [String] {
        [
            "\(appSettings.allowTerminalCommands)",
            "\(appSettings.allowWebAccess)",
            "\(appSettings.requireTerminalConfirmation)",
            "\(appSettings.allowParallelAgents)"
        ] + appSettings.commandAllowlist
    }

    var body: some View {
        Color.clear
            .onChange(of: permissions) { sessions.applyPermissions(from: appSettings) }
            .accessibilityHidden(true)
    }
}

extension EnvironmentValues {
    /// Settings, search or a picture is open over the window.
    @Entry var isWindowCovered = false
}

extension View {
    /// Fades a toolbar button while something covers the window. The dimming behind Settings
    /// and search is drawn under the toolbar, so without this its buttons stay bright, and
    /// clickable. Their glass is hidden by the toolbar item they're in.
    func coveredToolbarItem() -> some View {
        opacity(0.35)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// A window: the sidebar, and whatever is selected in it.
struct ChatView: View {
    @Environment(\.modelContext) private var modelContext
    @StateObject private var windowCommands = WindowCommandCenter()
    @StateObject private var sessions = WindowSessions()
    /// The window's terminals, which keep running while their panel is hidden.
    @StateObject private var terminals = TerminalSessions()
    /// What's half done in each project's panel, kept while the panel is hidden.
    @StateObject private var panelStates = ProjectPanelStates()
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
    @State private var isSettingsPresented = false
    /// A picture opened from the chat or the message box.
    @State private var viewedImage: ViewedImage?
    @State private var columnVisibility = NavigationSplitViewVisibility.all
    @AppStorage(SettingsPane.storageKey, store: AppEnvironment.defaults) private var settingsPane = SettingsPane.appearance
    @State private var itemToDelete: Item?
    @State private var folderToDelete: ChatFolder?

    private var projects: [Item] {
        SidebarBuilder.sortedProjects(in: items)
    }

    private var mode: SidebarMode {
        navigation.current.mode
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView(
                items: items,
                folders: folders,
                mode: mode,
                selection: navigation.current.selection,
                agentStatus: sessions.status(for: mode),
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
                )
            )
            // The sidebar button, the history buttons, and the mode switch share
            // the sidebar's part of the title bar with the window buttons.
            .toolbar(removing: .sidebarToggle)
            .toolbar {
                // A hidden sidebar's items would go to the overflow menu.
                if columnVisibility != .detailOnly {
                    ToolbarItem(placement: .automatic) {
                        titleBarControls
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
            }
            // Wide enough for those controls. Otherwise macOS moves them into the overflow
            // menu at the other end of the window.
            .mayuSplitColumn(minWidth: 280)
            .navigationSplitViewColumnWidth(min: 280, ideal: 290, max: 400)
        } detail: {
            detail
                // With the sidebar hidden, they move to the start of the title bar.
                .toolbar {
                    if columnVisibility == .detailOnly {
                        ToolbarItem(placement: .navigation) {
                            titleBarControls
                        }
                        .sharedBackgroundVisibility(.hidden)
                    }
                }
        }
        .frame(minWidth: 860, minHeight: 560)
        .environment(\.isWindowCovered, isSearchPresented || isSettingsPresented || viewedImage != nil)
        .overlay {
            if isSearchPresented {
                SearchPaletteOverlay(
                    items: items,
                    isPresented: $isSearchPresented,
                    selectItem: open,
                    findInChat: windowCommands.find
                )
                .transition(.opacity)
            }
        }
        .animation(.mayuQuick, value: isSearchPresented)
        .overlay {
            if isSettingsPresented {
                SettingsOverlay(
                    pane: $settingsPane,
                    isPresented: $isSettingsPresented,
                    chatCount: items.count { !$0.isProject },
                    deleteAllChats: deleteAllChats
                )
                    .transition(.opacity)
            }
        }
        .animation(.mayuSmooth, value: isSettingsPresented)
        .overlay {
            if let viewedImage {
                ImageViewerOverlay(item: viewedImage) { self.viewedImage = nil }
                    .transition(.opacity)
            }
        }
        .animation(.mayuSmooth, value: viewedImage?.id)
        .environment(\.showImage, ShowImageAction { viewedImage = $0 })
        .environment(\.showSettings, ShowSettingsAction { pane in
            if let pane {
                settingsPane = pane
            }

            isSearchPresented = false
            isSettingsPresented = true
        })
        .environmentObject(windowCommands)
        .background { windowConnections }
        .onReceive(windowCommands.commands, perform: handle)
        .onAppear {
            if savedMode != mode {
                navigation = SidebarNavigation(mode: savedMode)
            }
        }
        .onChange(of: mode) { savedMode = mode }
        // A chat may have been deleted in another window.
        .onChange(of: items.count) { sessions.endDeletedChats() }
        .background { PermissionSettingsObserver(sessions: sessions) }
        .environmentObject(terminals)
        .environmentObject(panelStates)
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
            Button(folder.chats.isEmpty ? "Delete Folder" : "Delete Folder and Chats", role: .destructive) { delete(folder) }

            if !folder.chats.isEmpty {
                Button("Delete Folder, Keep Chats") { deleteKeepingChats(folder) }
            }

            Button("Cancel", role: .cancel) {}
        } message: { folder in
            Text(deletionMessage(for: folder))
        }
    }

    /// What connects the window itself to its content: the menu bar's commands, and the
    /// question asked before closing it.
    private var windowConnections: some View {
        ZStack {
            WindowCommandRegistrar(center: windowCommands)

            WindowCloseConfirmation(
                shouldClose: { [weak sessions] in
                    sessions?.runningWork.confirmStopping(
                        title: { "Close this window while \($0)?" },
                        action: "Closing it",
                        button: "Close"
                    ) ?? true
                },
                willClose: { [weak sessions, weak terminals] in
                    sessions?.close()
                    terminals?.endAll()
                }
            )
        }
    }

    @ViewBuilder
    private var detail: some View {
        if navigation.current.selection == .models {
            AIModelsView()
        } else if mode == .code, projects.isEmpty {
            OpenProjectView { isPickingProject = true }
        } else {
            let session = sessions.session(for: selectedItem, in: mode)

            ChatDetailView(
                viewModel: session.viewModel,
                draft: session.draft,
                item: selectedItem,
                projectTitle: currentProject?.title,
                placePicker: placePicker,
                ensureChat: ensureChat,
                openModels: { navigation.open(.models) },
                branchChat: branch
            )
            // Each side has its own screen, so nothing from one shows in the other. Chats
            // on the same side share it, so a project's panel stays open between them.
            .id(mode)
        }
    }

    /// The sidebar button, back and forward, and the Chat and Code switch, in one group so
    /// macOS keeps them together beside the window buttons.
    private var titleBarControls: some View {
        HStack(spacing: 2) {
            IconButton(
                columnVisibility == .detailOnly ? "Show Sidebar (⌃⌘S)" : "Hide Sidebar (⌃⌘S)",
                systemImage: "sidebar.left",
                action: toggleSidebar
            )

            SidebarHistoryButtons(
                canGoBack: navigation.canGoBack(where: isAvailable),
                canGoForward: navigation.canGoForward(where: isAvailable),
                goBack: { navigation.goBack(where: isAvailable) },
                goForward: { navigation.goForward(where: isAvailable) }
            )

            SidebarModeSwitch(
                mode: mode,
                chatStatus: sessions.chatStatus,
                codeStatus: sessions.codeStatus,
                select: switchMode
            )
            .padding(.leading, 8)
        }
    }

    private func toggleSidebar() {
        withAnimation(.mayuSmooth) {
            columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly
        }
    }

    private func handle(_ command: WindowCommand) {
        // Settings covers the window, so anything else a shortcut does would happen unseen
        // behind it. It closes first.
        if isSettingsPresented, command != .showSettings, command != .stop {
            isSettingsPresented = false
        }

        switch command {
        case .newChat:
            isSearchPresented = false
            startNewChat()
        case .search:
            isSearchPresented.toggle()
        case .showSettings:
            isSearchPresented = false
            isSettingsPresented = true
        case .showChat:
            isSearchPresented = false
            switchMode(to: .chat)
        case .showCode:
            isSearchPresented = false
            switchMode(to: .code)
        case .toggleSidebar:
            toggleSidebar()
        case .goBack:
            navigation.goBack(where: isAvailable)
        case .goForward:
            navigation.goForward(where: isAvailable)
        case .focusComposer, .toggleChanges, .toggleFiles, .toggleDetails, .toggleTerminal:
            // These happen in the chat, so show it first.
            if navigation.current.selection == .models {
                windowCommands.saveForNextChat(command)
                navigation.open(sessionSelection)
            }
        case .previousChat:
            openChat(offsetBy: -1)
        case .nextChat:
            openChat(offsetBy: 1)
        case .stop, .find, .copyLastReply:
            // The chat on screen handles these.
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

    /// The chat this side showed last, which may not be on screen.
    private var sessionSelection: SidebarSelection {
        let item = sessions.shownChatID(in: mode).flatMap { id in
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
                        // Only the blank page has this menu, so what's written goes along.
                        if selectedItem?.isProject == true {
                            sessions.moveDraft(from: currentProject, to: project)
                        }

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

    /// A new chat beside the original, with its settings and a copy of the given messages,
    /// so the conversation can go another way without losing the first.
    private func branch(_ chat: Item, with messages: [LLMMessage]) {
        let copy = Item(
            timestamp: Date(),
            title: "\(chat.title) (branch)",
            parentProjectPath: chat.parentProjectPath,
            projectBookmarkData: chat.projectBookmarkData
        )
        copy.modelID = chat.modelID
        copy.intelligence = chat.intelligence
        copy.agentMode = chat.agentMode
        modelContext.insert(copy)
        copy.folder = chat.folder

        for message in messages {
            let record = ChatMessageRecord(message: message.withoutProviderReply, chat: copy)
            // Its own messages, so restoring or editing one never touches the original.
            record.id = UUID()
            modelContext.insert(record)
        }

        saveContext()
        open(copy)
    }

    private func addProject(_ result: Result<URL, Error>) {
        guard case .success(let url) = result else {
            return
        }

        let isAccessing = url.startAccessingSecurityScopedResource()

        defer {
            if isAccessing {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let bookmark = try? url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )

        // Opening a folder that's already a project just shows it. Its saved permission is
        // renewed, in case that one no longer works, which also checks the folder again.
        if let existing = projects.first(where: { $0.projectPath == url.path }) {
            if let bookmark {
                Item.setBookmark(bookmark, forProjectAt: url.path, in: items)
                saveContext()
            }

            open(existing)
            return
        }

        let project = Item(
            timestamp: Date(),
            title: url.lastPathComponent,
            isProject: true,
            projectPath: url.path,
            projectBookmarkData: bookmark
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
        withAnimation(.mayuSmooth) {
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

        withAnimation(.mayuSmooth) {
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
        withAnimation(.mayuSmooth) {
            folder.isPinned.toggle()
            collapsed.wrappedValue.remove((folder.isPinned ? SidebarSection.pinned : .folders).key)
        }

        saveContext()
    }

    /// Asks first, unless the folder is empty and no chat would go with it. Ignored while
    /// already asking, so the question and its button are always about the same folder.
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
            ? "Its chat can be deleted with it, or kept in Recents. Deleted chats can’t be brought back."
            : "Its \(count) chats can be deleted with it, or kept in Recents. Deleted chats can’t be brought back."
    }

    /// Deletes the folder and the chats in it.
    private func delete(_ folder: ChatFolder) {
        let chats = folder.chats
        let chatIDs = Set(chats.map(\.persistentModelID))

        // Stop first, so no agent can keep writing to a chat that's being deleted.
        sessions.end(chats: chatIDs, modelContext: modelContext)

        let isShowingIt = navigation.current.selection == .newChatInFolder(folder.persistentModelID)
            || (navigation.current.selection != .models
                && selectedItem.map { chatIDs.contains($0.persistentModelID) } == true)

        if isShowingIt {
            navigation.replaceCurrent(with: .newChat(projectPath: nil))
        }

        withAnimation(.mayuSmooth) {
            collapsed.wrappedValue.remove(folder.sidebarKey)
            chats.forEach(modelContext.delete)
            modelContext.delete(folder)
            saveContext()
        }
    }

    /// Deletes only the folder. Its chats move to Recents.
    private func deleteKeepingChats(_ folder: ChatFolder) {
        if navigation.current.selection == .newChatInFolder(folder.persistentModelID) {
            navigation.replaceCurrent(with: .newChat(projectPath: nil))
        }

        withAnimation(.mayuSmooth) {
            collapsed.wrappedValue.remove(folder.sidebarKey)
            folder.chats.forEach { $0.folder = nil }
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
            return "This deletes the chat and all its messages. You can’t undo this."
        }

        let count = chats(in: item).count
        let keepsFiles = "The folder and its files stay on your Mac."

        return count == 0
            ? keepsFiles
            : "This also deletes its \(count) chat\(count == 1 ? "" : "s"), which you can’t undo. \(keepsFiles)"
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

        // Stop first, so no agent can keep writing to a chat that's being deleted. It may be
        // working in the background, or on the other side of the sidebar.
        sessions.end(chats: deletedIDs, modelContext: modelContext)

        if item.isProject, let path = item.projectPath {
            terminals.end(projectPath: path)
            panelStates.end(projectPath: path)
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

    /// From Settings › Privacy. Projects, folders, and files stay.
    private func deleteAllChats() {
        let chats = items.filter { !$0.isProject }
        let ids = Set(chats.map(\.persistentModelID))

        // Stop first, so no agent can keep writing to a chat that's being deleted.
        sessions.end(chats: ids, modelContext: modelContext)

        if case .chat = navigation.current.selection {
            navigation.replaceCurrent(with: .newChat(projectPath: currentProject?.projectPath))
        }

        chats.forEach(modelContext.delete)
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
