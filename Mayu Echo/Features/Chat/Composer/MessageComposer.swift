import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// What's being written but hasn't been sent. Kept for the whole window, so it's still there
/// after visiting another screen.
final class ComposerDraft: ObservableObject {
    @Published var text = ""
    @Published var attachments: [MessageAttachment] = []

    var isEmpty: Bool {
        text.isEmpty && attachments.isEmpty
    }
}

/// The message box and its controls.
struct MessageComposer: View {
    @Binding var message: String
    @Binding var attachments: [MessageAttachment]
    @Binding var selectedModel: LLMModel
    let availableModels: [LLMModel]
    @Binding var generationOptions: LLMGenerationOptions
    @Binding var agentMode: AgentMode
    let contextUsage: ContextWindowUsage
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
    @State private var inputHeight = ChatInputTextView.minimumHeight
    @State private var mentionCandidates: [MentionCandidate] = []
    @State private var mentionRanking = MentionRankingCache()
    @State private var mentionLoadTask: Task<Void, Never>?
    @State private var highlightedIndex = 0
    /// The text when the user pressed Escape. Suggestions stay hidden until it changes.
    @State private var dismissedText: String?
    @State private var isDropTargeted = false

    private static let maximumAttachments = 8

    private var canSend: Bool {
        !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    /// While the agent works, an empty composer shows Stop. Once there's a message, it shows
    /// Send, which queues it.
    private var showsStop: Bool {
        isGenerating && !canSend
    }

    var body: some View {
        let suggestions = currentSuggestions
        let shape = RoundedRectangle(cornerRadius: MayuMetrics.panelRadius, style: .continuous)

        VStack(alignment: .leading, spacing: 0) {
            if !attachments.isEmpty {
                attachmentArea
            }

            textArea
            controls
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
        .animation(.easeOut(duration: 0.1), value: suggestions.isEmpty)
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

    private var attachmentArea: some View {
        VStack(alignment: .leading, spacing: 8) {
            AttachmentStrip(attachments: attachments) { attachment in
                attachments.removeAll { $0.id == attachment.id }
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
                focusRequest: focusRequest,
                onSubmit: sendIfPossible,
                onKey: handleKey,
                onPaste: handlePaste
            )
            .frame(height: inputHeight, alignment: .topLeading)

            if message.isEmpty {
                Text(placeholder)
                    .font(.system(size: 15))
                    .foregroundStyle(Color.mayuTertiary)
                    .lineLimit(1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private var controls: some View {
        HStack(spacing: 2) {
            Menu {
                Button("Add Images…", systemImage: "photo", action: addPhotos)
                Button("Add Files…", systemImage: "doc", action: addFiles)
            } label: {
                Label("Attach", systemImage: "plus")
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(IconButtonStyle(size: 28))
            .fixedSize()
            .help("Attach images or files")

            AgentModeMenu(selection: $agentMode)

            Spacer(minLength: 8)

            // Shows as much as fits, and drops the least important part first.
            ViewThatFits(in: .horizontal) {
                ForEach(ModelMenu.Style.allCases, id: \.self) { style in
                    ModelMenu(
                        selectedModel: $selectedModel,
                        intelligence: intelligenceSelection,
                        models: availableModels.filter(\.isDownloaded),
                        style: style,
                        openModels: openModels
                    )
                }
            }

            ContextWindowButton(usage: contextUsage)
                .padding(.trailing, 6)

            sendButton
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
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
        .buttonStyle(.plain)
        .disabled(!isSendEnabled)
        .animation(.easeOut(duration: 0.12), value: isSendEnabled)
        .help(showsStop ? "Stop (⌘.)" : (isGenerating ? "Send when the agent finishes" : "Send"))
        .accessibilityLabel(showsStop ? "Stop" : (isGenerating ? "Queue message" : "Send"))
    }

    private var isSendEnabled: Bool {
        isGenerating || canSend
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

    private var intelligenceSelection: Binding<LLMGenerationOptions.Intelligence> {
        Binding {
            generationOptions.intelligence
        } set: { intelligence in
            generationOptions.applyIntelligencePreset(intelligence)
        }
    }

    // MARK: - Suggestions

    /// What to suggest for the text being typed. Empty when there's nothing to suggest, which
    /// also hides the list.
    private var currentSuggestions: [ComposerSuggestion] {
        guard message != dismissedText else {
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
            return false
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

        Task {
            let attachment = await Task.detached(priority: .userInitiated) {
                AttachmentLoader.image(from: data, name: "Pasted image")
            }.value

            if let attachment {
                addAttachment(attachment)
            } else {
                showNotice("Couldn't read the pasted image.")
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

        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try AttachmentLoader.load(url) }
            }.value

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

// MARK: - Menus

private struct MenuChipLabel: View {
    let title: String?
    var detail: String?
    var systemImage: String?

    var body: some View {
        HStack(spacing: 5) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .medium))
            }

            if let title {
                Text(title)
            }

            if let detail {
                Text(detail)
                    .foregroundStyle(Color.mayuTertiary)
            }

            Image(systemName: "chevron.down")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(Color.mayuTertiary)
        }
    }
}

private struct AgentModeMenu: View {
    @Binding var selection: AgentMode

    var body: some View {
        Menu {
            Section("Read-only") {
                items(AgentMode.allCases.filter(\.isReadOnly))
            }

            Section("Can make changes") {
                items(AgentMode.allCases.filter { !$0.isReadOnly })
            }
        } label: {
            MenuChipLabel(title: selection.title, systemImage: selection.iconName)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.mayuQuiet)
        .fixedSize()
        .help("\(selection.subtitle). Press ⇧Tab to switch.")
        .accessibilityLabel("Mode: \(selection.title)")
    }

    private func items(_ modes: [AgentMode]) -> some View {
        ForEach(modes) { mode in
            // A toggle shows the checkmark and still leaves room for the icon.
            Toggle(isOn: Binding(
                get: { selection == mode },
                set: { _ in selection = mode }
            )) {
                Label(mode.title, systemImage: mode.iconName)
                Text(mode.subtitle)
            }
        }
    }
}

/// Chooses a model, grouped by engine, and how much effort it puts into replies.
private struct ModelMenu: View {
    @Binding var selectedModel: LLMModel
    @Binding var intelligence: LLMGenerationOptions.Intelligence
    /// Only models that are ready to use.
    let models: [LLMModel]
    let style: Style
    let openModels: () -> Void

    /// How much the button shows, from most to least.
    enum Style: CaseIterable {
        case nameAndIntelligence
        case name
        case icon
    }

    var body: some View {
        Menu {
            ForEach(LLMModel.Provider.allCases, id: \.self) { provider in
                let providerModels = models.filter { $0.provider == provider }

                if !providerModels.isEmpty {
                    Section(provider.rawValue) {
                        ForEach(providerModels) { model in
                            Toggle(model.displayName, isOn: Binding(
                                get: { selectedModel.id == model.id },
                                set: { _ in selectedModel = model }
                            ))
                        }
                    }
                }
            }

            Divider()

            Picker("Intelligence", selection: $intelligence) {
                ForEach(LLMGenerationOptions.Intelligence.allCases, id: \.self) { level in
                    Text(level.rawValue).tag(level)
                }
            }
            .pickerStyle(.menu)

            Button("Manage Models…", action: openModels)
        } label: {
            MenuChipLabel(
                title: style == .icon ? nil : (isReady ? selectedModel.compactDisplayName : "Choose a model"),
                detail: style == .nameAndIntelligence && isReady ? intelligence.rawValue : nil,
                systemImage: style == .icon ? "cpu" : nil
            )
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.mayuQuiet)
        .fixedSize()
        .help("\(selectedModel.displayName), \(intelligence.rawValue) intelligence")
        .accessibilityLabel("Model: \(selectedModel.displayName), intelligence: \(intelligence.rawValue)")
    }

    private var isReady: Bool {
        models.contains { $0.id == selectedModel.id }
    }
}

private extension LLMModel {
    /// Leaves out the parts of a name that are the same for nearly every model.
    /// Also shortens very long names. Setting a maximum width instead would make the menu that
    /// wide even for short names.
    var compactDisplayName: String {
        let name = [" Instruct 4-bit", " Instruct GGUF", " Instruct", " 4-bit", " GGUF"].reduce(displayName) {
            $0.replacingOccurrences(of: $1, with: "")
        }

        return name.count > 30 ? "\(name.prefix(18))…\(name.suffix(10))" : name
    }
}

// MARK: - Context window

struct ContextWindowUsage: Equatable {
    let usedTokens: Int
    let maxTokens: Int

    var fraction: Double {
        maxTokens > 0 ? min(max(Double(usedTokens) / Double(maxTokens), 0), 1) : 0
    }

    var isNearlyFull: Bool {
        fraction >= 0.85
    }
}

private struct ContextWindowButton: View {
    let usage: ContextWindowUsage
    @State private var isShowingDetails = false

    private var percentage: String {
        usage.fraction.formatted(.percent.precision(.fractionLength(0)))
    }

    var body: some View {
        Button {
            isShowingDetails.toggle()
        } label: {
            ProgressRing(
                progress: usage.fraction,
                color: usage.isNearlyFull ? .mayuCaution : .mayuSecondary
            )
            .frame(width: 15, height: 15)
            .frame(width: 28, height: 28)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help("\(percentage) of the context window used")
        .accessibilityLabel("Context window, \(percentage) used")
        .popover(isPresented: $isShowingDetails, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Context window")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Text(percentage)
                        .font(.mayuLabel)
                        .monospacedDigit()
                        .foregroundStyle(usage.isNearlyFull ? Color.mayuCaution : Color.mayuSecondary)
                }

                ProgressView(value: usage.fraction)
                    .tint(usage.isNearlyFull ? .mayuCaution : .primary)

                Text("About \(usage.usedTokens.formatted()) of \(usage.maxTokens.formatted()) tokens")
                    .font(.mayuCaption)
                    .monospacedDigit()
                    .foregroundStyle(Color.mayuSecondary)

                Text("When it’s full, the oldest messages are left out. Use /compact to summarize them instead.")
                    .font(.mayuCaption)
                    .foregroundStyle(Color.mayuSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
            .frame(width: 270)
        }
    }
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
