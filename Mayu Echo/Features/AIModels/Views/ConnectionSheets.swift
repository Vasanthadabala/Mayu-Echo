import SwiftUI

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

    var config: APIProviderConfig {
        APIProviderConfig(
            id: id,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            baseURL: baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            format: format,
            modelID: modelID.trimmingCharacters(in: .whitespacesAndNewlines),
            contextLength: TokenCount.parse(contextLength)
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
            contextLength: config.usableContextLength.map(String.init) ?? ""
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

struct APIProviderEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var draft: APIProviderDraft
    let onSave: (APIProviderDraft) -> Void

    var body: some View {
        let config = draft.config

        SetupSheet(
            title: draft.isNew ? "Add API Connection" : "Edit API Connection",
            isValid: !config.name.isEmpty && !config.modelID.isEmpty
                && URL(string: config.baseURL)?.host != nil
                && draft.hasValidContextLength,
            height: 520,
            confirm: {
                onSave(draft)
                dismiss()
            }
        ) {
            Section {
                TextField("Name", text: $draft.name, prompt: Text("My provider"))

                Picker("Format", selection: $draft.format) {
                    ForEach(APIProviderFormat.allCases) { format in
                        Text(format.rawValue).tag(format)
                    }
                }

                TextField("Base URL", text: $draft.baseURL, prompt: Text(verbatim: "https://api.example.com/v1"))
                TextField("Model ID", text: $draft.modelID, prompt: Text("From your provider"))
            } footer: {
                Text("Most servers are OpenAI-compatible. If an OpenAI model needs the Responses API, Mayu Echo switches to it for you.")
            }

            Section {
                APIKeyField(key: $draft.apiKey, prompt: config.isLocalServer ? "Optional" : "Required")
            } footer: {
                Text("Saved in your Mac’s Keychain. Servers on this Mac usually don’t need one.")
            }

            Section {
                TextField(
                    "Context window",
                    text: $draft.contextLength,
                    prompt: Text("\(LLMModel.defaultAPIContextLength.formatted()) tokens")
                )
            } footer: {
                if draft.hasValidContextLength {
                    Text("How much the model can read at once, such as 200K or 1M. Your provider’s model page lists it. Larger sizes fit longer chats, but long chats can cost a lot.")
                } else {
                    Text("Enter at least \(TokenCount.smallestContext.formatted()) tokens, such as 32768, 200K, or 1M.")
                        .foregroundStyle(Color.mayuRemoved)
                }
            }
        }
    }
}

struct OpenRouterSetupSheet: View {
    @Environment(\.dismiss) private var dismiss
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
            title: "Add OpenRouter",
            confirmTitle: "Add",
            isValid: !trimmedKey.isEmpty && selectedModel != nil,
            height: 440,
            confirm: save
        ) {
            Section {
                APIKeyField(key: $apiKey, prompt: "sk-or-v1-…")
            } footer: {
                HStack(spacing: 4) {
                    Text("Saved in your Mac’s Keychain.")

                    if let url = URL(string: "https://openrouter.ai/keys") {
                        Link("Get a key", destination: url)
                            .underline()
                            .foregroundStyle(Color.primary)
                    }
                }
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
                TextField("Model", text: $input, prompt: Text(verbatim: "mlx-community/Qwen2.5-Coder-7B-Instruct-4bit"))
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
