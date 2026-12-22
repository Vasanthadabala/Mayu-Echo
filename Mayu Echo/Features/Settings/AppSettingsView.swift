import SwiftUI

/// The sections of Settings, in the order of its sidebar.
enum SettingsPane: String, CaseIterable, Identifiable {
    case appearance, notifications, privacy
    case models, responses
    case agent, mcp, context, instructions
    case shortcuts

    static let storageKey = "mayu.settings.pane.v2"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .appearance: return "Appearance"
        case .notifications: return "Notifications"
        case .privacy: return "Privacy"
        case .models: return "Models"
        case .responses: return "Responses"
        case .agent: return "Agent"
        case .mcp: return "MCP servers"
        case .context: return "Context"
        case .instructions: return "Instructions"
        case .shortcuts: return "Shortcuts"
        }
    }

    var systemImage: String {
        switch self {
        case .appearance: return "paintpalette"
        case .notifications: return "bell"
        case .privacy: return "hand.raised"
        case .models: return "cpu"
        case .responses: return "slider.horizontal.3"
        case .agent: return "terminal"
        case .mcp: return "puzzlepiece.extension"
        case .context: return "text.page"
        case .instructions: return "text.document"
        case .shortcuts: return "keyboard"
        }
    }

    /// Sections in the same group are listed together, with a line between groups.
    var group: Int {
        switch self {
        case .appearance, .notifications, .privacy: return 0
        case .models, .responses: return 1
        case .agent, .mcp, .context, .instructions: return 2
        case .shortcuts: return 3
        }
    }

    /// What each section has, so search can find it.
    private var keywords: [String] {
        switch self {
        case .appearance: return ["theme", "dark", "light", "colour", "color", "width", "wide", "details", "suggestions"]
        case .notifications: return ["alert", "dock", "bounce", "background", "notification", "sound", "chime"]
        case .privacy: return ["data", "provider", "saved", "logs", "keychain", "api keys", "delete", "finder"]
        case .models: return ["engine", "default model", "load", "memory", "download", "storage", "folder", "mlx", "gguf"]
        case .responses: return ["intelligence", "effort", "reply length", "tokens", "temperature", "top p", "defaults", "pictures", "image quality"]
        case .agent: return ["editor", "tab", "completion", "suggest", "autocomplete", "build", "terminal", "commands", "approval", "allow", "run without asking", "auto", "web", "search", "internet", "browse", "helper agents", "subagents", "parallel"]
        case .mcp: return ["mcp", "server", "connector", "integration", "tools", "github", "cursor", "import", "plugin"]
        case .context: return ["context window", "context size", "memory", "project", "overview", "git", "status", "space", "tokens", "long chats", "compact", "summarize", "auto-compact"]
        case .instructions: return ["rules", "agents.md", "mayurules", "commands", "personal"]
        case .shortcuts: return ["keyboard", "keys"]
        }
    }

    /// The sections that have something matching `query`, or all of them if it's empty.
    static func matching(_ query: String) -> [SettingsPane] {
        let words = query.lowercased().split(separator: " ").map(String.init)

        guard !words.isEmpty else {
            return allCases
        }

        return allCases.filter { pane in
            let text = ([pane.title] + pane.keywords).joined(separator: " ").lowercased()
            return words.allSatisfy(text.contains)
        }
    }
}

/// Opens Settings in the window, at a section if one is given.
struct ShowSettingsAction {
    let action: (SettingsPane?) -> Void

    func callAsFunction(_ pane: SettingsPane? = nil) {
        action(pane)
    }
}

extension EnvironmentValues {
    @Entry var showSettings = ShowSettingsAction { _ in }
}

// MARK: - The panel

/// Settings, shown over the window: sections on the left with a search field,
/// and the chosen section's settings on the right.
struct SettingsOverlay: View {
    @Binding var pane: SettingsPane
    @Binding var isPresented: Bool
    /// For Privacy, which can delete them all.
    var chatCount = 0
    var deleteAllChats: () -> Void = {}
    @State private var query = ""
    @FocusState private var isSearchFocused: Bool

    private var panes: [SettingsPane] {
        SettingsPane.matching(query)
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black.opacity(0.3)
                    .ignoresSafeArea()
                    .contentShape(.rect)
                    .onTapGesture(perform: close)
                    .accessibilityHidden(true)

                panel
                    .frame(
                        width: min(max(proxy.size.width - 80, 600), 1_000),
                        height: min(max(proxy.size.height - 56, 440), 760)
                    )
                    // Switches and sliders in the app's ink, not the accent colour chosen in
                    // System Settings.
                    .tint(Color.mayuInk)
                    .mayuPopIn()
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .onAppear { isSearchFocused = true }
        .onKeyPress(.escape) {
            // The first Escape clears a search, as in a search field anywhere else.
            if query.isEmpty {
                close()
            } else {
                query = ""
            }

            return .handled
        }
        .onChange(of: query) {
            // Show a section that matches what's typed.
            if let first = panes.first, !panes.contains(pane) {
                pane = first
            }
        }
    }

    private var panel: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)

        return VStack(spacing: 0) {
            HStack {
                Text("Settings")
                    .font(.system(size: 15, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)

                Spacer()

                IconButton("Close (Esc)", systemImage: "xmark", size: 28, action: close)
            }
            .padding(.leading, 20)
            .padding(.trailing, 12)
            .frame(height: 52)

            Hairline()

            HStack(spacing: 0) {
                sidebar
                    .frame(width: 230)

                Rectangle()
                    .fill(Color.mayuHairline)
                    .frame(width: 1)

                ScrollView {
                    page
                        .padding(.horizontal, 28)
                        .padding(.vertical, 22)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                // Each section starts at the top.
                .id(pane)
            }
        }
        .background(Color.mayuSurface, in: shape)
        .clipShape(shape)
        .overlay { shape.strokeBorder(Color.mayuOutline) }
        .shadow(color: .black.opacity(0.25), radius: 30, y: 12)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Settings")
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.mayuSecondary)

                TextField("Search", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5))
                    .focused($isSearchFocused)
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(Color.mayuFill, in: .rect(cornerRadius: MayuMetrics.smallRadius, style: .continuous))

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(panes) { item in
                        if item.group != panes.first?.group,
                           let index = panes.firstIndex(of: item), panes[index - 1].group != item.group {
                            Hairline()
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                        }

                        SettingsSidebarRow(pane: item, isSelected: item == pane) {
                            pane = item
                        }
                    }

                    if panes.isEmpty {
                        Text("No settings match “\(query)”.")
                            .font(.mayuCaption)
                            .foregroundStyle(Color.mayuSecondary)
                            .padding(10)
                    }
                }
            }
            .scrollIndicators(.never)
        }
        .padding(12)
    }

    @ViewBuilder
    private var page: some View {
        switch pane {
        case .appearance: AppearanceSettings()
        case .notifications: NotificationSettings()
        case .privacy: PrivacySettings(chatCount: chatCount, deleteAllChats: deleteAllChats)
        case .models: ModelSettings()
        case .responses: ResponseSettings()
        case .agent: AgentSettings()
        case .mcp: MCPSettings()
        case .context: ContextSettings()
        case .instructions: InstructionSettings()
        case .shortcuts: ShortcutSettings()
        }
    }

    private func close() {
        isPresented = false
    }
}

private struct SettingsSidebarRow: View {
    let pane: SettingsPane
    let isSelected: Bool
    let select: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: select) {
            HStack(spacing: 10) {
                Image(systemName: pane.systemImage)
                    .font(.system(size: 14))
                    .frame(width: 18)
                    .accessibilityHidden(true)

                Text(pane.title)

                Spacer(minLength: 0)
            }
            .font(.system(size: 13.5))
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(
                isSelected ? Color.mayuFillStrong : (isHovered ? Color.mayuFill : .clear),
                in: .rect(cornerRadius: MayuMetrics.smallRadius, style: .continuous)
            )
            .contentShape(.rect)
            .animation(.mayuQuick, value: isSelected)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Rows

/// A page's title and its groups of rows.
struct SettingsSection<Content: View>: View {
    let title: String?
    var footer: String?
    @ViewBuilder let content: Content

    init(_ title: String? = nil, footer: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .padding(.bottom, 6)
                    .accessibilityAddTraits(.isHeader)
            }

            Group(subviews: content) { rows in
                ForEach(rows) { row in
                    if row.id != rows.first?.id {
                        Hairline()
                    }

                    row
                }
            }

            if let footer {
                Text(footer)
                    .font(.mayuCaption)
                    .foregroundStyle(Color.mayuSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
            }
        }
        .padding(.bottom, 26)
    }
}

/// A setting's title and what it does on the left, and its control on the right.
struct SettingsRow<Control: View>: View {
    @Environment(\.isEnabled) private var isEnabled
    let title: String
    var detail: String?
    var tag: String?
    @ViewBuilder let control: Control

    init(_ title: String, detail: String? = nil, tag: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title
        self.detail = detail
        self.tag = tag
        self.control = control()
    }

    var body: some View {
        HStack(spacing: 24) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.system(size: 13.5))

                    if let tag {
                        Tag(text: tag, color: .mayuSecondary)
                    }
                }

                if let detail {
                    Text(detail)
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color.mayuSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            // The control fades by itself when the row is off. The words fade with it.
            .opacity(isEnabled ? 1 : 0.45)

            Spacer(minLength: 12)

            control
        }
        .padding(.vertical, 12)
    }
}

struct SettingsToggleRow: View {
    let title: String
    let detail: String
    @Binding var isOn: Bool

    init(_ title: String, detail: String, isOn: Binding<Bool>) {
        self.title = title
        self.detail = detail
        _isOn = isOn
    }

    var body: some View {
        SettingsRow(title, detail: detail) {
            Toggle(title, isOn: $isOn)
                .toggleStyle(.switch)
                .labelsHidden()
        }
    }
}

/// A row's value when it can't be changed here.
struct SettingsValue: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(Color.mayuSecondary)
            .multilineTextAlignment(.trailing)
    }
}

/// A pop-up menu that ends where every other row's control does.
private extension View {
    func settingsMenu() -> some View {
        pickerStyle(.menu)
            .labelsHidden()
            .frame(width: 230, alignment: .trailing)
    }
}

// MARK: - Appearance, notifications, privacy

private struct AppearanceSettings: View {
    @EnvironmentObject private var appSettings: AppSettings
    @AppStorage(AppearancePreferences.wideConversationKey, store: AppEnvironment.defaults) private var isWide = false
    @AppStorage(AppearancePreferences.showSuggestionsKey, store: AppEnvironment.defaults) private var showsSuggestions = true
    @AppStorage("mayu.detailsShown.v1") private var showsDetails = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSection("Appearance") {
                SettingsRow("Theme", detail: "Follow your Mac, or always use dark or light.") {
                    Picker("Theme", selection: $appSettings.colorScheme) {
                        ForEach(AppColorScheme.allCases) { scheme in
                            Text(scheme.rawValue).tag(scheme)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }

                SettingsRow("Conversation width", detail: "Wide shows more of long code and tables on a big screen.") {
                    Picker("Conversation width", selection: $isWide) {
                        Text("Normal").tag(false)
                        Text("Wide").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
            }

            SettingsSection("Chats") {
                SettingsToggleRow(
                    "Show chat details",
                    detail: "The panel on the right with how full the context is, what the agent made, and the project’s changes. Also ⌥⌘I.",
                    isOn: $showsDetails
                )
                SettingsToggleRow(
                    "Suggest things to ask",
                    detail: "Show ideas like “Explain something” under the message box in a new chat.",
                    isOn: $showsSuggestions
                )
            }
        }
    }
}

private struct NotificationSettings: View {
    @EnvironmentObject private var appSettings: AppSettings
    /// Whether macOS lets Mayu Echo show notifications. Nil until checked.
    @State private var isAllowed: Bool?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSection(
                "When the agent finishes or needs you",
                footer: "Only while Mayu Echo is in the background, so nothing interrupts you while you’re watching."
            ) {
                SettingsToggleRow(
                    "Bounce the Dock icon",
                    detail: "Until you switch back to Mayu Echo.",
                    isOn: $appSettings.notifyWhenFinished
                )

                SettingsRow("Show a notification", detail: notificationDetail) {
                    Toggle("Show a notification", isOn: notificationsBinding)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }

                if appSettings.showNotifications, isAllowed == false {
                    SettingsRow(
                        "Notifications are off for Mayu Echo",
                        detail: "Allow them in System Settings › Notifications to see these."
                    ) {
                        Button("Open System Settings") {
                            if let url = AttentionAlert.systemSettingsURL {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .buttonStyle(.mayuSecondary)
                    }
                }

                SettingsRow("Play a sound", detail: "A short chime, even if the window is hidden.") {
                    HStack(spacing: 8) {
                        Button("Play", systemImage: "play.fill", action: AttentionAlert.playSound)
                            .labelStyle(.iconOnly)
                            .buttonStyle(.mayuQuiet)
                            .help("Hear it")

                        Toggle("Play a sound", isOn: $appSettings.playSoundWhenDone)
                            .toggleStyle(.switch)
                            .labelsHidden()
                    }
                }
            }
        }
        .task { isAllowed = await AttentionAlert.isAllowed() }
        // Back from System Settings, where they may just have been allowed.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { isAllowed = await AttentionAlert.isAllowed() }
        }
    }

    private var notificationDetail: String {
        "In Notification Centre, with the chat’s name: “\(AttentionAlert.body(for: .finished))” or “\(AttentionAlert.body(for: .needsApproval))”"
    }

    /// Asks macOS for permission when it's turned on.
    private var notificationsBinding: Binding<Bool> {
        Binding {
            appSettings.showNotifications
        } set: { isOn in
            appSettings.showNotifications = isOn

            if isOn {
                Task {
                    isAllowed = await AttentionAlert.requestPermission()
                }
            }
        }
    }
}

private struct PrivacySettings: View {
    @EnvironmentObject private var appSettings: AppSettings
    let chatCount: Int
    let deleteAllChats: () -> Void
    @State private var isConfirmingDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSection(
                "Where your data goes",
                footer: "With an API model, your messages and any project content the agent uses are sent to that provider, under its privacy policy. Models on this Mac send nothing anywhere. Mayu Echo doesn’t write prompts or replies to logs."
            ) {
                SettingsRow("Replies come from", detail: "The model that writes replies right now.") {
                    SettingsValue(text: replySource)
                }

                SettingsRow("Chats are saved", detail: "Your chats, projects, and settings stay in Mayu Echo’s folder.", tag: "Local only") {
                    HStack(spacing: 10) {
                        SettingsValue(text: "On this Mac")

                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL.applicationSupportDirectory])
                        }
                        .buttonStyle(.mayuSecondary)
                    }
                }

                SettingsRow("API keys", detail: "Each connection’s key is kept in your Mac’s keychain, never in a file.", tag: "Local only") {
                    SettingsValue(text: "In your keychain")
                }
            }

            SettingsSection("Your chats") {
                SettingsRow(
                    "Delete all chats",
                    detail: "Deletes every chat and its messages, in Chat and in your projects. Projects, folders, and your files stay."
                ) {
                    Button("Delete All…", role: .destructive) {
                        isConfirmingDelete = true
                    }
                    .buttonStyle(.mayuDestructive)
                    .disabled(chatCount == 0)
                }
            }
        }
        .confirmationDialog(
            chatCount == 1 ? "Delete your chat?" : "Delete all \(chatCount) chats?",
            isPresented: $isConfirmingDelete,
            titleVisibility: .visible
        ) {
            Button("Delete All Chats", role: .destructive, action: deleteAllChats)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes every chat and all its messages. Your projects and their files stay. You can’t undo this.")
        }
    }

    private var replySource: String {
        guard appSettings.preferredProvider == .api else {
            return "This Mac"
        }

        // An "API" connection can still be a server on this Mac, like Ollama.
        let config = APIProviderCatalog.all().first { config in appSettings.selectedModelID.map(config.offers) ?? false }

        guard let config else {
            return "An API provider"
        }

        return config.isLocalServer ? "A server on this Mac" : config.name
    }
}

// MARK: - Models

/// Every model in the catalog, with whether it's downloaded and what it needs in memory.
private func catalogModelsWithLocalStatus() -> [LLMModel] {
    let downloader = HuggingFaceModelDownloader()

    return LLMModelCatalog.allModels.map { model in
        switch model.provider {
        case .mlx: return downloader.modelWithLocalStatus(model)
        case .llamaCpp: return downloader.ggufModelWithLocalStatus(model)
        case .api: return model
        }
    }
}

private struct ModelSettings: View {
    @EnvironmentObject private var appSettings: AppSettings
    @State private var models: [LLMModel] = []
    @State private var storageUsed: String?

    private var readyModels: [LLMModel] {
        models.filter { $0.isDownloaded && $0.provider == appSettings.preferredProvider }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSection("Default model") {
                SettingsRow("Engine", detail: "Where new chats run their model.") {
                    Picker("Engine", selection: Binding(
                        get: { appSettings.preferredProvider },
                        set: { appSettings.selectProvider($0, availableModels: models) }
                    )) {
                        ForEach(LLMModel.Provider.allCases, id: \.self) { provider in
                            Text(provider.rawValue).tag(provider)
                        }
                    }
                    .settingsMenu()
                }

                SettingsRow("Model", detail: "Used until you choose another under the message box.") {
                    if readyModels.isEmpty {
                        SettingsValue(text: "None ready. Add one in Models.")
                    } else {
                        Picker("Model", selection: selectedModelID) {
                            ForEach(readyModels) { model in
                                Text(model.displayName).tag(Optional(model.id))
                            }
                        }
                        .settingsMenu()
                    }
                }
            }

            SettingsSection("Models on this Mac") {
                SettingsToggleRow(
                    "Load automatically",
                    detail: "Load the model when you send a message. If off, load it first in Models.",
                    isOn: $appSettings.autoLoadSelectedModel
                )
                SettingsToggleRow(
                    "Keep in memory",
                    detail: "Reply faster. Turn off to free up memory after each reply.",
                    isOn: $appSettings.keepModelLoaded
                )
            }

            SettingsSection("Downloads") {
                SettingsToggleRow(
                    "Show downloaded models first",
                    detail: "List models that are ready to use above the others.",
                    isOn: $appSettings.preferDownloadedModels
                )
                SettingsToggleRow(
                    "Ask before downloading",
                    detail: "Models can be several gigabytes.",
                    isOn: $appSettings.confirmBeforeDownloads
                )

                SettingsRow("Storage used", detail: "Space the downloaded models take up.") {
                    if let storageUsed {
                        SettingsValue(text: storageUsed)
                    } else {
                        InlineSpinner()
                    }
                }

                SettingsRow("Model folders", detail: "Where downloaded models are kept.") {
                    HStack(spacing: 6) {
                        Button("MLX") { reveal(HuggingFaceModelDownloader.mlxModelsDirectoryURL) }
                        Button("GGUF") { reveal(HuggingFaceModelDownloader.ggufModelsDirectoryURL) }
                    }
                    .buttonStyle(.mayuSecondary)
                }
            }
        }
        .task { await load() }
        .onReceive(NotificationCenter.default.publisher(for: APIProviderCatalog.didChange)) { _ in
            Task { await load() }
        }
    }

    private var selectedModelID: Binding<LLMModel.ID?> {
        Binding {
            readyModels.contains { $0.id == appSettings.selectedModelID }
                ? appSettings.selectedModelID
                : readyModels.first?.id
        } set: { id in
            if let model = readyModels.first(where: { $0.id == id }) {
                appSettings.selectModel(model)
            }
        }
    }

    private func load() async {
        models = catalogModelsWithLocalStatus()

        // Adds up the size of every file, which takes a while for large models.
        storageUsed = await Task.detached(priority: .utility) {
            HuggingFaceModelDownloader.totalDownloadedModelsSize()
        }.value
    }

    private func reveal(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

// MARK: - Responses

private struct ResponseSettings: View {
    @EnvironmentObject private var appSettings: AppSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSection(
                "Intelligence",
                footer: "Higher levels think harder, if the model supports it. They also see more of your project and write longer replies, so they’re slower and can cost much more. Changing this resets the options below."
            ) {
                SettingsRow("Intelligence", detail: "For new chats. Each chat keeps its own, chosen under the message box.") {
                    Picker("Intelligence", selection: Binding(
                        get: { appSettings.generationOptions.intelligence },
                        set: { appSettings.generationOptions.applyIntelligencePreset($0) }
                    )) {
                        ForEach(LLMGenerationOptions.Intelligence.allCases, id: \.self) { level in
                            Text(level.rawValue).tag(level)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
            }

            SettingsSection(
                "Fine-tuning",
                footer: "Reply length includes the model’s thinking. If your model allows less, its own limit is used. Models on this Mac think for up to 4K, 6K or 8K tokens at Medium, High and Max, then answer in up to 8K. With a 128K context window, they think for up to 4K, 8K or 12K and answer in up to 16K. Some models that think ignore temperature and Top P."
            ) {
                SettingsRow("Maximum reply length", detail: "The longest reply, thinking included.") {
                    Picker("Maximum reply length", selection: $appSettings.generationOptions.maxTokens) {
                        ForEach(replyLengths, id: \.self) { length in
                            Text("\(length.formatted()) tokens").tag(length)
                        }
                    }
                    .settingsMenu()
                }

                slider(
                    "Temperature",
                    detail: "Lower is more focused. Higher is more varied.",
                    value: $appSettings.generationOptions.temperature,
                    range: 0...1
                )
                slider(
                    "Top P",
                    detail: "Lower considers only the most likely words.",
                    value: $appSettings.generationOptions.topP,
                    range: 0.1...1
                )

                SettingsRow("Restore defaults", detail: "Medium intelligence, with its usual options.") {
                    Button("Restore") {
                        appSettings.generationOptions = LLMGenerationOptions()
                    }
                    .buttonStyle(.mayuSecondary)
                    .disabled(appSettings.generationOptions == LLMGenerationOptions())
                }
            }
        }
    }

    /// Includes the current length, in case it was set in an earlier version.
    private var replyLengths: [Int] {
        let lengths: Set = [
            1_024, 2_048, 4_096, 8_192, 16_384, 32_768, 65_536, 128_000,
            appSettings.generationOptions.maxTokens
        ]
        return lengths.sorted()
    }

    private func slider(
        _ title: String,
        detail: String,
        value: Binding<Double>,
        range: ClosedRange<Double>
    ) -> some View {
        SettingsRow(title, detail: detail) {
            SettledSlider(title: title, value: value, range: range)
        }
    }
}

/// A slider that saves its value when the drag ends. Saving on every step of a drag wrote the
/// settings and redrew every open chat dozens of times a second.
private struct SettledSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>

    /// The value while it's being dragged.
    @State private var dragged: Double?
    @State private var isDragging = false

    var body: some View {
        HStack(spacing: 10) {
            Slider(
                value: Binding(
                    get: { dragged ?? value },
                    set: { newValue in
                        if isDragging {
                            dragged = newValue
                        } else {
                            // Keyboard and VoiceOver changes have no drag to end.
                            value = newValue
                        }
                    }
                ),
                in: range
            ) {
                Text(title)
            } onEditingChanged: { editing in
                isDragging = editing

                if !editing, let dragged {
                    value = dragged
                    self.dragged = nil
                }
            }
            .labelsHidden()
            .frame(width: 180)

            Text((dragged ?? value).formatted(.number.precision(.fractionLength(2))))
                .font(.system(size: 13))
                .monospacedDigit()
                .foregroundStyle(Color.mayuSecondary)
                .frame(width: 36, alignment: .trailing)
        }
    }
}

// MARK: - Agent

private struct AgentSettings: View {
    @EnvironmentObject private var appSettings: AppSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSection("Agent") {
                SettingsToggleRow(
                    "Build to check changes",
                    detail: "After editing, the agent builds the project and fixes any errors it caused.",
                    isOn: $appSettings.verifyEditsByBuilding
                )
                SettingsToggleRow(
                    "Helper agents",
                    detail: "For big jobs, like scanning the whole project, the agent can run up to 6 helpers at once, each reading a different part. Much faster, but uses more tokens. API models only.",
                    isOn: $appSettings.allowParallelAgents
                )
            }

            SettingsSection(
                "Editor",
                footer: "Uses the chat’s model. Suggestions with a model on this Mac pause while the chat is writing a reply."
            ) {
                SettingsToggleRow(
                    "Suggest code as you type",
                    detail: "In Files, the editor shows what might come next in gray. Press Tab to accept it.",
                    isOn: $appSettings.suggestCode
                )
            }

            SettingsSection(
                "Web",
                footer: "Each chat uses only its own connection, never another one’s key. Chats with a Google model search Google through their own connection, and Google counts the searches toward its usage. Every other chat, including ones with a model on this Mac, searches DuckDuckGo from your Mac, with no key. Pages are opened from your Mac, without your cookies. Addresses on this Mac or your local network are never opened."
            ) {
                SettingsToggleRow(
                    "Search the web and open pages",
                    detail: "Lets models that can use tools look things up, in every chat and mode.",
                    isOn: $appSettings.allowWebAccess
                )
            }

            SettingsSection(
                "Terminal",
                footer: "Commands that look risky, like deleting files or force-pushing, always need your approval."
            ) {
                SettingsToggleRow(
                    "Allow terminal commands",
                    detail: "Let the agent suggest commands, and run your own with /terminal or $.",
                    isOn: $appSettings.allowTerminalCommands
                )
                SettingsToggleRow(
                    "Always ask before running",
                    detail: "Approve the agent’s commands, even in Auto mode.",
                    isOn: $appSettings.requireTerminalConfirmation
                )
                .disabled(!appSettings.allowTerminalCommands)
            }

            CommandAllowlistSection(commands: $appSettings.commandAllowlist)
                .disabled(!appSettings.allowTerminalCommands)
        }
    }
}

/// Adds and removes commands that can run without approval.
private struct CommandAllowlistSection: View {
    @Binding var commands: [String]
    @State private var draft = ""

    private var newCommand: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Why this entry would never match, so the user isn't left wondering why it still asks.
    private var problem: String? {
        guard !newCommand.isEmpty else {
            return nil
        }

        if CommandPolicy.riskReason(for: newCommand) != nil {
            return "Risky commands always need approval, so this can’t be added."
        }

        if CommandPolicy.containsShellOperators(newCommand) {
            return "Commands with symbols like &&, |, >, or $ always need approval, so this can’t be added."
        }

        return nil
    }

    var body: some View {
        SettingsSection(
            "Run without asking",
            footer: problem ?? "“npm test” also allows “npm test -- --watch”, but never anything joined with &&, ;, or |."
        ) {
            ForEach(commands, id: \.self) { command in
                HStack {
                    Text(command)
                        .font(.mayuCodeText)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer()

                    IconButton("Ask again before running \(command)", systemImage: "minus.circle", size: 22) {
                        commands.removeAll { $0 == command }
                    }
                }
                .padding(.vertical, 8)
            }

            HStack(spacing: 8) {
                TextField("New command", text: $draft, prompt: Text("npm test"))
                    .textFieldStyle(.plain)
                    .labelsHidden()
                    .font(.mayuCodeText)
                    .onSubmit(add)
                    .padding(.horizontal, 9)
                    .frame(height: 28)
                    .mayuField()

                Button("Add", action: add)
                    .buttonStyle(.mayuSecondary)
                    .disabled(newCommand.isEmpty || problem != nil)
            }
            .padding(.vertical, 10)
        }
    }

    private func add() {
        guard !newCommand.isEmpty, problem == nil else {
            return
        }

        if !commands.contains(newCommand) {
            commands.append(newCommand)
        }

        draft = ""
    }
}

// MARK: - Context

private struct ContextSettings: View {
    @EnvironmentObject private var appSettings: AppSettings
    @State private var models: [LLMModel] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSection(
                "Size",
                footer: LocalContextSize.note(
                    for: models,
                    chosen: appSettings.localContextSize,
                    physicalMemory: ProcessInfo.processInfo.physicalMemory
                )
            ) {
                SettingsRow(
                    "Context window",
                    detail: "For models on this Mac, how much they can keep in mind at once. Auto uses the most the model supports and this Mac’s memory allows, up to 32K (16K for GGUF models)."
                ) {
                    Picker("Context window", selection: $appSettings.localContextSize) {
                        Text("Auto").tag(Int?.none)

                        ForEach(LocalContextSize.choices, id: \.self) { size in
                            Text(LocalContextSize.label(size)).tag(Optional(size))
                        }
                    }
                    .settingsMenu()
                }

                SettingsRow(
                    "Project overview size",
                    detail: "The most the project’s file list, rules and Git status can take, in tokens. They only get the room your chat leaves."
                ) {
                    Picker("Project overview size", selection: $appSettings.contextTokenBudget) {
                        ForEach(AppSettings.projectOverviewSizes, id: \.self) { size in
                            Text(LocalContextSize.label(size)).tag(size)
                        }
                    }
                    .settingsMenu()
                }
                .disabled(!appSettings.includeProjectContext)
            }

            SettingsSection(
                "Project",
                footer: "The overview is sent with each message so the agent knows the project. The agent still opens any file it needs, so its size doesn’t limit how much it can read. To include your changes, type @diff in a message."
            ) {
                SettingsToggleRow(
                    "Include the project",
                    detail: "Add its list of files and its rules to each request.",
                    isOn: $appSettings.includeProjectContext
                )
                SettingsToggleRow(
                    "Include Git status",
                    detail: "Add the branch, the names of changed files, and recent commits.",
                    isOn: $appSettings.includeGitChanges
                )
                .disabled(!appSettings.includeProjectContext)
            }

            SettingsSection(
                "Long chats",
                footer: "Nothing is deleted from the chat. To summarize sooner, type /compact, or use Summarize in a chat’s details."
            ) {
                SettingsToggleRow(
                    "Summarize automatically",
                    detail: "When a chat nearly fills the context window, its earlier messages are summarized before the next reply. If off, the oldest messages are left out instead.",
                    isOn: $appSettings.autoCompact
                )
            }
        }
        .task { models = catalogModelsWithLocalStatus() }
    }
}

// MARK: - Instructions

private struct InstructionSettings: View {
    @EnvironmentObject private var appSettings: AppSettings
    /// What's typed, saved after a pause. Saving on every keystroke made every open window
    /// re-apply its settings.
    @State private var draft: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSection("Your setup") {
                VStack(alignment: .leading, spacing: 10) {
                    SettingsRow(
                        "Personal instructions",
                        detail: "Added to every chat. For example, your coding style or how you like answers.",
                        tag: "Local only"
                    ) {
                        EmptyView()
                    }
                    .padding(.bottom, -12)

                    TextEditor(text: Binding(
                        get: { draft ?? appSettings.userRules },
                        set: { draft = $0 }
                    ))
                    .font(.mayuLabel)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(height: 150)
                    .mayuField()
                    .accessibilityLabel("Personal instructions")
                    .task(id: draft) {
                        guard let draft, draft != appSettings.userRules else {
                            return
                        }

                        try? await Task.sleep(for: .milliseconds(400))

                        if !Task.isCancelled {
                            appSettings.userRules = draft
                        }
                    }
                    .onDisappear {
                        if let draft, draft != appSettings.userRules {
                            appSettings.userRules = draft
                        }
                    }
                }
                .padding(.bottom, 12)
            }

            SettingsSection(
                "From your project",
                footer: "Only the first instructions file found is used. Each .md file in the commands folder becomes a command, and $ARGUMENTS is replaced with what you type after it. Instructions, rules and commands set up for other coding tools are read too."
            ) {
                files("Instructions", detail: "Read at the start of every chat.", ["AGENTS.md", ".mayurules"])
                files("Rules", detail: "Used when they apply to the files involved.", [".mayu/rules"])
                files("Custom / commands", detail: "Your own commands for the message box.", [".mayu/commands"])
            }
        }
    }

    private func files(_ title: String, detail: String, _ paths: [String]) -> some View {
        SettingsRow(title, detail: detail) {
            Text(paths.joined(separator: "\n"))
                .font(.mayuCodeSmall)
                .foregroundStyle(Color.mayuSecondary)
                .lineSpacing(3)
                .multilineTextAlignment(.trailing)
                .fixedSize()
                .textSelection(.enabled)
        }
    }
}

// MARK: - Shortcuts

private struct ShortcutSettings: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSection("Anywhere") {
                shortcut("New chat", "⌘N")
                shortcut("New window", "⇧⌘N")
                shortcut("Search", "⌘K")
                shortcut("Find in the chat", "⌘F")
                shortcut("Copy the last reply", "⇧⌘C")
                shortcut("Show or hide the sidebar", "⌃⌘S")
                shortcut("Switch to Chat", "⌘1")
                shortcut("Switch to Code", "⌘2")
                shortcut("Go back or forward", "⌘[ or ⌘]")
                shortcut("Go to the message box", "⌘L")
                shortcut("Previous chat", "⌥⌘↑")
                shortcut("Next chat", "⌥⌘↓")
                shortcut("Review changes", "⇧⌘G")
                shortcut("Browse files", "⇧⌘E")
                shortcut("Show the terminal", "⌘J")
                shortcut("Show chat details", "⌥⌘I")
                shortcut("Stop the agent", "⌘.")
                shortcut("Accept the first edit, command, or answer waiting", "⌘↩")
                shortcut("Settings", "⌘,")
            }

            SettingsSection("In the message box") {
                shortcut("Send, or queue if the agent is busy", "↩")
                shortcut("New line", "⇧↩")
                shortcut("Stop the reply, when the box is empty", "⎋")
                shortcut("Earlier or later messages you sent, when the box is empty", "↑ or ↓")
                shortcut("Switch mode", "⇧⇥")
                shortcut("Choose a recent model, with the model menu open", "1–4")
                shortcut("Choose a mode, with the mode menu open", "1–5")
                shortcut("Use a command", "/")
                shortcut("Mention a file, folder, or web page", "@")
                shortcut("Mention certain lines", "@File.swift:10-20")
                shortcut("Mention uncommitted changes", "@diff")
            }

            SettingsSection("In the file editor") {
                shortcut("Save", "⌘S")
                shortcut("Find in the file", "⌘F")
                shortcut("Accept a suggestion", "⇥")
                shortcut("Indent or outdent the selected lines", "⌘] or ⌘[")
                shortcut("Edit the selected lines, or write code here", "⌘K")
                shortcut("Keep an edit", "⌘↩")
                shortcut("Reject an edit, or hide a suggestion", "⎋")
            }
        }
    }

    private func shortcut(_ title: String, _ keys: String) -> some View {
        // Two shortcuts, like "⌘[ or ⌘]", each get their own key.
        let choices = keys.components(separatedBy: " or ")

        return SettingsRow(title) {
            HStack(spacing: 5) {
                ForEach(Array(choices.enumerated()), id: \.offset) { index, choice in
                    if index > 0 {
                        Text("or")
                            .font(.mayuCaption)
                            .foregroundStyle(Color.mayuTertiary)
                    }

                    KeyHint(choice)
                }
            }
        }
        .padding(.vertical, -4)
    }
}
