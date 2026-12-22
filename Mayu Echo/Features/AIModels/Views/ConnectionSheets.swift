import SwiftUI
import UniformTypeIdentifiers

/// An API connection that's being added or edited.
struct APIProviderDraft: Identifiable {
    var id = UUID().uuidString
    var name = ""
    var baseURL = ""
    var format = APIProviderFormat.openAICompatible
    var modelID = ""
    var apiKey = ""
    var isNew = true
    /// Text rather than a number, so the field can be empty ("use the default").
    var contextLength = ""
    var service: APIService?
    var googleCloudProject = ""
    var googleCloudLocation = ""
    var googleCloudAuth: GoogleCloudAuth?
    /// Offers every model the server lists, kept up to date.
    var followsServerList = false
    var freeModelsOnly = false

    var config: APIProviderConfig {
        func optional(_ text: String) -> String? {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        return APIProviderConfig(
            id: id,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            baseURL: service == nil ? ServerAddress.baseURL(from: baseURL) : baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            format: format,
            modelID: modelID.trimmingCharacters(in: .whitespacesAndNewlines),
            contextLength: TokenCount.parse(contextLength),
            service: service,
            googleCloudProject: optional(googleCloudProject),
            googleCloudLocation: optional(googleCloudLocation),
            googleCloudAuth: googleCloudAuth,
            followsServerList: followsServerList ? true : nil,
            freeModelsOnly: followsServerList && freeModelsOnly ? true : nil
        )
    }

    /// Whether the context window is empty, which uses the default, or a size that works.
    var hasValidContextLength: Bool {
        contextLength.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || config.usableContextLength != nil
    }
}

extension APIProviderDraft {
    init(editing config: APIProviderConfig) {
        self.init(
            id: config.id,
            name: config.name,
            baseURL: config.baseURL,
            format: config.format,
            modelID: config.modelID,
            apiKey: APIProviderCatalog.apiKey(for: config) ?? "",
            isNew: false,
            contextLength: config.usableContextLength.map(String.init) ?? "",
            service: config.service,
            googleCloudProject: config.googleCloudProject ?? "",
            googleCloudLocation: config.googleCloudLocation ?? "",
            googleCloudAuth: config.googleCloudAuth,
            followsServerList: config.followsServerList == true,
            freeModelsOnly: config.freeModelsOnly == true
        )
    }
}

/// The layout shared by every setup sheet.
struct SetupSheet<Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    var confirmTitle = "Save"
    var isValid = true
    var height: CGFloat = 480
    /// Nil for a sheet that has nothing to confirm, which shows Done instead.
    var confirm: (() -> Void)?
    @ViewBuilder let content: Content

    var body: some View {
        NavigationStack {
            Form {
                content
            }
            .formStyle(.grouped)
            .navigationTitle(title)
            .toolbar {
                if let confirm {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }

                    ToolbarItem(placement: .confirmationAction) {
                        Button(confirmTitle) {
                            confirm()
                        }
                        .disabled(!isValid)
                    }
                } else {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
            }
        }
        // With only Done, there's no Cancel for Escape to press.
        .onExitCommand { dismiss() }
        .frame(width: 500, height: height)
    }
}

/// A password field that can show what's typed.
private struct APIKeyField: View {
    @Binding var key: String
    let prompt: String
    @State private var isVisible = false

    var body: some View {
        HStack(spacing: 6) {
            Group {
                if isVisible {
                    TextField("API key", text: $key, prompt: Text(prompt))
                } else {
                    SecureField("API key", text: $key, prompt: Text(prompt))
                }
            }

            IconButton(
                isVisible ? "Hide API key" : "Show API key",
                systemImage: isVisible ? "eye.slash" : "eye",
                size: 22
            ) {
                isVisible.toggle()
            }
        }
    }
}

/// Adds an API connection: choose a provider, then one of the models your key can use.
struct APIConnectionSheet: View {
    let onSave: (APIProviderDraft) -> Void
    @State private var provider = APIProviderKind.openRouter

    var body: some View {
        switch provider {
        case .openRouter:
            OpenRouterSetupSheet(provider: $provider, onSave: onSave)
        case .gemini, .openAI, .anthropic:
            KeyedProviderSheet(provider: $provider, onSave: onSave)
                // Another provider starts over, rather than sending one provider's key to another.
                .id(provider)
        case .vertexAI:
            VertexAISetupSheet(provider: $provider, existing: nil, onSave: onSave)
        case .custom:
            APIProviderEditorSheet(provider: $provider, draft: APIProviderDraft(), onSave: onSave)
        }
    }
}

/// The provider picker at the top of the API sheet. Shows nothing when editing a connection.
private struct ProviderPickerSection: View {
    let provider: Binding<APIProviderKind>?

    var body: some View {
        if let provider {
            Section {
                Picker("Provider", selection: provider) {
                    ForEach(APIProviderKind.allCases) { kind in
                        Label(kind.title, systemImage: kind.systemImage).tag(kind)
                    }
                }
            } footer: {
                Text(provider.wrappedValue.summary)
            }
        }
    }
}

/// A link to where a provider's keys are made, after a note that the key stays on this Mac.
private struct KeyFooter: View {
    let url: URL?
    var note = "Saved in your Mac’s keychain."
    var linkTitle = "Get a key"

    var body: some View {
        HStack(spacing: 4) {
            Text(note)

            if let url {
                Link(linkTitle, destination: url)
                    .underline()
                    .foregroundStyle(Color.primary)
            }
        }
    }
}

struct APIProviderEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    /// Nil when editing, which doesn't offer other providers.
    let provider: Binding<APIProviderKind>?
    @State private var draft: APIProviderDraft
    let onSave: (APIProviderDraft) -> Void
    /// The models the server lists, once it has a base URL (and a key, if it needs one).
    @State private var models: [APIModelOption] = []
    @State private var status = ModelListStatus.waiting
    /// Whether the model is typed in rather than picked, for one the server doesn't list.
    @State private var isTypingModelID = false
    /// The context window filled in from the picked model, so picking another can replace it
    /// without overwriting one you typed.
    @State private var filledContextLength: String?

    /// Picker tags for typing a model ID and for every model the server lists. Can't be real IDs.
    private static let typedModelTag = "\u{0}typed"
    private static let serverListTag = "\u{0}all"

    init(
        provider: Binding<APIProviderKind>? = nil,
        draft: APIProviderDraft,
        onSave: @escaping (APIProviderDraft) -> Void
    ) {
        self.provider = provider
        _draft = State(initialValue: draft)
        self.onSave = onSave
    }

    var body: some View {
        let config = draft.config
        // Also the connection's name when none is given.
        let host = URL(string: config.baseURL)?.host()

        SetupSheet(
            title: draft.isNew ? "Add API Connection" : "Edit API Connection",
            isValid: !config.modelID.isEmpty && host != nil
                && draft.hasValidContextLength,
            height: provider == nil ? 580 : 660,
            confirm: {
                // The model menu has the server's models straight away, without asking again.
                if draft.followsServerList, !models.isEmpty {
                    ServerModelCache.store(models, for: draft.id)
                }

                var saved = draft

                if config.name.isEmpty, let host {
                    saved.name = host
                }

                onSave(saved)
                dismiss()
            }
        ) {
            ProviderPickerSection(provider: provider)

            Section {
                TextField("Name", text: $draft.name, prompt: Text(host ?? "My provider"))

                Picker("Format", selection: $draft.format) {
                    ForEach(APIProviderFormat.allCases) { format in
                        Text(format.rawValue).tag(format)
                    }
                }

                TextField("Base URL", text: $draft.baseURL, prompt: Text(verbatim: "https://api.example.com/v1"))
            } footer: {
                Text("Most servers are OpenAI-compatible. If an OpenAI model needs the Responses API, Mayu Echo switches to it for you.")
            }

            Section {
                APIKeyField(key: $draft.apiKey, prompt: config.requiresKey ? "Required" : "If the server needs one")
            } footer: {
                Text("Saved in your Mac’s keychain. Servers on this Mac or your network usually don’t need one.")
            }

            Section {
                if !models.isEmpty {
                    Picker("Model", selection: modelChoice) {
                        Text("Every model the server lists").tag(Self.serverListTag)
                        Divider()

                        ForEach(models) { model in
                            Text(model.displayName).tag(model.id)
                        }

                        Divider()
                        Text("Enter a model ID…").tag(Self.typedModelTag)
                    }

                    if draft.followsServerList, ServerModels.hasFreeChoice(models) {
                        Toggle("Free models only", isOn: $draft.freeModelsOnly)
                    }
                }

                if models.isEmpty || modelChoice.wrappedValue == Self.typedModelTag {
                    TextField("Model ID", text: $draft.modelID, prompt: Text(status == .loading ? "Loading…" : "From your provider"))
                }
            } footer: {
                modelFooter
            }

            Section {
                TextField(
                    "Context window",
                    text: $draft.contextLength,
                    prompt: Text("\(LLMModel.defaultAPIContextLength.formatted()) tokens")
                )
            } footer: {
                if draft.hasValidContextLength, draft.followsServerList, !models.isEmpty {
                    Text("Used for models the server doesn’t give a size for. Such as 200K or 1M.")
                } else if draft.hasValidContextLength {
                    Text("How much the model can read at once, such as 200K or 1M. Your provider’s model page lists it. Larger sizes fit longer chats, but long chats can cost a lot.")
                } else {
                    Text("Enter at least \(TokenCount.smallestContext.formatted()) tokens, such as 32768, 200K, or 1M.")
                        .foregroundStyle(Color.mayuRemoved)
                }
            }
        }
        .task(id: modelListID) { await loadModels() }
        .onChange(of: draft.modelID) { fillContextLength() }
    }

    /// The picked model, or the typing tag for one the server doesn't list.
    private var modelChoice: Binding<String> {
        Binding(
            get: {
                if draft.followsServerList {
                    return Self.serverListTag
                }

                return isTypingModelID || !models.contains { $0.id == draft.modelID }
                    ? Self.typedModelTag
                    : draft.modelID
            },
            set: { choice in
                switch choice {
                case Self.serverListTag:
                    draft.followsServerList = true
                    isTypingModelID = false

                    // Kept as the connection's model if the server's list can't be had later.
                    if !models.contains(where: { $0.id == draft.modelID }), let first = models.first {
                        draft.modelID = first.id
                    }
                case Self.typedModelTag:
                    draft.followsServerList = false
                    isTypingModelID = true
                default:
                    draft.followsServerList = false
                    isTypingModelID = false
                    draft.modelID = choice
                }
            }
        )
    }

    @ViewBuilder private var modelFooter: some View {
        switch status {
        case .waiting:
            Text("Enter the base URL to see the server’s models.")
        case .loading:
            Text("Checking which models the server offers…")
        case .loaded:
            if draft.followsServerList {
                let count = (draft.freeModelsOnly ? ServerModels.freeOnly(models) : models).count
                Text("All \(count) appear in the model menu, and new ones show up by themselves.")
            }
        case .failed(let message):
            Text(message)
        }
    }

    /// Asks again when anything that changes the answer changes.
    private var modelListID: String {
        let config = draft.config
        return [config.normalizedBaseURL, config.format.rawValue, draft.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)]
            .joined(separator: "\n")
    }

    private func loadModels() async {
        let config = draft.config
        let key = draft.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)

        // Google's services list models in their own shape, with their own setup sheets.
        guard config.service == nil, ServerModels.request(for: config, apiKey: key) != nil else {
            models = []
            status = config.service == nil ? .waiting : .loaded
            return
        }

        // Waits until typing or pasting stops, so each character doesn't send a request.
        try? await Task.sleep(for: .milliseconds(500))

        guard !Task.isCancelled else {
            return
        }

        status = .loading

        do {
            var found: [APIModelOption] = []
            var failure: Error?

            do {
                found = try await ServerModels.fetch(config: config, apiKey: key)
            } catch {
                failure = error
            }

            // An address without the /v1 most servers have it under. The field is changed so
            // it's clear what's used, which reads the list again from there.
            if found.isEmpty, !Task.isCancelled, let versioned = ServerAddress.versionedURL(for: config.baseURL) {
                var candidate = config
                candidate.baseURL = versioned

                if let models = try? await ServerModels.fetch(config: candidate, apiKey: key), !models.isEmpty, !Task.isCancelled {
                    draft.baseURL = versioned
                    return
                }
            }

            guard !Task.isCancelled else {
                return
            }

            if let failure {
                throw failure
            }

            models = found

            if found.isEmpty {
                status = .failed("The server didn’t list any models. Enter the model ID.")
            } else {
                status = .loaded
                let typed = draft.modelID.trimmingCharacters(in: .whitespacesAndNewlines)

                if typed.isEmpty, let first = found.first {
                    draft.modelID = first.id
                    isTypingModelID = false

                    // A new connection keeps up with the server unless you pick one model.
                    if draft.isNew {
                        draft.followsServerList = true
                    }
                } else {
                    // Keeps a model the server doesn't list in the text field.
                    isTypingModelID = !found.contains { $0.id == typed }
                }

                fillContextLength()
            }
        } catch {
            guard !Task.isCancelled else {
                return
            }

            models = []
            status = .failed(key.isEmpty && config.requiresKey
                ? "Add the API key to see the server’s models, or enter the model ID."
                : "Couldn’t list the server’s models: \(Self.sentence(error.localizedDescription)) Enter the model ID instead.")
        }
    }

    /// Ends an error message with a full stop, so another sentence can follow it.
    private static func sentence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.last.map { ".!?".contains($0) } == true ? trimmed : trimmed + "."
    }

    /// Fills in the picked model's context window, unless you typed one.
    private func fillContextLength() {
        // Each of the server's models brings its own size.
        guard !draft.followsServerList else {
            return
        }

        let current = draft.contextLength.trimmingCharacters(in: .whitespacesAndNewlines)

        guard current.isEmpty || current == filledContextLength else {
            return
        }

        let window = models.first { $0.id == draft.modelID }?.contextLength.map(String.init) ?? ""
        draft.contextLength = window
        filledContextLength = window.isEmpty ? nil : window
    }
}

struct OpenRouterSetupSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var provider: APIProviderKind
    let onSave: (APIProviderDraft) -> Void
    @State private var apiKey = ""
    @State private var name = ""
    @State private var models = OpenRouterCatalog.curatedFreeModels
    @State private var selectedID = OpenRouterCatalog.curatedFreeModels.first?.id ?? ""
    @State private var isLoading = true

    private var selectedModel: OpenRouterFreeModel? {
        models.first { $0.id == selectedID }
    }

    private var trimmedKey: String {
        apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        SetupSheet(
            title: "Add API Connection",
            confirmTitle: "Add",
            isValid: !trimmedKey.isEmpty && selectedModel != nil,
            height: 520,
            confirm: save
        ) {
            ProviderPickerSection(provider: $provider)

            Section {
                APIKeyField(key: $apiKey, prompt: "sk-or-v1-…")
            } footer: {
                KeyFooter(url: URL(string: "https://openrouter.ai/keys"))
            }

            Section {
                Picker("Model", selection: $selectedID) {
                    ForEach(models) { model in
                        Text(model.displayName).tag(model.id)
                    }
                }

                if let selectedModel, selectedModel.contextLength > 0 {
                    LabeledContent(
                        "Context window",
                        value: "\(selectedModel.contextLength.formatted()) tokens"
                    )
                }

                TextField("Name", text: $name, prompt: Text(selectedModel?.displayName ?? "OpenRouter"))
            } footer: {
                if isLoading {
                    Text("Checking for the latest free models…")
                } else {
                    Text("These models are free but may limit how often you can use them.")
                }
            }
        }
        .task { await loadModels() }
    }

    private func loadModels() async {
        models = await OpenRouterCatalog.fetchFreeModels()
        isLoading = false

        // The selected model may no longer be offered.
        if selectedModel == nil {
            selectedID = models.first?.id ?? ""
        }
    }

    private func save() {
        guard let selectedModel else {
            return
        }

        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)

        onSave(APIProviderDraft(
            name: name.isEmpty ? selectedModel.displayName : name,
            baseURL: OpenRouterCatalog.baseURL,
            modelID: selectedModel.id,
            apiKey: trimmedKey,
            contextLength: selectedModel.contextLength > 0 ? "\(selectedModel.contextLength)" : ""
        ))
        dismiss()
    }
}

/// Whether a setup sheet's list of models has loaded.
private enum ModelListStatus: Equatable {
    case waiting
    case loading
    case loaded
    case failed(String)
}

/// A provider that needs only a key, and then lists the models the key can use.
private struct KeyedProvider {
    let keyPrompt: String
    let keyPageURL: URL?
    let baseURL: String
    let format: APIProviderFormat
    var service: APIService?
    /// Shown under the list once it loads.
    let listNote: String
    let fetch: @Sendable (String) async throws -> [APIModelOption]

    static func of(_ kind: APIProviderKind) -> KeyedProvider? {
        switch kind {
        case .gemini:
            return KeyedProvider(
                keyPrompt: "AIza…",
                keyPageURL: GoogleAI.geminiKeyPageURL,
                baseURL: GoogleAI.geminiBaseURL,
                format: .openAICompatible,
                service: .gemini,
                listNote: "Listed by Google for your key. Some may need billing turned on.",
                fetch: { try await GoogleAI.fetchGeminiModels(apiKey: $0) }
            )
        case .openAI:
            // Chat Completions; the Responses API is used for models that need it.
            return KeyedProvider(
                keyPrompt: "sk-…",
                keyPageURL: OpenAIModels.keyPageURL,
                baseURL: OpenAIModels.baseURL,
                format: .openAICompatible,
                listNote: "Listed by OpenAI for your key, newest first.",
                fetch: { try await OpenAIModels.fetch(apiKey: $0) }
            )
        case .anthropic:
            return KeyedProvider(
                keyPrompt: "sk-ant-…",
                keyPageURL: AnthropicModels.keyPageURL,
                baseURL: AnthropicModels.baseURL,
                format: .anthropicCompatible,
                listNote: "Listed by Anthropic for your key, newest first.",
                fetch: { try await AnthropicModels.fetch(apiKey: $0) }
            )
        case .openRouter, .vertexAI, .custom:
            return nil
        }
    }
}

/// Adds a Gemini, OpenAI or Anthropic model: enter a key, then pick one of its models.
struct KeyedProviderSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var provider: APIProviderKind
    let onSave: (APIProviderDraft) -> Void
    @State private var apiKey = ""
    @State private var name = ""
    @State private var models: [APIModelOption] = []
    @State private var selectedID = ""
    @State private var status = ModelListStatus.waiting

    private var details: KeyedProvider? {
        KeyedProvider.of(provider)
    }

    private var trimmedKey: String {
        apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var selectedModel: APIModelOption? {
        models.first { $0.id == selectedID }
    }

    var body: some View {
        SetupSheet(
            title: "Add API Connection",
            confirmTitle: "Add",
            isValid: !trimmedKey.isEmpty && selectedModel != nil,
            height: 520,
            confirm: save
        ) {
            ProviderPickerSection(provider: $provider)

            Section {
                APIKeyField(key: $apiKey, prompt: details?.keyPrompt ?? "")
            } footer: {
                KeyFooter(url: details?.keyPageURL)
            }

            Section {
                if models.isEmpty {
                    LabeledContent("Model", value: status == .loading ? "Loading…" : "—")
                } else {
                    Picker("Model", selection: $selectedID) {
                        ForEach(models) { model in
                            Text(model.displayName).tag(model.id)
                        }
                    }
                }

                if let context = selectedModel?.contextLength {
                    LabeledContent("Context window", value: "\(context.formatted()) tokens")
                }

                TextField("Name", text: $name, prompt: Text(selectedModel?.displayName ?? provider.title))
            } footer: {
                switch status {
                case .waiting:
                    Text("Enter your key to see the models it can use.")
                case .loading:
                    Text("Checking which models your key can use…")
                case .loaded:
                    Text(details?.listNote ?? "")
                case .failed(let message):
                    Text(message)
                        .foregroundStyle(Color.mayuRemoved)
                }
            }
        }
        .task(id: trimmedKey) { await loadModels() }
    }

    private func loadModels() async {
        guard let details, !trimmedKey.isEmpty else {
            models = []
            status = .waiting
            return
        }

        // Waits until the key stops changing, so typing or pasting doesn't send a request
        // for every character.
        try? await Task.sleep(for: .milliseconds(500))

        guard !Task.isCancelled else {
            return
        }

        status = .loading

        do {
            let found = try await details.fetch(trimmedKey)

            guard !Task.isCancelled else {
                return
            }

            models = found
            status = found.isEmpty ? .failed("This key can’t use any chat models.") : .loaded

            if selectedModel == nil {
                selectedID = found.first?.id ?? ""
            }
        } catch {
            if !Task.isCancelled {
                models = []
                var message = error.localizedDescription

                // Vertex AI's keys start this way, and the Gemini API turns them down.
                if provider == .gemini, trimmedKey.hasPrefix("AQ.") {
                    message += " If it’s a Vertex AI key, choose Vertex AI above."
                }

                status = .failed(message)
            }
        }
    }

    private func save() {
        guard let details, let selectedModel else {
            return
        }

        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)

        onSave(APIProviderDraft(
            name: name.isEmpty ? selectedModel.displayName : name,
            baseURL: details.baseURL,
            format: details.format,
            modelID: selectedModel.id,
            apiKey: trimmedKey,
            contextLength: selectedModel.contextLength.map(String.init) ?? "",
            service: details.service
        ))
        dismiss()
    }
}

/// Adds or edits a Gemini model on Vertex AI, signed in with an API key or a service account key.
struct VertexAISetupSheet: View {
    @Environment(\.dismiss) private var dismiss
    /// Nil when editing, which doesn't offer other providers.
    let provider: Binding<APIProviderKind>?
    /// The connection being edited, or nil for a new one.
    let existing: APIProviderConfig?
    let onSave: (APIProviderDraft) -> Void
    @State private var auth = GoogleCloudAuth.apiKey
    @State private var apiKey = ""
    /// A service account key chosen in this sheet. Empty when editing keeps the saved one.
    @State private var newKeyFile = ""
    @State private var account: GoogleServiceAccount?
    @State private var keyError: String?
    @State private var project = ""
    /// The project last found from the API key, so another key's project can replace it.
    @State private var foundProject = ""
    @State private var location = GoogleAI.defaultVertexLocation
    @State private var modelID = ""
    @State private var name = ""
    @State private var contextLength = ""
    @State private var models: [APIModelOption] = []
    @State private var status = ModelListStatus.waiting
    @State private var isChoosingKey = false

    init(
        provider: Binding<APIProviderKind>? = nil,
        existing: APIProviderConfig?,
        onSave: @escaping (APIProviderDraft) -> Void
    ) {
        self.provider = provider
        self.existing = existing
        self.onSave = onSave

        if let existing {
            let savedKey = APIProviderCatalog.apiKey(for: existing) ?? ""
            let auth = existing.googleCloudAuth ?? .serviceAccount
            _auth = State(initialValue: auth)

            if auth == .apiKey {
                _apiKey = State(initialValue: savedKey)
                _foundProject = State(initialValue: existing.googleCloudProject ?? "")
            } else {
                _account = State(initialValue: try? GoogleServiceAccount.parse(savedKey))
            }

            _project = State(initialValue: existing.googleCloudProject ?? "")
            _location = State(initialValue: existing.googleCloudLocation ?? GoogleAI.defaultVertexLocation)
            _modelID = State(initialValue: existing.modelID)
            _name = State(initialValue: existing.name)
            _contextLength = State(initialValue: existing.usableContextLength.map(String.init) ?? "")
        }
    }

    private var trimmed: (project: String, location: String, modelID: String) {
        (
            project.trimmingCharacters(in: .whitespacesAndNewlines),
            location.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    private var trimmedKey: String {
        apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The service account key requests will use: the one chosen here, or the saved one.
    private var serviceAccountKey: String {
        if !newKeyFile.isEmpty {
            return newKeyFile
        }

        guard let existing, (existing.googleCloudAuth ?? .serviceAccount) == .serviceAccount else {
            return ""
        }

        return APIProviderCatalog.apiKey(for: existing) ?? ""
    }

    private var hasCredential: Bool {
        auth == .apiKey ? !trimmedKey.isEmpty : account != nil
    }

    /// What the list of models depends on, so it's loaded again when that changes. An API
    /// key's models don't depend on the project, which is found from the key.
    private var listID: String {
        auth == .apiKey
            ? "key|\(trimmedKey)"
            : "account|\(account?.cacheKey ?? "")|\(trimmed.project)|\(trimmed.location)"
    }

    private var defaultContextLength: Int {
        models.first { $0.id == trimmed.modelID }?.contextLength ?? GoogleAI.defaultVertexContextLength
    }

    private var hasValidContextLength: Bool {
        contextLength.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || TokenCount.parse(contextLength).map { $0 >= TokenCount.smallestContext } == true
    }

    var body: some View {
        let fields = trimmed

        SetupSheet(
            title: existing != nil ? "Edit Vertex AI" : provider == nil ? "Add Vertex AI" : "Add API Connection",
            confirmTitle: existing == nil ? "Add" : "Save",
            isValid: hasCredential && !fields.project.isEmpty && !fields.location.isEmpty
                && !fields.modelID.isEmpty && hasValidContextLength,
            height: provider == nil ? 640 : 720,
            confirm: save
        ) {
            ProviderPickerSection(provider: provider)

            Section {
                Picker("Sign in with", selection: $auth) {
                    Text("API Key").tag(GoogleCloudAuth.apiKey)
                    Text("Service Account").tag(GoogleCloudAuth.serviceAccount)
                }
                .pickerStyle(.segmented)

                if auth == .apiKey {
                    APIKeyField(key: $apiKey, prompt: "AQ.…")
                } else {
                    if let account {
                        LabeledContent("Service account", value: account.clientEmail)
                    }

                    Button(account == nil ? "Choose Key File…" : "Choose Another Key File…") {
                        isChoosingKey = true
                    }
                }
            } footer: {
                credentialFooter
            }

            Section {
                TextField(
                    "Project ID",
                    text: $project,
                    prompt: Text(auth == .apiKey ? "Found from your key" : "my-project")
                )
                TextField("Location", text: $location, prompt: Text(GoogleAI.defaultVertexLocation))
            } footer: {
                Text("“global” works for most Gemini models. Use a region such as us-central1 if your project needs one.")
            }

            Section {
                TextField("Model ID", text: $modelID, prompt: Text(verbatim: "google/gemini-…"))

                if !models.isEmpty {
                    Picker("Suggestions", selection: Binding(
                        get: { models.contains { $0.id == fields.modelID } ? fields.modelID : "" },
                        set: { if !$0.isEmpty { modelID = $0 } }
                    )) {
                        Text("Choose a model").tag("")

                        ForEach(models) { model in
                            Text(model.id).tag(model.id)
                        }
                    }
                }

                TextField(
                    "Context window",
                    text: $contextLength,
                    prompt: Text("\(defaultContextLength.formatted()) tokens")
                )
                TextField("Name", text: $name, prompt: Text(defaultName))
            } footer: {
                statusFooter
            }
        }
        .fileImporter(isPresented: $isChoosingKey, allowedContentTypes: [.json]) { result in
            chooseKey(result)
        }
        .task(id: listID) {
            await loadModels()
        }
    }

    @ViewBuilder
    private var credentialFooter: some View {
        if auth == .apiKey {
            KeyFooter(
                url: GoogleAI.vertexKeyPageURL,
                note: "A Vertex AI API key from Google Cloud. Saved in your Mac’s keychain."
            )
        } else {
            VStack(alignment: .leading, spacing: 4) {
                if let keyError {
                    Text(keyError)
                        .foregroundStyle(Color.mayuRemoved)
                }

                KeyFooter(
                    url: GoogleAI.serviceAccountHelpURL,
                    note: "The JSON key from Google Cloud. It’s saved in your Mac’s keychain, and the account needs the Vertex AI User role.",
                    linkTitle: "How to create one"
                )
            }
        }
    }

    @ViewBuilder
    private var statusFooter: some View {
        switch status {
        case .waiting:
            Text(auth == .apiKey
                ? "Enter your key to see the models it can use, or type a model ID."
                : "Choose a key to see the models your project can use, or type a model ID.")
        case .loading:
            Text(auth == .apiKey
                ? "Checking which models your key can use…"
                : "Signing in and checking which models are offered…")
        case .loaded:
            Text(auth == .apiKey
                ? "Your key can use these models."
                : "Signed in. Gemini 1M-token models read about 1,048,576 tokens at once.")
        case .failed(let message):
            Text(message)
                .foregroundStyle(Color.mayuRemoved)
        }
    }

    private var defaultName: String {
        APIProviderConfig.defaultVertexAIName(modelID: trimmed.modelID)
    }

    private func chooseKey(_ result: Result<URL, Error>) {
        guard case .success(let url) = result else {
            return
        }

        let isAccessing = url.startAccessingSecurityScopedResource()
        defer {
            if isAccessing {
                url.stopAccessingSecurityScopedResource()
            }
        }

        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            let parsed = try GoogleServiceAccount.parse(text)
            // Checks the private key now, rather than at the first request.
            _ = try parsed.assertion()
            newKeyFile = text
            account = parsed
            keyError = nil

            if trimmed.project.isEmpty {
                project = parsed.projectID
            }
        } catch {
            keyError = error.localizedDescription
        }
    }

    private func loadModels() async {
        let fields = trimmed

        guard hasCredential, auth == .apiKey || (!fields.project.isEmpty && !fields.location.isEmpty) else {
            models = []
            status = .waiting
            return
        }

        // Waits until typing stops, so each character doesn't send requests.
        try? await Task.sleep(for: .milliseconds(500))

        guard !Task.isCancelled else {
            return
        }

        status = .loading

        do {
            let found: [APIModelOption]

            switch auth {
            case .apiKey:
                found = try await modelsForAPIKey()
            case .serviceAccount:
                let token = try await GoogleAccessTokens.shared.token(forServiceAccountKey: serviceAccountKey)
                found = try await GoogleAI.fetchVertexModels(
                    token: token,
                    project: fields.project,
                    location: fields.location
                )
            }

            guard !Task.isCancelled else {
                return
            }

            models = found
            status = found.isEmpty
                ? .failed("No Gemini models were found. You can still type a model ID.")
                : .loaded

            // The list for a key is newest first, so its first model is a good start.
            if auth == .apiKey, trimmed.modelID.isEmpty, let first = found.first {
                modelID = first.id
            }
        } catch {
            if !Task.isCancelled {
                models = []
                status = .failed("Couldn’t list models: \(error.localizedDescription) You can still type a model ID.")
            }
        }
    }

    /// Fills in the key's project, then finds the models the key can use.
    private func modelsForAPIKey() async throws -> [APIModelOption] {
        let key = trimmedKey

        if let found = try await GoogleAI.findVertexProject(apiKey: key), !Task.isCancelled {
            // A project typed in by hand stays.
            if trimmed.project.isEmpty || trimmed.project == foundProject {
                project = found
            }

            foundProject = found
        }

        return await GoogleAI.availableVertexModels(apiKey: key)
    }

    private func save() {
        let fields = trimmed
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let context = contextLength.trimmingCharacters(in: .whitespacesAndNewlines)

        onSave(APIProviderDraft(
            id: existing?.id ?? UUID().uuidString,
            name: name.isEmpty ? defaultName : name,
            baseURL: GoogleAI.vertexBaseURL(project: fields.project, location: fields.location),
            modelID: fields.modelID,
            // For a service account, empty keeps the saved key.
            apiKey: auth == .apiKey ? trimmedKey : newKeyFile,
            isNew: existing == nil,
            contextLength: context.isEmpty ? "\(defaultContextLength)" : context,
            service: .vertexAI,
            googleCloudProject: fields.project,
            googleCloudLocation: fields.location,
            googleCloudAuth: auth
        ))
        dismiss()
    }
}

/// Adds an MLX model from Hugging Face.
struct HuggingFaceModelSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var viewModel: AIModelsViewModel
    @State private var input = ""
    /// Only show an error about what's typed now.
    @State private var failedInput: String?

    var body: some View {
        SetupSheet(
            title: "Add from Hugging Face",
            confirmTitle: "Add",
            isValid: !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            height: 250,
            confirm: add
        ) {
            Section {
                TextField("Model", text: $input, prompt: Text(verbatim: "mlx-community/Qwen3.5-9B-4bit"))
                    .onSubmit(add)
            } footer: {
                if failedInput == input, let error = viewModel.addModelError {
                    Text(error)
                        .foregroundStyle(Color.mayuRemoved)
                } else {
                    Text("Paste a model’s web address or name. It must be in MLX format. You can download it after adding it.")
                }
            }
        }
    }

    private func add() {
        if viewModel.addModel(fromHuggingFaceInput: input) {
            dismiss()
        } else {
            failedInput = input
        }
    }
}

/// Lists the model servers running on this Mac and adds their models as connections.
struct LocalServersSheet: View {
    let existingConnections: [APIProviderConfig]
    let onAdd: (APIProviderDraft) -> Void
    @State private var servers: [DetectedLocalServer] = []
    @State private var isSearching = true
    @State private var searchCount = 0
    /// Models added from this sheet, so their rows update right away.
    @State private var addedKeys: Set<String> = []

    var body: some View {
        SetupSheet(title: "Local Servers") {
            if servers.isEmpty {
                Section {
                    if isSearching {
                        HStack(spacing: 10) {
                            InlineSpinner()
                            Text("Looking for Ollama, LM Studio, and others…")
                                .foregroundStyle(Color.mayuSecondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: 160)
                    } else {
                        ContentUnavailableView(
                            "No servers found",
                            systemImage: "desktopcomputer",
                            description: Text("Open Ollama, or start the server in LM Studio, then search again. If yours uses a different port, add it as a custom API instead.")
                        )
                    }
                }
            }

            ForEach(servers) { server in
                Section {
                    if server.modelIDs.isEmpty {
                        Text("This server is running but has no chat models yet.")
                            .foregroundStyle(Color.mayuSecondary)
                    }

                    ForEach(server.modelIDs, id: \.self) { modelID in
                        LabeledContent {
                            if isAdded(modelID, on: server) {
                                Label("Added", systemImage: "checkmark")
                                    .foregroundStyle(Color.mayuSecondary)
                            } else {
                                Button("Add") { add(modelID, from: server) }
                                    .accessibilityLabel("Add \(modelID)")
                            }
                        } label: {
                            Text(modelID)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                } header: {
                    Text(server.name)
                } footer: {
                    Text(verbatim: server.baseURL)
                }
            }

            Section {
                Button("Search Again") { searchCount += 1 }
                    .disabled(isSearching)
            }
        }
        .task(id: searchCount) {
            isSearching = true
            let found = await LocalServerDiscovery.discover()

            if !Task.isCancelled {
                servers = found
                isSearching = false
            }
        }
    }

    private func key(_ modelID: String, _ server: DetectedLocalServer) -> String {
        "\(server.baseURL)|\(modelID)"
    }

    private func isAdded(_ modelID: String, on server: DetectedLocalServer) -> Bool {
        addedKeys.contains(key(modelID, server))
            || existingConnections.contains {
                $0.modelID == modelID && $0.normalizedBaseURL == server.baseURL
            }
    }

    private func add(_ modelID: String, from server: DetectedLocalServer) {
        addedKeys.insert(key(modelID, server))

        onAdd(APIProviderDraft(
            name: "\(modelID) (\(server.name))",
            baseURL: server.baseURL,
            modelID: modelID,
            // Local servers usually load a much smaller context than the model supports, and
            // quietly drop the start of anything longer. Stay within what they can hold.
            contextLength: "\(LLMModel.defaultWorkingContextLength)"
        ))
    }
}
