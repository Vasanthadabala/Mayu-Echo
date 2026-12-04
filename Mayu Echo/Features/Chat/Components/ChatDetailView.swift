import AppKit
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// The chat screen: the conversation, the message box, and the project panel.
struct ChatDetailView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var appSettings: AppSettings
    @EnvironmentObject private var windowCommands: WindowCommandCenter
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
    @State private var panel = ProjectPanel.changes
    @State private var isPanelShown = false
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
        SidePanelLayout(isPresented: isPanelShown && activeProjectPath != nil) {
            conversation
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } panel: {
            if let activeProjectPath {
                ProjectInspector(
                    panel: $panel,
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
                .padding(.bottom, isEmpty ? 0 : 18)

            if isEmpty {
                ChatSuggestions(hasProject: activeProjectPath != nil) { prompt in
                    draft.text = prompt
                    focusRequest += 1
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
                    selectedModel: $viewModel.selectedModel,
                    availableModels: viewModel.availableModels,
                    generationOptions: $viewModel.generationOptions,
                    agentMode: $viewModel.agentMode,
                    contextUsage: contextUsage,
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

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if activeProjectPath != nil {
            ToolbarItemGroup(placement: .primaryAction) {
                Toggle(isOn: isShowing(.changes)) {
                    Label("Changes", systemImage: "plus.forwardslash.minus")
                }
                // Otherwise macOS uses its own accent colour, which is usually blue.
                .tint(Color.mayuInk)
                .help("Review uncommitted changes (⇧⌘G)")

                Toggle(isOn: isShowing(.files)) {
                    Label("Files", systemImage: "folder")
                }
                .tint(Color.mayuInk)
                .help("Browse project files (⇧⌘E)")
            }
        }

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
                viewModel.generationOptions = appSettings.generationOptions
            }
            .onChange(of: viewModel.selectedModel) {
                // Only write back genuine (composer-driven) selection changes. When the change
                // originated from `apply(settings:)`, appSettings already holds this id, so
                // skipping avoids a settings -> viewModel -> settings loop that fought engine switches.
                guard appSettings.selectedModelID != viewModel.selectedModel.id else {
                    return
                }

                appSettings.selectModel(viewModel.selectedModel)
            }
            .onChange(of: viewModel.generationOptions) {
                appSettings.generationOptions = viewModel.generationOptions
            }
            .onChange(of: viewModel.agentMode) {
                appSettings.agentMode = viewModel.agentMode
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
            "\(appSettings.allowTerminalCommands)",
            "\(appSettings.requireTerminalConfirmation)",
            "\(appSettings.verifyEditsByBuilding)",
            "\(appSettings.includeGitChanges)",
            "\(appSettings.notifyWhenFinished)",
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
        case .search, .previousChat, .nextChat, .showChat, .showCode, .goBack, .goForward:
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

    private func show(_ target: ProjectPanel) {
        guard activeProjectPath != nil else {
            return
        }

        panel = target
        reviewedEdit = nil
        isPanelShown = true
    }

    private func review(_ edit: LLMMessage) {
        reviewedEdit = edit
        isPanelShown = true
    }

    // MARK: - Sending

    private func sendMessage() {
        let text = draft.text
        let attachments = draft.attachments
        draft.text = ""
        draft.attachments = []

        if let chat = ensureChat() {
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

    private var contextUsage: ContextWindowUsage {
        ContextWindowUsage(
            usedTokens: ConversationHistory.estimatedTokens(
                in: ConversationHistory.activeMessages(in: viewModel.messages)
            ) + ConversationHistory.estimatedTokens(in: draft.text),
            maxTokens: viewModel.selectedModel.workingContextLength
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
