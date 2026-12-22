import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// What's being written but hasn't been sent. Kept with the chat's session, so it's still
/// there after visiting another screen, and the same in every window the chat is open in.
final class ComposerDraft: ObservableObject {
    @Published var text = ""
    @Published var attachments: [MessageAttachment] = []
    /// Files still being read, or images still being made smaller. Sending waits for them, or
    /// they would be left behind and go with the next message.
    @Published var loadingAttachments = 0

    var isEmpty: Bool {
        text.isEmpty && attachments.isEmpty && loadingAttachments == 0
    }
}

/// The message box and its controls.
struct MessageComposer: View {
    @Binding var message: String
    @Binding var attachments: [MessageAttachment]
    @Binding var loadingAttachments: Int
    @Binding var selectedModel: LLMModel
    let availableModels: [LLMModel]
    /// The models at the top of the model menu.
    var quickModels: [LLMModel] = []
    @Binding var generationOptions: LLMGenerationOptions
    @Binding var agentMode: AgentMode
    let context: ContextStatus
    let isGenerating: Bool
    let sendMessage: () -> Void
    let stopGeneration: () -> Void
    let openModels: () -> Void
    /// Project root + bookmark, when the chat is scoped to a folder. Enables @-mentions.
    var projectPath: String?
    var projectBookmarkData: Data?
    var slashCommands: [SlashCommand] = []
    var refreshSlashCommands: () -> Void = {}
    /// Changes each time the message box should take focus.
    var focusRequest = 0
    /// Reports a file that couldn't be attached.
    var showNotice: (String) -> Void = { _ in }
    /// What the user has sent in this chat, oldest first. ↑ in an empty message box brings
    /// them back, as in a terminal.
    var sentMessages: [String] = []
    /// Where ↑ and ↓ are in `sentMessages`, while the message box shows one of them.
    @State private var recalledIndex: Int?
    @State private var inputHeight = ChatInputTextView.minimumHeight
    @State private var isComposing = false
    @State private var mentionCandidates: [MentionCandidate] = []
    @State private var mentionRanking = MentionRankingCache()
    @State private var mentionLoadTask: Task<Void, Never>?
    @State private var highlightedIndex = 0
    /// The text when the user pressed Escape. Suggestions stay hidden until it changes.
    @State private var dismissedText: String?
    @State private var isDropTargeted = false
    @Environment(\.showSettings) private var showSettings
    /// Whether this is the window in use. The chat may be open in others too.
    @Environment(\.appearsActive) private var isWindowInUse

    private static let maximumAttachments = 8

    /// Whether there's anything to send. Stops at the first letter: this is asked several times
    /// on each redraw, and the message can be a long paste.
    private var hasContent: Bool {
        !attachments.isEmpty || loadingAttachments > 0
            || message.unicodeScalars.contains { !$0.properties.isWhitespace }
    }

    private var canSend: Bool {
        hasContent && loadingAttachments == 0
    }

    /// While the agent works, an empty composer shows Stop. Once there's a message, it shows
    /// Send, which queues it.
    private var showsStop: Bool {
        isGenerating && !hasContent
    }

    var body: some View {
        VStack(spacing: 4) {
            messageBox
            settingsRow
        }
        .onAppear(perform: loadMentionCandidates)
        .onChange(of: projectPath) {
            mentionCandidates = []
            loadMentionCandidates()
        }
        .onChange(of: message) { oldValue, newValue in
            highlightedIndex = 0

            // Files and commands may have changed, so reload when a list is about to open.
            if FileMentionParser.activeMention(in: oldValue) == nil,
               FileMentionParser.activeMention(in: newValue) != nil {
                loadMentionCandidates()
            }

            if oldValue.isEmpty, newValue == "/" {
                refreshSlashCommands()
            }
        }
    }

    // MARK: - Layout

    private var messageBox: some View {
        let suggestions = currentSuggestions
        let shape = RoundedRectangle(cornerRadius: MayuMetrics.panelRadius, style: .continuous)

        return VStack(alignment: .leading, spacing: 0) {
            if !attachments.isEmpty || loadingAttachments > 0 {
                attachmentArea
            }

            // The buttons stay on the last line as the message grows.
            HStack(alignment: .bottom, spacing: 4) {
                attachMenu
                textArea
                sendButton
            }
            .padding(8)
        }
        .background(Color.mayuRaised, in: shape)
        .overlay {
            shape.strokeBorder(
                isDropTargeted ? Color.primary : .mayuOutline,
                lineWidth: isDropTargeted ? 2 : 1
            )
        }
        .shadow(color: .black.opacity(0.07), radius: 16, y: 6)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDroppedFiles(providers)
        }
        // Floats above the message box, so nothing moves when it opens.
        .overlay(alignment: .top) {
            if !suggestions.isEmpty {
                ComposerSuggestionList(
                    suggestions: suggestions,
                    highlightedID: suggestions[min(highlightedIndex, suggestions.count - 1)].id,
                    select: apply
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                .alignmentGuide(.top) { $0[.bottom] + 8 }
                .transition(.opacity)
            }
        }
        .animation(.mayuQuick, value: suggestions.isEmpty)
        // Moves as one piece. Otherwise text that appears while the box glides down, like
        // "Add a follow-up", starts out where the box will end up.
        .geometryGroup()
    }

    private var attachmentArea: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !attachments.isEmpty {
                AttachmentStrip(attachments: attachments) { attachment in
                    attachments.removeAll { $0.id == attachment.id }
                }
            }

            if loadingAttachments > 0 {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Attaching…")
                        .font(.mayuCaption)
                        .foregroundStyle(Color.mayuSecondary)
                }
            }

            if selectedModel.provider != .api, attachments.contains(where: { $0.kind == .image }) {
                Label(
                    "Models running in Mayu Echo can’t view images. Choose an API model that can.",
                    systemImage: "exclamationmark.triangle"
                )
                .font(.mayuCaption)
                .foregroundStyle(Color.mayuCaution)
            }
        }
        .padding([.top, .horizontal], 12)
    }

    private var textArea: some View {
        ZStack(alignment: .topLeading) {
            ChatInputTextView(
                text: $message,
                height: $inputHeight,
                isComposing: $isComposing,
                focusRequest: focusRequest,
                onSubmit: sendIfPossible,
                onKey: handleKey,
                onPaste: handlePaste
            )
            .frame(height: inputHeight, alignment: .topLeading)

            if message.isEmpty, !isComposing {
                Text(placeholder)
                    .font(.system(size: 15))
                    .foregroundStyle(Color.mayuTertiary)
                    .lineLimit(1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 4)
        // Centres one line on the buttons beside it.
        .padding(.vertical, 5)
    }

    private var attachMenu: some View {
        Menu {
            Button("Add Images…", systemImage: "photo", action: addPhotos)
            Button("Add Files…", systemImage: "doc", action: addFiles)
        } label: {
            Label("Attach", systemImage: "plus")
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(IconButtonStyle(size: 30))
        .fixedSize()
        .help("Attach images or files")
    }

    /// The model, how hard it thinks, and the mode, under the message box.
    private var settingsRow: some View {
        HStack(spacing: 2) {
            Spacer(minLength: 0)

            // Shows as much as fits, and drops the least important part first.
            ViewThatFits(in: .horizontal) {
                ForEach(ModelChipStyle.allCases, id: \.self) { style in
                    modelChip(style)
                }
            }

            modeChip

            ContextWindowButton(status: context)
        }
        .padding(.trailing, 4)
    }

    private func modelChip(_ style: ModelChipStyle) -> some View {
        let readyModels = availableModels.filter(\.isDownloaded)
        let isReady = readyModels.contains { $0.id == selectedModel.id }
        let intelligence = generationOptions.intelligence

        return ComposerMenuChip(
            help: "\(selectedModel.displayName), \(intelligence.rawValue) intelligence",
            accessibilityLabel: "Model: \(selectedModel.displayName), intelligence: \(intelligence.rawValue)"
        ) {
            // A connection that follows its server's list picks up new models for next time.
            Task { await ServerModelRefresher.shared.refreshIfStale() }

            return ModelMenuBuilder.make(
                selectedID: selectedModel.id,
                quickModels: quickModels.filter { model in readyModels.contains { $0.id == model.id } },
                readyModels: readyModels,
                intelligence: intelligence,
                actions: ModelMenuBuilder.Actions(
                    choose: { selectedModel = $0 },
                    setIntelligence: { generationOptions.applyIntelligencePreset($0) },
                    manageModels: openModels
                )
            )
        } label: {
            HStack(spacing: 6) {
                if style == .icon {
                    Image(systemName: "cpu")
                } else {
                    Text(isReady ? selectedModel.compactDisplayName : "Choose a model")
                }

                if style == .nameAndIntelligence, isReady {
                    Text(intelligence.rawValue)
                        .foregroundStyle(Color.mayuTertiary)
                }
            }
        }
    }

    private var modeChip: some View {
        ComposerMenuChip(
            help: "\(agentMode.subtitle). Press ⇧Tab to switch.",
            accessibilityLabel: "Mode: \(agentMode.title)"
        ) {
            ModeMenuBuilder.make(
                selection: agentMode,
                choose: { agentMode = $0 },
                openSettings: { showSettings(.agent) }
            )
        } label: {
            Text(agentMode.title)
        }
    }

    private var sendButton: some View {
        Button(action: primaryAction) {
            Image(systemName: showsStop ? "stop.fill" : "arrow.up")
                .font(.system(size: showsStop ? 10 : 14, weight: .bold))
                .foregroundStyle(isSendEnabled ? Color.mayuOnInk : Color.mayuSecondary)
                .frame(width: 30, height: 30)
                .background(isSendEnabled ? Color.mayuInk : .mayuFillStrong, in: .circle)
                .contentTransition(.symbolEffect(.replace))
                .contentShape(.circle)
        }
        .buttonStyle(MayuPressStyle(scale: 0.9))
        .disabled(!isSendEnabled)
        .animation(.mayuQuick, value: isSendEnabled)
        .help(showsStop ? "Stop (⎋ or ⌘.)" : (isGenerating ? followUpHelp : "Send (↩)"))
        .accessibilityLabel(showsStop ? "Stop" : (isGenerating ? "Queue message" : "Send"))
    }

    /// A message joins the agent's work. A command does something of its own, so it waits.
    private var followUpHelp: String {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let isCommand = text.hasPrefix("$ ")
            || SlashCommandCatalog.invocation(for: text, commands: slashCommands) != nil

        return isCommand ? "Send when the agent finishes (↩)" : "Send for the agent’s next step (↩)"
    }

    private var isSendEnabled: Bool {
        showsStop || canSend
    }

    private var placeholder: String {
        if isDropTargeted {
            return "Drop files to attach them"
        }

        if isGenerating {
            return "Add a follow-up"
        }

        return projectPath == nil
            ? "Ask anything, or type / for commands"
            : "Ask anything. Type @ for files or / for commands"
    }

    // MARK: - Suggestions

    /// What to suggest for the text being typed. Empty when there's nothing to suggest, which
    /// also hides the list. Only in the window it's typed in: others with the chat show the
    /// same text.
    private var currentSuggestions: [ComposerSuggestion] {
        guard isWindowInUse, message != dismissedText else {
            return []
        }

        if let query = SlashCommandCatalog.activeQuery(in: message) {
            return SlashCommandCatalog.suggestions(for: query, in: slashCommands).map(ComposerSuggestion.command)
        }

        guard projectPath != nil,
              let mention = FileMentionParser.activeMention(in: message) else {
            return []
        }

        // Once a path is complete, Return should send the message.
        if mentionCandidates.contains(where: { $0.path == mention.query }) {
            return []
        }

        return mentionRanking.ranked(mentionCandidates, query: mention.query)
            .map(ComposerSuggestion.mention)
    }

    private func apply(_ suggestion: ComposerSuggestion) {
        switch suggestion {
        case .mention(let candidate):
            if let mention = FileMentionParser.activeMention(in: message) {
                message.replaceSubrange(mention.range, with: candidate.insertion + " ")
            }
        case .command(let command):
            message = "/\(command.name) "
        }
    }

    /// Handles a key the message box would otherwise use.
    ///
    /// - Returns: Whether the key was used here.
    private func handleKey(_ key: ComposerKey) -> Bool {
        if key == .cycleMode {
            agentMode = agentMode.next
            return true
        }

        let suggestions = currentSuggestions

        guard !suggestions.isEmpty else {
            // Escape in an empty message box stops the reply.
            if key == .escape, showsStop {
                stopGeneration()
                return true
            }

            return recall(key)
        }

        let index = min(highlightedIndex, suggestions.count - 1)

        switch key {
        case .up:
            highlightedIndex = (index + suggestions.count - 1) % suggestions.count
        case .down:
            highlightedIndex = (index + 1) % suggestions.count
        case .escape:
            dismissedText = message
        case .tab:
            apply(suggestions[index])
        case .enter:
            // If the whole command has been typed, Return runs it.
            if case .command(let command) = suggestions[index],
               message.lowercased() == "/\(command.name)", command.runsWithoutArguments {
                return false
            }

            apply(suggestions[index])
        case .cycleMode:
            break
        }

        return true
    }

    /// ↑ in an empty message box shows the last message sent, and ↑ again the one before. ↓
    /// comes back, ending with the empty box. Once the text is changed, the arrows move the
    /// cursor as usual.
    ///
    /// - Returns: Whether the key was used here.
    private func recall(_ key: ComposerKey) -> Bool {
        guard key == .up || key == .down, !sentMessages.isEmpty else {
            return false
        }

        // Still showing a recalled message, unchanged?
        let shown = recalledIndex.flatMap { sentMessages.indices.contains($0) && sentMessages[$0] == message ? $0 : nil }

        switch (key, shown) {
        case (.up, nil):
            guard message.isEmpty else {
                return false
            }

            recalledIndex = sentMessages.count - 1
        case (.up, let index?):
            recalledIndex = max(index - 1, 0)
        case (.down, let index?):
            recalledIndex = index + 1 < sentMessages.count ? index + 1 : nil
        default:
            return false
        }

        let text = recalledIndex.map { sentMessages[$0] } ?? ""
        message = text
        // The text is one of the user's own, so don't open the command or file list for it.
        dismissedText = text.isEmpty ? nil : text
        return true
    }

    /// Lists the project's files and folders off the main thread, so suggestions are instant.
    private func loadMentionCandidates() {
        mentionLoadTask?.cancel()

        guard let projectPath else {
            mentionCandidates = []
            return
        }

        let bookmark = projectBookmarkData

        mentionLoadTask = Task {
            let candidates = await Task.detached(priority: .utility) {
                MentionCandidate.all(projectPath: projectPath, bookmarkData: bookmark)
            }.value

            if !Task.isCancelled {
                mentionCandidates = candidates
            }
        }
    }

    private func sendIfPossible() {
        guard canSend else {
            return
        }

        sendMessage()
    }

    private func primaryAction() {
        if showsStop {
            stopGeneration()
        } else {
            sendIfPossible()
        }
    }

    // MARK: - Attachments

    private func addPhotos() {
        presentFilePicker(contentTypes: [.image])
    }

    private func addFiles() {
        presentFilePicker(contentTypes: [.item])
    }

    private func presentFilePicker(contentTypes: [UTType]) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = contentTypes

        guard panel.runModal() == .OK else {
            return
        }

        panel.urls.forEach(attach)
    }

    private func handleDroppedFiles(_ providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }

                Task { @MainActor in
                    attach(url)
                }
            }
        }

        return !providers.isEmpty
    }

    /// Handles pasted files and images.
    ///
    /// - Returns: False if it should be pasted as text.
    private func handlePaste(_ pasteboard: NSPasteboard) -> Bool {
        let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []

        if !urls.isEmpty {
            urls.forEach(attach)
            return true
        }

        // Apps like Numbers copy a picture along with the text. Prefer the text.
        guard pasteboard.string(forType: .string) == nil,
              let data = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff) else {
            return false
        }

        loadingAttachments += 1

        Task {
            let attachment = await Task.detached(priority: .userInitiated) {
                AttachmentLoader.image(from: data, name: "Pasted image")
            }.value

            loadingAttachments -= 1

            if let attachment {
                addAttachment(attachment)
            } else {
                showNotice("Couldn’t read the pasted image.")
            }
        }

        return true
    }

    /// Project files become @ mentions, so the model always gets the latest version. Images
    /// and anything outside the project are attached as they are now, because the agent has
    /// no other way to see them.
    private func attach(_ url: URL) {
        let isImage = UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) ?? false

        if let projectPath, !isImage,
           url.standardizedFileURL.path.hasPrefix(projectPath + "/") {
            let path = ProjectFileAccess.relativePath(url.standardizedFileURL.path, projectRoot: projectPath)
            let separator = message.isEmpty || message.last?.isWhitespace == true ? "" : " "
            message += separator + FileMentionParser.mentionText(forPath: path) + " "
            return
        }

        loadingAttachments += 1

        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try AttachmentLoader.load(url) }
            }.value

            loadingAttachments -= 1

            switch result {
            case .success(let attachment):
                addAttachment(attachment)
            case .failure(let error):
                showNotice(error.localizedDescription)
            }
        }
    }

    private func addAttachment(_ attachment: MessageAttachment) {
        guard attachments.count < Self.maximumAttachments else {
            showNotice("You can attach up to \(Self.maximumAttachments) files to a message.")
            return
        }

        attachments.append(attachment)
    }
}

/// How much the model chip shows, from most to least.
private enum ModelChipStyle: CaseIterable {
    case nameAndIntelligence
    case name
    case icon
}

/// The last mention ranking. The message box redraws many times a second while a reply
/// streams in, and ranking every file in the project each time added up.
private final class MentionRankingCache {
    private var key: (query: String, count: Int, first: String?, last: String?)?
    private var result: [MentionCandidate] = []

    func ranked(_ candidates: [MentionCandidate], query: String) -> [MentionCandidate] {
        let key = (query: query, count: candidates.count, first: candidates.first?.path, last: candidates.last?.path)

        if let previous = self.key, previous == key {
            return result
        }

        result = MentionCandidate.ranked(candidates, query: query)
        self.key = key
        return result
    }
}
