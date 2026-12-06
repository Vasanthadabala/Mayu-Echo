import AppKit
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// The chat screen: the conversation, the message box, and the project panel.
struct ChatDetailView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var appSettings: AppSettings
    @EnvironmentObject private var windowCommands: WindowCommandCenter
    @Environment(\.showSettings) private var showSettings
    @ObservedObject var viewModel: ChatSessionViewModel
    @ObservedObject var draft: ComposerDraft
    let item: Item?
    /// Can differ from the folder's name, because projects can be renamed.
    var projectTitle: String?
    /// Where a new chat can go.
    var placePicker: PlacePicker?
    /// Returns the chat to send a message to, starting one if needed.
    let ensureChat: () -> Item?
    let openModels: () -> Void

    @StateObject private var projectChanges = ProjectChangesViewModel()
    /// Nil until one is chosen, which shows the list of panels.
    @State private var panel: ProjectPanel?
    /// The panels open as tabs.
    @State private var openPanels: [ProjectPanel] = []
    @State private var isPanelShown = false
    /// The chat's details on the right. Shared by every window.
    @AppStorage("mayu.detailsShown.v1") private var isDetailsShown = true
    @AppStorage(AppearancePreferences.showSuggestionsKey, store: AppEnvironment.defaults) private var showsSuggestions = true
    /// An edit opened from the conversation. Shown in place of the panel's tabs.
    @State private var reviewedEdit: LLMMessage?
    @State private var focusRequest = 0
    @State private var checkpointPreview: CheckpointPreview?
    @State private var height: CGFloat = 800

    // Split into steps because the compiler can't type-check one long chain of modifiers.
    var body: some View {
        dialogs(on: observers(on: screen))
    }

    private var screen: some View {
        SidePanelLayout(isPresented: isDetailsShown, sizing: .details) {
            SidePanelLayout(isPresented: isPanelShown && activeProjectPath != nil) {
                conversation
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } panel: {
                if let activeProjectPath {
                    ProjectInspector(
                        panel: $panel,
                        openPanels: $openPanels,
                        reviewedEdit: $reviewedEdit,
                        projectPath: activeProjectPath,
                        bookmarkData: item?.projectBookmarkData,
                        changes: projectChanges,
                        generateCommitMessage: viewModel.isGenerating
                            ? nil
                            : { try await viewModel.generateCommitMessage(for: $0) },
                        close: { isPanelShown = false }
                    )
                    // Don't carry a half-written commit message into another project.
                    .id(activeProjectPath)
                }
            }
        } panel: {
            details
        }
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { height = $0 }
        .mayuSplitColumn(minWidth: 400)
        .background(Color.mayuCanvas)
        .navigationTitle(item?.title ?? "New chat")
        .navigationSubtitle(subtitle)
        .toolbar { toolbarContent }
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
                    restore: { confirmRestore(of: $0.id) },
                    openReview: review
                )
                // Skips redrawing the conversation when only this screen changed, such as on
                // each keystroke in the message box. It still follows the view model.
                .equatable()
                // Each chat opens at its newest message.
                .id(viewModel.activeChatID)
            }

            dock
                .padding(.bottom, isEmpty ? 0 : 8)

            if isEmpty {
                if showsSuggestions {
                    ChatSuggestions(hasProject: activeProjectPath != nil) { prompt in
                        draft.text = prompt
                        focusRequest += 1
                    }
                }

                Spacer(minLength: 20)
            }
        }
    }

    private var dock: some View {
        VStack(spacing: 10) {
            if let preview = viewModel.liveEditPreview {
                LiveEditCard(preview: preview)
            }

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
                    changes: projectChanges.snapshot,
                    reviewChanges: { show(.changes) },
                    editQueuedPrompt: editQueuedPrompt
                )

                MessageComposer(
                    message: $draft.text,
                    attachments: $draft.attachments,
                    selectedModel: Binding(get: { viewModel.selectedModel }, set: chooseModel),
                    availableModels: viewModel.availableModels,
                    quickModels: appSettings.quickModels(from: viewModel.availableModels.filter(\.isDownloaded)),
                    generationOptions: Binding(get: { viewModel.generationOptions }, set: chooseOptions),
                    agentMode: Binding(get: { viewModel.agentMode }, set: chooseMode),
                    context: contextStatus,
                    isGenerating: viewModel.isGenerating,
                    sendMessage: sendMessage,
                    stopGeneration: viewModel.cancel,
                    openModels: openModels,
                    projectPath: activeProjectPath,
                    projectBookmarkData: item?.projectBookmarkData,
                    slashCommands: viewModel.slashCommands,
                    refreshSlashCommands: viewModel.refreshSlashCommands,
                    focusRequest: focusRequest,
                    showNotice: { viewModel.notice = $0 }
                )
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
            branch: projectChanges.snapshot.branch,
            hasInstructions: !appSettings.userRules.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            allowsCommands: $appSettings.allowTerminalCommands,
            context: contextBreakdown,
            canSummarize: !viewModel.isGenerating && !viewModel.messages.isEmpty,
            outputs: ChatOutput.outputs(in: viewModel.messages),
            changes: activeProjectPath == nil ? nil : projectChanges.snapshot,
            taskList: ChatTaskList(
                tasks: ChatTasks.make(
                    messages: viewModel.messages,
                    isWorking: viewModel.isGenerating,
                    progress: viewModel.turnProgress,
                    todos: viewModel.todos,
                    liveCommand: viewModel.liveCommand.map {
                        ChatTasks.LiveCommand(id: $0.id.uuidString, command: $0.command, output: $0.output, startedAt: $0.startedAt)
                    },
                    needsApproval: !viewModel.pendingProposals.isEmpty,
                    subAgents: viewModel.subAgents
                ),
                queuedCount: viewModel.queuedPrompts.count,
                stop: viewModel.cancel
            ),
            actions: ChatDetailsPanel.Actions(
                openInstructions: { showSettings(.instructions) },
                summarize: viewModel.compactConversation,
                openOutput: openOutput,
                reviewChanges: { show(.changes) }
            )
        )
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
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

        ToolbarItemGroup(placement: .primaryAction) {
            Toggle(isOn: $isDetailsShown) {
                Label("Details", systemImage: "list.bullet")
            }
            // Otherwise macOS uses its own accent colour, which is usually blue.
            .tint(Color.mayuInk)
            .help("Show this chat’s details (⌥⌘I)")

            if activeProjectPath != nil {
                Toggle(isOn: isPanelToggled) {
                    Label("Panel", systemImage: "sidebar.right")
                }
                .tint(Color.mayuInk)
                .help("Show changes and files")
            }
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
                focusRequest += 1

                if activeProjectPath == nil {
                    isPanelShown = false
                }
            }
            .onChange(of: item?.projectBookmarkData) {
                configureProjectChanges()
            }
            .onChange(of: viewModel.isGenerating) {
                // Show what the agent just changed without waiting for the next check.
                if !viewModel.isGenerating {
                    projectChanges.refresh()
                }
            }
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
        case .toggleChanges:
            isShowing(.changes).wrappedValue.toggle()
        case .toggleFiles:
            isShowing(.files).wrappedValue.toggle()
        case .toggleDetails:
            isDetailsShown.toggle()
        case .toggleTerminal:
            isShowing(.terminal).wrappedValue.toggle()
        case .search, .previousChat, .nextChat, .showChat, .showCode, .goBack, .goForward, .showSettings:
            break
        }
    }

    // MARK: - Project

    private var activeProjectPath: String? {
        item?.isProject == true ? item?.projectPath : item?.parentProjectPath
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
        }
    }

    private func show(_ target: ProjectPanel) {
        guard activeProjectPath != nil else {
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
        draft.text = ""
        draft.attachments = []

        if let chat = ensureChat() {
            // A new chat keeps the model, Intelligence and mode it started with.
            keepChoices(in: chat)
            viewModel.configure(item: chat, modelContext: modelContext)
        }

        viewModel.send(text, attachments: attachments)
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

    private var contextStatus: ContextStatus {
        ContextStatus(breakdown: contextBreakdown, autoCompacts: appSettings.autoCompact)
    }

    /// What fills the context window: the conversation and what's being written, plus the
    /// instructions and tools of the last request.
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
            ) + ConversationHistory.estimatedTokens(in: draft.text),
            replyReserve: max(0, contextLength - inputBudget),
            contextLength: contextLength
        )
    }

    // MARK: - Checkpoints

    private func checkpointDescription(_ preview: CheckpointPreview) -> String {
        func names(_ restorations: [FileRestoration]) -> String {
            let names = restorations.map { ($0.path as NSString).lastPathComponent }
            return names.count > 4
                ? names.prefix(4).joined(separator: ", ") + ", and \(names.count - 4) more"
                : names.joined(separator: ", ")
        }

        let created = preview.restorable.filter { $0.targetContent == nil }
        let edited = preview.restorable.filter { $0.targetContent != nil }
        var parts = ["This message and everything after it will be removed from the chat."]

        if !edited.isEmpty {
            parts.append("Files that will go back to how they were: \(names(edited)).")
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

    // MARK: - Exporting

    private func copyConversation() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(viewModel.exportConversationMarkdown(), forType: .string)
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
