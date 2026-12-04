import SwiftUI

/// The Settings window (⌘,).
struct AppSettingsView: View {
    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") { GeneralSettings() }
            Tab("Models", systemImage: "cpu") { ModelSettings() }
            Tab("Responses", systemImage: "slider.horizontal.3") { ResponseSettings() }
            Tab("Agent", systemImage: "terminal") { AgentSettings() }
            Tab("Context", systemImage: "text.page") { ContextSettings() }
            Tab("Rules", systemImage: "checklist") { RuleSettings() }
            Tab("Shortcuts", systemImage: "keyboard") { ShortcutSettings() }
        }
        .frame(width: 660, height: 600)
    }
}

/// A toggle with a short explanation under its title.
private struct SettingToggle: View {
    let title: String
    let detail: String
    @Binding var isOn: Bool

    init(_ title: String, detail: String, isOn: Binding<Bool>) {
        self.title = title
        self.detail = detail
        _isOn = isOn
    }

    var body: some View {
        Toggle(isOn: $isOn) {
            Text(title)
            Text(detail)
        }
    }
}

/// A number of tokens, lined up with the other values.
private struct TokenStepper: View {
    let title: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    let step: Int

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                Text("\(value.formatted()) tokens")
                    .monospacedDigit()

                Stepper(title, value: $value, in: range, step: step)
                    .labelsHidden()
            }
        }
    }
}

// MARK: - General

private struct GeneralSettings: View {
    @EnvironmentObject private var appSettings: AppSettings

    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Theme", selection: $appSettings.colorScheme) {
                    ForEach(AppColorScheme.allCases) { scheme in
                        Text(scheme.rawValue).tag(scheme)
                    }
                }
                .pickerStyle(.segmented)
            }

            Section("Alerts") {
                SettingToggle(
                    "Alert me in the background",
                    detail: "Bounce the Dock icon when the agent finishes or needs approval.",
                    isOn: $appSettings.notifyWhenFinished
                )
            }

            Section {
                LabeledContent("Replies come from", value: replySource)
                LabeledContent("Chats are saved", value: "On this Mac")
            } header: {
                Text("Privacy")
            } footer: {
                Text("With an API model, your messages and any project content the agent uses are sent to that provider. Mayu Echo doesn’t write prompts or replies to logs.")
            }
        }
        .formStyle(.grouped)
    }

    private var replySource: String {
        guard appSettings.preferredProvider == .api else {
            return "This Mac"
        }

        // An "API" connection can still be a server on this Mac, like Ollama.
        let config = APIProviderCatalog.all().first { $0.llmModelID == appSettings.selectedModelID }

        guard let config else {
            return "An API provider"
        }

        return config.isLocalServer ? "A server on this Mac" : config.name
    }
}

// MARK: - Models

private struct ModelSettings: View {
    @EnvironmentObject private var appSettings: AppSettings
    @State private var models: [LLMModel] = []
    @State private var storageUsed: String?

    private var readyModels: [LLMModel] {
        models.filter { $0.isDownloaded && $0.provider == appSettings.preferredProvider }
    }

    var body: some View {
        Form {
            Section("Default model") {
                Picker("Engine", selection: Binding(
                    get: { appSettings.preferredProvider },
                    set: { appSettings.selectProvider($0, availableModels: models) }
                )) {
                    ForEach(LLMModel.Provider.allCases, id: \.self) { provider in
                        Text(provider.rawValue).tag(provider)
                    }
                }

                if readyModels.isEmpty {
                    LabeledContent("Model", value: "None ready. Add one in Models.")
                } else {
                    Picker("Model", selection: selectedModelID) {
                        ForEach(readyModels) { model in
                            Text(model.displayName).tag(Optional(model.id))
                        }
                    }
                }
            }

            Section("Models on this Mac") {
                SettingToggle(
                    "Load automatically",
                    detail: "Load the model when you send a message. If off, load it first in Models.",
                    isOn: $appSettings.autoLoadSelectedModel
                )
                SettingToggle(
                    "Keep in memory",
                    detail: "Reply faster. Turn off to free up memory after each reply.",
                    isOn: $appSettings.keepModelLoaded
                )
            }

            Section("Downloads") {
                SettingToggle(
                    "Show downloaded models first",
                    detail: "List models that are ready to use above the others.",
                    isOn: $appSettings.preferDownloadedModels
                )
                SettingToggle(
                    "Ask before downloading",
                    detail: "Models can be several gigabytes.",
                    isOn: $appSettings.confirmBeforeDownloads
                )

                LabeledContent("Storage used") {
                    if let storageUsed {
                        Text(storageUsed)
                    } else {
                        InlineSpinner()
                    }
                }

                LabeledContent("Model folders") {
                    Button("MLX") { reveal(HuggingFaceModelDownloader.mlxModelsDirectoryURL) }
                    Button("GGUF") { reveal(HuggingFaceModelDownloader.ggufModelsDirectoryURL) }
                }
            }
        }
        .formStyle(.grouped)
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
        let downloader = HuggingFaceModelDownloader()

        models = LLMModelCatalog.allModels.map { model in
            switch model.provider {
            case .mlx: return downloader.modelWithLocalStatus(model)
            case .llamaCpp: return downloader.ggufModelWithLocalStatus(model)
            case .api: return model
            }
        }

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
        Form {
            Section {
                Picker("Intelligence", selection: Binding(
                    get: { appSettings.generationOptions.intelligence },
                    set: { appSettings.generationOptions.applyIntelligencePreset($0) }
                )) {
                    ForEach(LLMGenerationOptions.Intelligence.allCases, id: \.self) { level in
                        Text(level.rawValue).tag(level)
                    }
                }
                .pickerStyle(.segmented)
            } footer: {
                Text("Higher levels think harder, if the model supports it. They also see more of your project and can write longer replies. They can be slower and cost much more, especially Max. Changing this resets the options below.")
            }

            Section {
                Picker("Maximum reply length", selection: $appSettings.generationOptions.maxTokens) {
                    ForEach(replyLengths, id: \.self) { length in
                        Text("\(length.formatted()) tokens").tag(length)
                    }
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
            } header: {
                Text("Fine-tuning")
            } footer: {
                Text("Reply length includes the model’s thinking. If your model allows less, its own limit is used. Models on this Mac use up to a quarter of their context. Some models that think ignore temperature and Top P.")
            }

            Section {
                Button("Restore Defaults") {
                    appSettings.generationOptions = LLMGenerationOptions()
                }
                .disabled(appSettings.generationOptions == LLMGenerationOptions())
            }
        }
        .formStyle(.grouped)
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
        LabeledContent {
            HStack(spacing: 10) {
                Slider(value: value, in: range) {
                    Text(title)
                }
                .labelsHidden()
                .frame(width: 180)

                Text(value.wrappedValue.formatted(.number.precision(.fractionLength(2))))
                    .monospacedDigit()
                    .frame(width: 36, alignment: .trailing)
            }
        } label: {
            Text(title)
            Text(detail)
        }
    }
}

// MARK: - Agent

private struct AgentSettings: View {
    @EnvironmentObject private var appSettings: AppSettings

    var body: some View {
        Form {
            Section {
                SettingToggle(
                    "Build to check changes",
                    detail: "After editing, the agent builds the project and fixes any errors it caused.",
                    isOn: $appSettings.verifyEditsByBuilding
                )
            }

            Section {
                SettingToggle(
                    "Allow terminal commands",
                    detail: "Let the agent suggest commands, and run your own with /terminal or $.",
                    isOn: $appSettings.allowTerminalCommands
                )
                SettingToggle(
                    "Always ask before running",
                    detail: "Approve the agent’s commands, even in Auto mode.",
                    isOn: $appSettings.requireTerminalConfirmation
                )
                .disabled(!appSettings.allowTerminalCommands)
            } header: {
                Text("Terminal")
            } footer: {
                Text("Commands that look risky, like deleting files or force-pushing, always need your approval.")
            }

            CommandAllowlistSection(commands: $appSettings.commandAllowlist)
                .disabled(!appSettings.allowTerminalCommands)
        }
        .formStyle(.grouped)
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
        Section {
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
            }

            HStack {
                TextField("New command", text: $draft, prompt: Text("npm test"))
                    .labelsHidden()
                    .font(.mayuCodeText)
                    .onSubmit(add)

                Button("Add", action: add)
                    .disabled(newCommand.isEmpty || problem != nil)
            }
        } header: {
            Text("Run without asking")
        } footer: {
            if let problem {
                Text(problem)
                    .foregroundStyle(Color.mayuCaution)
            } else {
                Text("“npm test” also allows “npm test -- --watch”, but never anything joined with &&, ;, or |.")
            }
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

    var body: some View {
        Form {
            Section {
                SettingToggle(
                    "Include the project",
                    detail: "Add its list of files and its rules to each request.",
                    isOn: $appSettings.includeProjectContext
                )
                SettingToggle(
                    "Include Git status",
                    detail: "Add the branch, the names of changed files, and recent commits.",
                    isOn: $appSettings.includeGitChanges
                )
                .disabled(!appSettings.includeProjectContext)

                TokenStepper(
                    title: "Most space the project can use",
                    value: $appSettings.contextTokenBudget,
                    range: 4_096...65_536,
                    step: 4_096
                )
                .disabled(!appSettings.includeProjectContext)
            } header: {
                Text("Project")
            } footer: {
                Text("This is mostly the list of files. The agent opens files as it needs them, so this doesn’t limit how much it can read. Nor is it the model’s context window, which you can set for each API connection in Models. To include your changes, type @diff in a message.")
            }

            Section("Long chats") {
                Text("When a chat no longer fits, older results and then the oldest messages are left out of requests. Nothing is deleted from the chat. Use /compact to keep a summary instead.")
                    .foregroundStyle(Color.mayuSecondary)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Rules

private struct RuleSettings: View {
    @EnvironmentObject private var appSettings: AppSettings
    /// What's typed, saved after a pause. Saving on every keystroke made every open window
    /// re-apply its settings.
    @State private var draft: String?

    var body: some View {
        Form {
            Section {
                TextEditor(text: Binding(
                    get: { draft ?? appSettings.userRules },
                    set: { draft = $0 }
                ))
                    .font(.mayuLabel)
                    .scrollContentBackground(.hidden)
                    .frame(height: 150)
                    .accessibilityLabel("Your rules")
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
            } header: {
                Text("Your rules")
            } footer: {
                Text("Added to every chat. For example, your coding style or how you like answers.")
            }

            Section {
                files("Instructions", ["AGENTS.md", "CLAUDE.md", ".cursorrules", ".mayurules"])
                files("Rules", [".mayu/rules", ".cursor/rules"])
                files("Custom / commands", [".mayu/commands", ".cursor/commands", ".claude/commands"])
            } header: {
                Text("From your project")
            } footer: {
                Text("Only the first instructions file found is used. Each .md file in a commands folder becomes a command, and $ARGUMENTS is replaced with what you type after it.")
            }
        }
        .formStyle(.grouped)
    }

    private func files(_ title: String, _ paths: [String]) -> some View {
        LabeledContent(title) {
            Text(paths.joined(separator: "\n"))
                .font(.mayuCodeSmall)
                .lineSpacing(3)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }
}

// MARK: - Shortcuts

private struct ShortcutSettings: View {
    var body: some View {
        Form {
            Section("Anywhere") {
                shortcut("New chat", "⌘N")
                shortcut("New window", "⇧⌘N")
                shortcut("Search", "⌘K")
                shortcut("Switch to Chat", "⌘1")
                shortcut("Switch to Code", "⌘2")
                shortcut("Go back or forward", "⌘[ or ⌘]")
                shortcut("Go to the message box", "⌘L")
                shortcut("Previous chat", "⌥⌘↑")
                shortcut("Next chat", "⌥⌘↓")
                shortcut("Review changes", "⇧⌘G")
                shortcut("Browse files", "⇧⌘E")
                shortcut("Stop the agent", "⌘.")
                shortcut("Settings", "⌘,")
            }

            Section("In the message box") {
                shortcut("Send, or queue if the agent is busy", "↩")
                shortcut("New line", "⇧↩")
                shortcut("Switch mode", "⇧⇥")
                shortcut("Use a command", "/")
                shortcut("Mention a file, folder, or web page", "@")
                shortcut("Mention certain lines", "@File.swift:10-20")
                shortcut("Mention uncommitted changes", "@diff")
            }
        }
        .formStyle(.grouped)
    }

    private func shortcut(_ title: String, _ keys: String) -> some View {
        LabeledContent(title) {
            KeyHint(keys)
        }
    }
}
