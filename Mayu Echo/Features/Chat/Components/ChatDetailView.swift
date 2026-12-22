import AppKit
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Shows something that follows the message being written, without redrawing what's around it.
struct DraftObserver<Content: View>: View {
    @ObservedObject var draft: ComposerDraft
    @ViewBuilder let content: (ObservedObject<ComposerDraft>.Wrapper) -> Content

    var body: some View {
        content($draft)
    }
}

/// The chat screen: the conversation, the message box, and the project panel.
struct ChatDetailView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var appSettings: AppSettings
    @EnvironmentObject private var windowCommands: WindowCommandCenter
    @Environment(\.showSettings) private var showSettings
    @Environment(\.isWindowCovered) private var isWindowCovered
    @ObservedObject var viewModel: ChatSessionViewModel
    /// Not observed: redrawing this whole screen, panels and all, for every letter typed made
    /// typing lag. What shows the draft follows it by itself.
    let draft: ComposerDraft
    let item: Item?
    /// Can differ from the folder's name, because projects can be renamed.
    var projectTitle: String?
    /// Where a new chat can go.
    var placePicker: PlacePicker?
    /// Returns the chat to send a message to, starting one if needed.
    let ensureChat: () -> Item?
    let openModels: () -> Void
    /// Starts a new chat with this chat's messages, up to and including the given ones.
    var branchChat: ((Item, [LLMMessage]) -> Void)?

    @StateObject private var projectChanges = ProjectChangesViewModel()
    /// Nil until one is chosen, which shows the list of panels.
    @State private var panel: ProjectPanel?
    /// The panels open as tabs.
    @State private var openPanels: [ProjectPanel] = []
    @State private var isPanelShown = false
    /// Whether the project panel covers the conversation.
    @State private var isPanelExpanded = false
    /// Finished tasks cleared from this chat's Tasks. Forgotten when another chat is shown.
    @State private var clearedTaskIDs: Set<String> = []
    /// The chat's details on the right, unless the project panel is open. Shared by every
    /// window.
    @AppStorage("mayu.detailsShown.v1") private var isDetailsShown = true
    @AppStorage(AppearancePreferences.showSuggestionsKey, store: AppEnvironment.defaults) private var showsSuggestions = true
    /// An edit opened from the conversation. Shown in place of the panel's tabs.
    @State private var reviewedEdit: LLMMessage?
    @State private var focusRequest = 0
    /// Finding text in this conversation (⌘F).
    @State private var find = ConversationFind()
    @State private var findFocusRequest = 0
    @State private var checkpointPreview: CheckpointPreview?
    @State private var height: CGFloat = 800
    /// Set as a chat's first message is sent, so the message box glides down to make room
    /// for the conversation. Showing another chat doesn't glide.
    @State private var glidesToConversation = false

    // Split into steps because the compiler can't type-check one long chain of modifiers.
    var body: some View {
        dialogs(on: observers(on: screen))
    }

    private var screen: some View {
        // The details card and the project panel take turns on the right, so the
        // conversation keeps its room.
        SidePanelLayout(isPresented: isDetailsShown && !isInspectorShown, sizing: .details) {
            SidePanelLayout(isPresented: isInspectorShown, isExpanded: isPanelExpanded) {
                conversation
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } panel: {
                // SidePanelLayout builds its panel up front, shown or not. Building a hidden
                // one worked out the chat's tasks again on every streamed token.
                if isInspectorShown {
                    inspector
                }
            }
        } panel: {
            if isDetailsShown && !isInspectorShown {
                details
            }
        }
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { height = $0 }
        // For the Tasks rows that follow a command's output.
        .environment(viewModel.live)
        .mayuSplitColumn(minWidth: 400)
        .background(Color.mayuCanvas)
        .navigationTitle(item?.title ?? "New chat")
        .navigationSubtitle(subtitle)
        .toolbar { toolbarContent }
    }

    private var inspector: some View {
        let tasks = taskList

        return ProjectInspector(
            panel: $panel,
            openPanels: $openPanels,
            reviewedEdit: $reviewedEdit,
            isExpanded: $isPanelExpanded,
            projectPath: activeProjectPath,
            bookmarkData: item?.projectBookmarkData,
            changes: projectChanges,
            taskList: tasks,
            clearFinishedTasks: { clearedTaskIDs.formUnion(tasks.tasks.finished.map(\.id)) },
            undoPart: { hunk, hunks, edit in
                if let updated = viewModel.undoPart(hunk, of: hunks, in: edit) {
                    reviewedEdit = updated
                    projectChanges.refresh()
                }
            },
            generateCommitMessage: viewModel.isGenerating
                ? nil
                : { try await viewModel.generateCommitMessage(for: $0) },
            codeAssistant: viewModel.codeAssistant,
            close: { isPanelShown = false }
        )
        // Don't carry a half-written commit message into another project.
        .id(activeProjectPath)
    }

    /// The message box keeps its place in this stack whether or not the chat is empty. That
    /// way it isn't recreated, and doesn't lose focus, when the first message is sent.
    private var conversation: some View {
        let isEmpty = viewModel.messages.isEmpty

        return VStack(spacing: 0) {
            if isEmpty {
                Spacer(minLength: 20)
                ChatGreeting(
                    projectName: projectName,
                    // Only for a blank page. An empty chat already has its place.
                    placePicker: item == nil || item?.isProject == true ? placePicker : nil,
                    isModelReady: viewModel.selectedModel.isDownloaded,
                    openModels: openModels
                )
            } else {
                TranscriptView(
                    viewModel: viewModel,
                    findTarget: find.current,
                    showsFindBar: find.isPresented,
                    restore: { confirmRestore(of: $0.id) },
                    openReview: review,
                    branch: branch
                )
                // Skips redrawing the conversation when only this screen changed, such as on
                // each keystroke in the message box. It still follows the view model.
                .equatable()
                .environment(\.findHighlight, find.highlight)
                // Each chat opens at its newest message.
                .id(viewModel.activeChatID)
                .overlay(alignment: .topTrailing) {
                    if find.isPresented {
                        FindBar(find: $find, focusRequest: findFocusRequest, close: closeFind)
                            .padding(.top, 10)
                            .padding(.trailing, 18)
                            .transition(.opacity.combined(with: .offset(y: -6)))
                    }
                }
                .animation(.mayuSmooth, value: find.isPresented)
            }

            dock
                .padding(.bottom, isEmpty ? 0 : 8)

            if isEmpty {
                // Without a model, a suggestion would only lead to an error.
                if showsSuggestions, viewModel.selectedModel.isDownloaded {
                    ChatSuggestions(hasProject: activeProjectPath != nil) { prompt in
                        // Keep anything already typed, after the suggestion's opening words.
                        let typed = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)

                        if typed.isEmpty {
                            draft.text = prompt
                        } else if !typed.hasPrefix(prompt.trimmingCharacters(in: .whitespaces)) {
                            draft.text = prompt + typed
                        }

                        focusRequest += 1
                    }
                }

                Spacer(minLength: 20)
            }
        }
        .animation(glidesToConversation ? .mayuPanel : nil, value: isEmpty)
    }

    private var dock: some View {
        VStack(spacing: 10) {
            LiveEditSlot(live: viewModel.live)

            if !viewModel.pendingProposals.isEmpty {
                ApprovalList(
                    viewModel: viewModel,
                    projectPath: activeProjectPath,
                    // Leaves room for some of the conversation.
                    maxHeight: max(height * 0.5, 180)
                )
            }

            VStack(spacing: 0) {
                StatusTray(
                    viewModel: viewModel,
                    live: viewModel.live,
                    editQueuedPrompt: editQueuedPrompt
                )

                // Worked out here, once for each change to the chat, not for every letter typed.
                let breakdown = contextBreakdown
                let quickModels = appSettings.quickModels(from: viewModel.availableModels.filter(\.isDownloaded))
                let sentMessages = sentMessages

                DraftObserver(draft: draft) { bindings in
                    MessageComposer(
                        message: bindings.text,
                        attachments: bindings.attachments,
                        loadingAttachments: bindings.loadingAttachments,
                        selectedModel: Binding(get: { viewModel.selectedModel }, set: chooseModel),
                        availableModels: viewModel.availableModels,
                        quickModels: quickModels,
                        generationOptions: Binding(get: { viewModel.generationOptions }, set: chooseOptions),
                        agentMode: Binding(get: { viewModel.agentMode }, set: chooseMode),
                        context: ContextStatus(
                            breakdown: breakdown.including(draft: draft.text),
                            autoCompacts: appSettings.autoCompact
                        ),
                        isGenerating: viewModel.isGenerating,
                        sendMessage: sendMessage,
                        stopGeneration: viewModel.cancel,
                        openModels: openModels,
                        projectPath: activeProjectPath,
                        projectBookmarkData: item?.projectBookmarkData,
                        slashCommands: viewModel.slashCommands,
                        refreshSlashCommands: viewModel.refreshSlashCommands,
                        focusRequest: focusRequest,
                        showNotice: { viewModel.notice = $0 },
                        sentMessages: sentMessages
                    )
                }
            }
        }
        .mayuColumn()
        // Keeps the suggestion list above the conversation.
        .zIndex(1)
    }

    private var details: some View {
        ChatDetailsPanel(
            projectName: projectName,
            projectPath: activeProjectPath,
            hasInstructions: !appSettings.userRules.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            allowsCommands: $appSettings.allowTerminalCommands,
            draft: draft,
            context: contextBreakdown,
            canSummarize: !viewModel.isGenerating && !viewModel.messages.isEmpty,
            outputs: ChatOutput.outputs(in: viewModel.messages),
            changes: activeProjectPath == nil ? nil : projectChanges.snapshot,
            taskList: taskList,
            actions: ChatDetailsPanel.Actions(
                openInstructions: { showSettings(.instructions) },
                summarize: viewModel.compactConversation,
                openOutput: openOutput,
                openPanel: show
            )
        )
    }

    /// What this chat's agent is doing and has done, less what was cleared.
    private var taskList: ChatTaskList {
        var tasks = ChatTasks.make(
            messages: viewModel.messages,
            isWorking: viewModel.isGenerating,
            progress: viewModel.turnProgress,
            todos: viewModel.todos,
            liveCommand: viewModel.liveCommand.map {
                ChatTasks.LiveCommand(id: $0.id.uuidString, command: $0.command, output: $0.output, startedAt: $0.startedAt)
            },
            needsApproval: !viewModel.pendingProposals.isEmpty,
            subAgents: viewModel.subAgents,
            backgroundCommands: viewModel.backgroundCommands
        )
        tasks.removeFinished(withIDs: clearedTaskIDs)

        return ChatTaskList(
            tasks: tasks,
            queuedCount: viewModel.queuedPrompts.count,
            stop: {
                viewModel.cancel()
                viewModel.stopAllBackgroundCommands()
            },
            stopTask: { task in
                if task.id.hasPrefix(ChatTasks.backgroundTaskPrefix) {
                    viewModel.stopBackgroundCommand(String(task.id.dropFirst(ChatTasks.backgroundTaskPrefix.count)))
                } else {
                    viewModel.cancel()
                }
            }
        )
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        // A toolbar item only reads its background when it's made, so a covered window gets
        // items of its own.
        if isWindowCovered {
            ToolbarItem(placement: .primaryAction) { moreMenu.coveredToolbarItem() }
                .sharedBackgroundVisibility(.hidden)
            ToolbarItemGroup(placement: .primaryAction) { panelToggles.coveredToolbarItem() }
                .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .primaryAction) { moreMenu }
            ToolbarItemGroup(placement: .primaryAction) { panelToggles }
        }
    }

    private var moreMenu: some View {
        Menu {
            Button("Copy as Markdown", systemImage: "doc.on.doc", action: copyConversation)
            Button("Export…", systemImage: "square.and.arrow.up", action: exportConversation)

            Divider()

            Button(
                "Summarize to Free Up Context",
                systemImage: "arrow.down.right.and.arrow.up.left",
                action: viewModel.compactConversation
            )
            .disabled(viewModel.isGenerating)

            Button("Clear Chat…", systemImage: "trash", role: .destructive) {
                viewModel.isConfirmingClear = true
            }
        } label: {
            Label("More", systemImage: "ellipsis")
        }
        .menuIndicator(.hidden)
        .disabled(viewModel.messages.isEmpty)
        .help("Export, summarize, or clear this chat")
    }

    @ViewBuilder
    private var panelToggles: some View {
        Toggle(isOn: isDetailsToggled) {
            Label("Details", systemImage: "list.bullet")
        }
        // Otherwise macOS uses its own accent colour, which is usually blue.
        .tint(Color.mayuInk)
        .help("Show this chat’s details (⌥⌘I)")

        // A chat without a project only has Tasks, opened from its details.
        if activeProjectPath != nil || isPanelShown {
            Toggle(isOn: isPanelToggled) {
                Label("Panel", systemImage: "sidebar.right")
            }
            .tint(Color.mayuInk)
            .help("Show changes and files")
        }
    }

    // MARK: - Responding to changes

    private func observers(on content: some View) -> some View {
        settingsObservers(on: chatObservers(on: content))
            .onReceive(windowCommands.commands, perform: handle)
    }

    private func chatObservers(on content: some View) -> some View {
        content
            .onAppear {
                configure()
                focusRequest += 1

                if let command = windowCommands.takeCommandForNextChat() {
                    handle(command)
                }
            }
            .onChange(of: item?.title) {
                viewModel.configure(item: item, modelContext: modelContext)
            }
            .onChange(of: item?.persistentModelID) {
                configure()
                reviewedEdit = nil
                clearedTaskIDs = []
                glidesToConversation = false
                find = ConversationFind()
                focusRequest += 1

                if activeProjectPath == nil {
                    isPanelShown = false
                }
            }
            .onChange(of: item?.projectBookmarkData) {
                configureProjectChanges()
            }
            .onChange(of: isInspectorShown) {
                if !isInspectorShown {
                    isPanelExpanded = false
                }
            }
            .onChange(of: viewModel.isGenerating) {
                // Show what the agent just changed without waiting for the next check.
                if !viewModel.isGenerating {
                    projectChanges.refresh()
                }

                updateFind()
            }
            .onChange(of: find.query) { updateFind() }
            .onChange(of: viewModel.messages.count) { updateFind() }
    }

    private func settingsObservers(on content: some View) -> some View {
        content
            .onChange(of: appSettingsSignature) {
                viewModel.apply(settings: appSettings)
            }
            .onReceive(NotificationCenter.default.publisher(for: APIProviderCatalog.didChange)) { _ in
                viewModel.refreshAvailableModels()
            }
            .onChange(of: appSettings.generationOptions) {
                // Chats with their own Intelligence keep it.
                viewModel.applyResponseSettings(appSettings)
            }
    }

    private func dialogs(on content: some View) -> some View {
        content
            .confirmationDialog(
                "Clear this chat?",
                isPresented: $viewModel.isConfirmingClear,
                titleVisibility: .visible
            ) {
                Button("Clear Chat", role: .destructive, action: viewModel.clearMessages)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This deletes every message in this chat, along with its checkpoints. Project files won’t change. You can’t undo this.")
            }
            .confirmationDialog(
                "Restore this checkpoint?",
                isPresented: Binding(
                    get: { checkpointPreview != nil },
                    set: { if !$0 { checkpointPreview = nil } }
                ),
                titleVisibility: .visible,
                presenting: checkpointPreview
            ) { preview in
                Button("Restore", role: .destructive) { restore(preview) }
                Button("Cancel", role: .cancel) {}
            } message: { preview in
                Text(checkpointDescription(preview))
            }
    }

    /// Asks before restoring. Ignored while already asking, so the files it lists are
    /// always the ones that will change.
    private func confirmRestore(of messageID: LLMMessage.ID) {
        if checkpointPreview == nil {
            checkpointPreview = viewModel.checkpointPreview(for: messageID)
        }
    }

    private func configure() {
        viewModel.configure(item: item, modelContext: modelContext)
        viewModel.apply(settings: appSettings)
        configureProjectChanges()

        // Chats from before each kept its own model, Intelligence and mode take the ones they
        // show now, so choosing them in another chat doesn't change them.
        if let item, !item.isProject {
            keepChoices(in: item)
        }
    }

    private func configureProjectChanges() {
        projectChanges.configure(
            projectPath: activeProjectPath,
            bookmarkData: item?.projectBookmarkData
        )
    }

    private var appSettingsSignature: String {
        [
            appSettings.preferredProvider.rawValue,
            appSettings.selectedModelID ?? "",
            "\(appSettings.includeProjectContext)",
            "\(appSettings.contextTokenBudget)",
            "\(appSettings.localContextSize ?? 0)",
            "\(appSettings.autoCompact)",
            "\(appSettings.allowParallelAgents)",
            "\(appSettings.allowTerminalCommands)",
            "\(appSettings.allowWebAccess)",
            "\(appSettings.requireTerminalConfirmation)",
            "\(appSettings.verifyEditsByBuilding)",
            "\(appSettings.includeGitChanges)",
            "\(appSettings.notifyWhenFinished)",
            "\(appSettings.showNotifications)",
            "\(appSettings.playSoundWhenDone)",
            "\(appSettings.keepModelLoaded)",
            "\(appSettings.autoLoadSelectedModel)",
            appSettings.commandAllowlist.joined(separator: "\n"),
            appSettings.userRules,
            appSettings.agentMode.rawValue
        ].joined(separator: "|")
    }

    private func handle(_ command: WindowCommand) {
        switch command {
        case .focusComposer, .newChat:
            focusRequest += 1
        case .stop:
            if viewModel.isGenerating {
                viewModel.cancel()
            }
        case .find:
            // From a search, it opens on what the search found.
            let searched = windowCommands.takeFindQuery()

            // There's nothing to look through in a chat that hasn't started.
            if !viewModel.messages.isEmpty {
                if let searched {
                    find.query = searched
                }

                find.isPresented = true
                findFocusRequest += 1
                updateFind()
            }
        case .copyLastReply:
            copyLastReply()
        case .toggleChanges:
            isShowing(.changes).wrappedValue.toggle()
        case .toggleFiles:
            isShowing(.files).wrappedValue.toggle()
        case .toggleDetails:
            isDetailsToggled.wrappedValue.toggle()
        case .toggleTerminal:
            isShowing(.terminal).wrappedValue.toggle()
        case .search, .previousChat, .nextChat, .showChat, .showCode, .goBack, .goForward, .showSettings, .toggleSidebar:
            break
        }
    }

    // MARK: - Finding and copying

    /// Looks again when the text or the conversation changes. A reply that's still being
    /// written is looked through once it's finished.
    private func updateFind() {
        if find.isPresented {
            find.update(messages: viewModel.messages)
        }
    }

    private func closeFind() {
        find.isPresented = false
        focusRequest += 1
    }

    /// Copies the newest reply's text, without the model's thinking.
    private func copyLastReply() {
        let reply = viewModel.messages.lazy.reversed()
            .filter { $0.role == .assistant }
            .map { ReasoningText.split($0.content).answer.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }

        guard let reply else {
            viewModel.notice = "There’s no reply to copy yet."
            return
        }

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(reply, forType: .string)

        flashNotice("Copied the last reply.")
    }

    /// Says so for a moment, since nothing else on screen changes.
    private func flashNotice(_ confirmation: String) {
        viewModel.notice = confirmation

        Task {
            try? await Task.sleep(for: .seconds(2))

            if viewModel.notice == confirmation {
                viewModel.notice = nil
            }
        }
    }

    // MARK: - Project

    private var activeProjectPath: String? {
        item?.isProject == true ? item?.projectPath : item?.parentProjectPath
    }

    private var isInspectorShown: Bool {
        isPanelShown
    }

    /// The details card shows when the project panel doesn't. Showing it closes the panel.
    private var isDetailsToggled: Binding<Bool> {
        Binding {
            isDetailsShown && !isInspectorShown
        } set: { isOn in
            isDetailsShown = isOn

            if isOn {
                isPanelShown = false
            }
        }
    }

    private var projectName: String? {
        activeProjectPath.map { projectTitle ?? ($0 as NSString).lastPathComponent }
    }

    private var subtitle: String {
        guard let projectName else {
            return ""
        }

        let name = item?.isProject == true ? nil : projectName
        return [name, projectChanges.snapshot.branch].compactMap(\.self).joined(separator: " – ")
    }

    private func isShowing(_ target: ProjectPanel) -> Binding<Bool> {
        Binding {
            isPanelShown && panel == target && reviewedEdit == nil
        } set: { isOn in
            if isOn {
                show(target)
            } else {
                isPanelShown = false
            }
        }
    }

    /// Opens the panel as it was left, or the list of panels if none has been chosen.
    private var isPanelToggled: Binding<Bool> {
        Binding {
            isPanelShown
        } set: { isOn in
            if isOn {
                reviewedEdit = nil
            }

            isPanelShown = isOn
        }
    }

    private func openOutput(_ output: ChatOutput) {
        switch output.kind {
        case .file(_, let edit, _):
            review(edit)
        case .picture(let attachment):
            PictureFiles.open(attachment)
        case .document(let attachment):
            DocumentFiles.open(attachment)
        }
    }

    private func show(_ target: ProjectPanel) {
        guard ProjectPanel.available(hasProject: activeProjectPath != nil).contains(target) else {
            return
        }

        panel = target

        if !openPanels.contains(target) {
            openPanels.append(target)
        }

        reviewedEdit = nil
        isPanelShown = true
    }

    private func review(_ edit: LLMMessage) {
        reviewedEdit = edit
        isPanelShown = true
    }

    // MARK: - Sending

    /// Intelligence chosen under the message box. Like the model, it's this chat's from now
    /// on, and new chats start with it.
    private func chooseOptions(_ options: LLMGenerationOptions) {
        viewModel.generationOptions = options

        if let item, item.intelligence != options.intelligence.rawValue {
            item.intelligence = options.intelligence.rawValue
            try? modelContext.save()
        }

        if appSettings.generationOptions != options {
            appSettings.generationOptions = options
        }
    }

    /// A mode chosen under the message box. The chat keeps it (see `agentMode`), and new
    /// chats start with it.
    private func chooseMode(_ mode: AgentMode) {
        viewModel.agentMode = mode

        // A project's new chats start with the mode chosen on its blank page.
        if let item, item.isProject, item.agentMode != mode.rawValue {
            item.agentMode = mode.rawValue
            try? modelContext.save()
        }

        if appSettings.agentMode != mode {
            appSettings.agentMode = mode
        }
    }

    /// Saves what the chat shows now as its own, for whatever it doesn't have yet.
    private func keepChoices(in chat: Item) {
        if chat.modelID == nil {
            chat.modelID = viewModel.selectedModel.id
        }

        if chat.intelligence == nil {
            chat.intelligence = viewModel.generationOptions.intelligence.rawValue
        }

        if chat.agentMode == nil {
            chat.agentMode = viewModel.agentMode.rawValue
        }
    }

    /// A model chosen under the message box. It's this chat's from now on, or this project's
    /// for its new chats, and new chats elsewhere start with it. Other chats keep theirs.
    private func chooseModel(_ model: LLMModel) {
        viewModel.selectedModel = model

        if let item, item.modelID != model.id {
            item.modelID = model.id
            try? modelContext.save()
        }

        if appSettings.selectedModelID != model.id {
            appSettings.selectModel(model)
        }
    }

    private func sendMessage() {
        let text = draft.text
        let attachments = draft.attachments
        let wasEmpty = viewModel.messages.isEmpty

        // Stays in the message box, to be changed or sent once it can run.
        if let refusal = viewModel.refusal(of: text) {
            viewModel.notice = refusal
            return
        }

        draft.text = ""
        draft.attachments = []

        // A command that only changes a setting doesn't need a chat of its own.
        if viewModel.startsConversation(text, attachments: attachments), let chat = ensureChat() {
            // A new chat keeps the model, Intelligence and mode it started with.
            keepChoices(in: chat)
            viewModel.configure(item: chat, modelContext: modelContext)
        }

        viewModel.send(text, attachments: attachments)
        glidesToConversation = wasEmpty && !viewModel.messages.isEmpty
    }

    /// What the user typed in this chat, oldest first, without repeats in a row.
    private var sentMessages: [String] {
        var sent: [String] = []

        for message in viewModel.messages where message.role == .user && !message.content.isEmpty {
            if sent.last != message.content {
                sent.append(message.content)
            }
        }

        return sent
    }

    private func editQueuedPrompt(_ prompt: QueuedPrompt) {
        guard draft.isEmpty else {
            viewModel.notice = "Send or clear the message you’re writing first."
            return
        }

        viewModel.removeQueuedPrompt(prompt)
        draft.text = prompt.text
        draft.attachments = prompt.attachments
        focusRequest += 1
    }

    /// What fills the context window: the conversation, plus the instructions and tools of the
    /// last request. What's being written is added where it's shown.
    private var contextBreakdown: ContextBreakdown {
        let contextLength = viewModel.selectedModel.workingContextLength
        let inputBudget = ConversationHistory.inputBudget(
            contextLength: contextLength,
            maxResponseTokens: viewModel.generationOptions.maxTokens
        )

        return ContextBreakdown(
            overhead: viewModel.requestOverhead,
            messages: ConversationHistory.estimatedTokens(
                in: ConversationHistory.activeMessages(in: viewModel.messages)
            ),
            replyReserve: max(0, contextLength - inputBudget),
            contextLength: contextLength
        )
    }

    // MARK: - Checkpoints

    private func checkpointDescription(_ preview: CheckpointPreview) -> String {
        func names(_ restorations: [FileRestoration]) -> String {
            let names = restorations.map { ($0.location as NSString).lastPathComponent }
            return names.count > 4
                ? names.prefix(4).joined(separator: ", ") + ", and \(names.count - 4) more"
                : names.joined(separator: ", ")
        }

        let created = preview.restorable.filter { $0.targetContent == nil }
        let deleted = preview.restorable.filter { $0.targetContent != nil && $0.expectedContent == nil }
        let moved = preview.restorable.filter { $0.movedTo != nil }
        let edited = preview.restorable.filter { $0.targetContent != nil && $0.expectedContent != nil && $0.movedTo == nil }
        var parts = ["This message and everything after it will be removed from the chat."]

        if !edited.isEmpty {
            parts.append("Files that will go back to how they were: \(names(edited)).")
        }

        if !deleted.isEmpty {
            parts.append("Files the agent deleted that will be put back: \(names(deleted)).")
        }

        if !moved.isEmpty {
            parts.append("Files the agent moved that will go back to where they were: \(names(moved)).")
        }

        if !created.isEmpty {
            parts.append("Files the agent created that will move to the Trash: \(names(created)).")
        }

        if !preview.conflicts.isEmpty {
            parts.append("Files that will be left alone because they changed outside the agent: \(names(preview.conflicts)).")
        }

        if preview.ranCommands {
            parts.append("Changes made by terminal commands can’t be undone.")
        }

        return parts.joined(separator: "\n\n")
    }

    private func restore(_ preview: CheckpointPreview) {
        guard let removed = viewModel.restoreCheckpoint(preview) else {
            return
        }

        // Put the message back so it can be changed and sent again, unless that would replace
        // something the user is already writing.
        if draft.isEmpty {
            draft.text = removed.content
            draft.attachments = (removed.attachments ?? []).filter { $0.kind != .command }
            focusRequest += 1
        }

        // The edit being reviewed may have just been undone.
        reviewedEdit = nil
        projectChanges.refresh()
    }

    // MARK: - Branching

    private var branch: ((LLMMessage.ID) -> Void)? {
        guard let item, !item.isProject, let branchChat else {
            return nil
        }

        return { [viewModel] id in
            let messages = viewModel.messages

            guard let end = messages.firstIndex(where: { $0.id == id }) else {
                return
            }

            branchChat(item, Array(messages[...end]))
        }
    }

    // MARK: - Exporting

    private func copyConversation() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(viewModel.exportConversationMarkdown(), forType: .string)
        flashNotice("Copied the chat as Markdown.")
    }

    private func exportConversation() {
        let panel = NSSavePanel()
        let title = (item?.title ?? "Conversation")
            .components(separatedBy: CharacterSet(charactersIn: "/:\\"))
            .joined(separator: "-")
        panel.nameFieldStringValue = "\(title).md"
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]

        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }

        do {
            try viewModel.exportConversationMarkdown().write(to: url, atomically: true, encoding: .utf8)
        } catch {
            viewModel.notice = "Couldn’t export this chat: \(error.localizedDescription)"
        }
    }
}

/// The edit the model is writing, if any. Its own view, so the content arriving redraws only
/// this card, not the chat screen.
private struct LiveEditSlot: View {
    let live: LiveTurn

    var body: some View {
        if let preview = live.editPreview {
            LiveEditCard(preview: preview)
        }
    }
}
