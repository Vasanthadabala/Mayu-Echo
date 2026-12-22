import SwiftUI
import UniformTypeIdentifiers

/// Adds, downloads, and chooses models.
struct AIModelsView: View {
    @Environment(\.isWindowCovered) private var isWindowCovered
    @EnvironmentObject private var appSettings: AppSettings
    @ObservedObject private var viewModel = AIModelsViewModel.shared
    @State private var connections = APIProviderCatalog.all()
    @State private var filter = ModelFilter.all
    @State private var sheet: SetupStep?
    @State private var confirmation: Confirmation?
    @State private var isShowingAddError = false

    private enum SetupStep: Identifiable {
        case huggingFace
        case localServers
        /// A new connection to OpenRouter, Gemini, Vertex AI, OpenAI, Anthropic, or another API.
        case api
        /// Editing a Vertex AI connection, whose key may be a file.
        case vertexAI(APIProviderConfig)
        /// Editing any other connection.
        case connection(APIProviderDraft)

        var id: String {
            switch self {
            case .huggingFace: return "huggingFace"
            case .localServers: return "localServers"
            case .api: return "api"
            case .vertexAI(let config): return "vertexAI-\(config.id)"
            case .connection(let draft): return draft.id
            }
        }
    }

    private enum Confirmation {
        case download(LLMModel)
        case deleteFiles(LLMModel)
        /// What a stopped download left, and how much that is.
        case deletePartialDownload(LLMModel, size: String)
        case removeConnection(APIProviderConfig)

        var title: String {
            switch self {
            case .download(let model): return "Download \(model.shortDisplayName)?"
            case .deleteFiles(let model): return "Delete \(model.shortDisplayName)?"
            case .deletePartialDownload(_, let size): return "Delete the \(size) downloaded so far?"
            case .removeConnection(let config): return "Remove \(config.name)?"
            }
        }

        var message: String {
            switch self {
            case .download:
                return "It may be several gigabytes. It will be downloaded from Hugging Face."
            case .deleteFiles:
                return "This deletes its files from your Mac. To use it again, you’ll need to download it again."
            case .deletePartialDownload:
                return "Downloading it again will start from the beginning."
            case .removeConnection:
                return "This also deletes its API key from your keychain."
            }
        }
    }

    var body: some View {
        let models = filteredModels
        // Sort by what's on disk, so a model doesn't jump sections while it loads or fails to.
        let ready = models.filter(\.isDownloaded)
        let available = models.filter { !$0.isDownloaded }

        Form {
            if connections.isEmpty, !viewModel.models.contains(where: { $0.provider != .api && $0.isDownloaded }) {
                getStartedSection
            }

            if filter.includes(.api), !connections.isEmpty {
                Section("API connections") {
                    ForEach(connections) { connection in
                        connectionRow(connection)
                    }
                }
            }

            if appSettings.preferDownloadedModels {
                modelSection("On this Mac", ready)
                modelSection("Available to download", available)
            } else {
                modelSection("Models for this Mac", models)
            }

            if filter == .api, connections.isEmpty {
                Section {
                    ContentUnavailableView(
                        "No API connections",
                        systemImage: "network",
                        description: Text("Choose Add to connect to a local server or an API.")
                    )
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .mayuSplitColumn(minWidth: 400)
        .background(Color.mayuCanvas)
        .navigationTitle("Models")
        .navigationSubtitle("")
        .toolbar { toolbarContent }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: APIProviderCatalog.didChange)) { _ in
            refresh()
        }
        .sheet(item: $sheet, content: sheetContent)
        // Adding a .gguf file has no sheet of its own to say what went wrong.
        .alert(
            "Couldn’t add the model",
            isPresented: $isShowingAddError,
            presenting: viewModel.addModelError
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { error in
            Text(error)
        }
        .confirmationDialog(
            confirmation?.title ?? "",
            isPresented: Binding(
                get: { confirmation != nil },
                set: { if !$0 { confirmation = nil } }
            ),
            titleVisibility: .visible,
            presenting: confirmation
        ) { confirmation in
            confirmButton(for: confirmation)
            Button("Cancel", role: .cancel) {}
        } message: { confirmation in
            Text(confirmation.message)
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        // Items of its own for a covered window, like the chat's toolbar.
        if isWindowCovered {
            ToolbarItem(placement: .principal) { filterPicker.coveredToolbarItem() }
                .sharedBackgroundVisibility(.hidden)
            ToolbarItem(placement: .primaryAction) { addMenu.coveredToolbarItem() }
                .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .principal) { filterPicker }
            ToolbarItem(placement: .primaryAction) { addMenu }
        }
    }

    private var filterPicker: some View {
        Picker("Show", selection: $filter) {
            ForEach(ModelFilter.allCases) { filter in
                Text(filter.title).tag(filter)
            }
        }
        .pickerStyle(.segmented)
    }

    private var addMenu: some View {
        Menu {
            Section("On this Mac") {
                Button("From Hugging Face…", systemImage: "arrow.down.circle") { sheet = .huggingFace }
                Button("GGUF File…", systemImage: "doc", action: importGGUFFile)
            }

            Section("Connect to") {
                Button("Local Server…", systemImage: "desktopcomputer") { sheet = .localServers }
                Button("API…", systemImage: "network") { sheet = .api }
            }
        } label: {
            Label("Add", systemImage: "plus")
        }
        .menuIndicator(.hidden)
        .help("Add a model or connection")
    }

    // MARK: - Sections

    private var getStartedSection: some View {
        Section("Get started") {
            startRow(
                "Use a server that’s already running",
                detail: "Find Ollama, LM Studio, and others on this Mac. You don’t need an API key.",
                systemImage: "desktopcomputer"
            ) {
                sheet = .localServers
            }
            startRow(
                "Connect to an API",
                detail: "Try free models on OpenRouter, or use your key for Google Gemini, Vertex AI, OpenAI, Anthropic, and others.",
                systemImage: "network"
            ) {
                sheet = .api
            }

            HStack(spacing: 12) {
                // In the same column as the icons above.
                Image(systemName: "arrow.down")
                    .font(.system(size: 13))
                    .frame(width: 24)
                    .accessibilityHidden(true)

                Text("Or download a model below to run it on this Mac.")
            }
            .foregroundStyle(Color.mayuSecondary)
        }
    }

    private func startRow(
        _ title: String,
        detail: String,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .font(.system(size: 15))
                    .foregroundStyle(Color.mayuSecondary)
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(Color.mayuSecondary)
                }

                Spacer(minLength: 8)
                DisclosureChevron(isExpanded: false)
            }
            .padding(.vertical, 3)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func modelSection(_ title: String, _ models: [LLMModel]) -> some View {
        if !models.isEmpty {
            Section(title) {
                ForEach(models) { model in
                    LocalModelRow(
                        model: model,
                        state: viewModel.state(for: model),
                        isInUse: appSettings.selectedModelID == model.id,
                        isRemovable: viewModel.isCustomModel(model),
                        use: { appSettings.selectModel(model) },
                        download: { download(model) },
                        resume: { viewModel.download(model) },
                        cancelDownload: { viewModel.cancelDownload(model) },
                        load: { viewModel.load(model) },
                        unload: { viewModel.unload(model) },
                        deleteFiles: { confirm(.deleteFiles(model)) },
                        partialDownload: viewModel.partialDownloads[model.id],
                        deletePartialDownload: { size in confirm(.deletePartialDownload(model, size: size)) },
                        locateFile: { locateGGUFFile(of: model) },
                        remove: { viewModel.removeCustomModel(model) }
                    )
                }
            }
        }
    }

    /// The connection's model, or how many of the server's models it offers.
    static func modelSummary(_ connection: APIProviderConfig) -> String {
        guard connection.followsServerList == true, let listed = ServerModelCache.models(for: connection.id) else {
            return connection.modelID
        }

        let count = (connection.freeModelsOnly == true ? ServerModels.freeOnly(listed) : listed).count
        let models = count == 1 ? "1 model" : "\(count) models"
        return connection.freeModelsOnly == true ? "\(models), free only" : models
    }

    private func connectionRow(_ connection: APIProviderConfig) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(connection.name)
                        .lineLimit(1)

                    if let tag = connection.providerTag {
                        Tag(text: tag)
                    }
                }

                Text("\(Self.modelSummary(connection)) · \(URL(string: connection.normalizedBaseURL)?.host ?? connection.normalizedBaseURL)")
                    .font(.callout)
                    .foregroundStyle(Color.mayuSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            UseModelButton(isInUse: appSettings.selectedModelID.map(connection.offers) ?? false) {
                let models = connection.asLLMModels
                appSettings.selectModel(models.first { $0.repository == connection.modelID } ?? models[0])
            }

            RowMenu(title: connection.name) {
                Button("Edit…") {
                    // Vertex AI's key is a file, not text to edit.
                    sheet = connection.service == .vertexAI
                        ? .vertexAI(connection)
                        : .connection(APIProviderDraft(editing: connection))
                }
                Button("Remove…", role: .destructive) { confirm(.removeConnection(connection)) }
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - Sheets and confirmations

    @ViewBuilder
    private func sheetContent(_ step: SetupStep) -> some View {
        switch step {
        case .huggingFace:
            HuggingFaceModelSheet(viewModel: viewModel)
        case .localServers:
            LocalServersSheet(existingConnections: connections, onAdd: save)
        case .api:
            APIConnectionSheet(onSave: save)
        case .vertexAI(let config):
            VertexAISetupSheet(existing: config, onSave: save)
        case .connection(let draft):
            APIProviderEditorSheet(draft: draft, onSave: save)
        }
    }

    /// Asks before doing something. Ignored while already asking, so the question and its
    /// button are always about the same thing.
    private func confirm(_ request: Confirmation) {
        if confirmation == nil {
            confirmation = request
        }
    }

    @ViewBuilder
    private func confirmButton(for confirmation: Confirmation) -> some View {
        switch confirmation {
        case .download(let model):
            Button("Download") { viewModel.download(model) }
        case .deleteFiles(let model):
            Button("Delete", role: .destructive) { viewModel.deleteDownloadedModel(model) }
        case .deletePartialDownload(let model, _):
            Button("Delete", role: .destructive) { viewModel.deletePartialDownload(model) }
        case .removeConnection(let connection):
            Button("Remove", role: .destructive) { APIProviderCatalog.remove(connection) }
        }
    }

    // MARK: - Actions

    private var filteredModels: [LLMModel] {
        viewModel.models.filter { $0.provider != .api && filter.includes($0.provider) }
    }

    private func refresh() {
        connections = APIProviderCatalog.all()
        viewModel.refresh()
    }

    private func save(_ draft: APIProviderDraft) {
        let config = APIProviderCatalog.upsert(draft.config, apiKey: draft.apiKey)

        // A key that was cleared is removed, so it isn't sent to wherever the connection
        // points now. A service account's field is empty when its key is being kept.
        let usesServiceAccount = config.service == .vertexAI && !config.usesGoogleAPIKey

        if !draft.isNew, !usesServiceAccount, draft.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            KeychainStore.delete(forAccount: config.id)
        }

        connections = APIProviderCatalog.all()

        // Start using the first connection right away if nothing else is ready.
        if draft.isNew, connections.count == 1, !viewModel.models.contains(where: { $0.provider != .api && $0.isDownloaded }) {
            appSettings.selectModel(config.asLLMModel)
        }
    }

    private func download(_ model: LLMModel) {
        if appSettings.confirmBeforeDownloads {
            confirm(.download(model))
        } else {
            viewModel.download(model)
        }
    }

    private func importGGUFFile() {
        if let url = chooseGGUFFile(prompt: "Add", message: "Choose a GGUF model file to run with llama.cpp."),
           !viewModel.addLocalGGUFModel(from: url) {
            isShowingAddError = viewModel.addModelError != nil
        }
    }

    private func locateGGUFFile(of model: LLMModel) {
        if let url = chooseGGUFFile(prompt: "Choose", message: "Choose where \(model.repository) is now."),
           !viewModel.locateGGUFFile(of: model, at: url) {
            isShowingAddError = viewModel.addModelError != nil
        }
    }

    private func chooseGGUFFile(prompt: String, message: String) -> URL? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "gguf") ?? .data]
        panel.prompt = prompt
        panel.message = message
        return panel.runModal() == .OK ? panel.url : nil
    }
}

private enum ModelFilter: Hashable, Identifiable, CaseIterable {
    case all
    case mlx
    case llamaCpp
    case api

    var id: Self { self }

    private var provider: LLMModel.Provider? {
        switch self {
        case .all: return nil
        case .mlx: return .mlx
        case .llamaCpp: return .llamaCpp
        case .api: return .api
        }
    }

    var title: String {
        provider?.rawValue ?? "All"
    }

    func includes(_ provider: LLMModel.Provider) -> Bool {
        self.provider == nil || self.provider == provider
    }
}

private struct UseModelButton: View {
    let isInUse: Bool
    let use: () -> Void

    var body: some View {
        if isInUse {
            HStack(spacing: 5) {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .semibold))
                    .accessibilityHidden(true)
                Text("In use")
            }
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(Color.mayuSecondary)
            .fixedSize()
        } else {
            Button("Use", action: use)
                .buttonStyle(.mayuSecondary)
        }
    }
}

private struct RowMenu<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        Menu {
            content
        } label: {
            Label("More for \(title)", systemImage: "ellipsis")
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(IconButtonStyle())
        .fixedSize()
        .help("More")
    }
}

private struct LocalModelRow: View {
    let model: LLMModel
    let state: ModelDownloadState
    let isInUse: Bool
    let isRemovable: Bool
    let use: () -> Void
    let download: () -> Void
    /// Carries on with a stopped download, without asking again.
    let resume: () -> Void
    let cancelDownload: () -> Void
    let load: () -> Void
    let unload: () -> Void
    let deleteFiles: () -> Void
    /// What a download that failed left on disk.
    let partialDownload: DownloadProgress?
    /// Asks to delete what a stopped download left, which is this much.
    let deletePartialDownload: (String) -> Void
    /// Finds an added file that was moved.
    let locateFile: () -> Void
    let remove: () -> Void

    /// Models on this Mac can be loaded and unloaded by hand. With "Load automatically" off,
    /// that's the only way to use one.
    private var canLoad: Bool {
        model.provider != .api
    }

    /// A `.gguf` file added from somewhere else. Its file isn't the app's to delete.
    private var isImportedFile: Bool {
        model.bookmarkData != nil
    }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(model.shortDisplayName)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if model.isRecommendedForCoding {
                        Tag(text: "Coding")
                    }

                    if canLoad, model.isLoaded {
                        Tag(text: "Loaded", color: .mayuAdded)
                    }
                }

                Text(details)
                    .font(.callout)
                    .foregroundStyle(Color.mayuSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(model.repository)

                if case .failed(let message) = state {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(Color.mayuRemoved)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 8)
            controls
        }
        .padding(.vertical, 2)
    }

    private var details: String {
        let context: String? = model.contextLength > 0 ? "\(model.contextLength / 1_000)K context" : nil

        return [model.provider.rawValue, context, model.repository]
            .compactMap(\.self)
            .joined(separator: " · ")
    }

    @ViewBuilder
    private var controls: some View {
        switch state {
        case .notDownloaded where isImportedFile:
            Text("File not found")
                .font(.mayuCaption)
                .foregroundStyle(Color.mayuTertiary)
                .lineLimit(1)
                .fixedSize()

            Button("Locate…", action: locateFile)
                .buttonStyle(.mayuSecondary)
                .help("Choose where the file is now")
            removeMenu

        case .notDownloaded:
            Button("Download", action: download)
                .buttonStyle(.mayuSecondary)
            removeMenu

        case .stopped(let progress):
            Text(progress.stoppedText)
                .font(.mayuCaption)
                .monospacedDigit()
                .foregroundStyle(Color.mayuTertiary)
                .lineLimit(1)
                .fixedSize()

            Button("Resume", action: resume)
                .buttonStyle(.mayuSecondary)
                .help("Carry on from where it stopped")

            partialDownloadMenu(progress)

        case .failed:
            // What arrived before it failed is still there, and trying again carries on from it.
            if !model.isDownloaded, let partialDownload {
                Text(partialDownload.stoppedText)
                    .font(.mayuCaption)
                    .monospacedDigit()
                    .foregroundStyle(Color.mayuTertiary)
                    .lineLimit(1)
                    .fixedSize()
            }

            // A model that's on disk failed to load, so try loading it, not downloading it.
            Button("Try Again", action: model.isDownloaded ? load : (partialDownload == nil ? download : resume))
                .buttonStyle(.mayuSecondary)

            // What's on disk can still be deleted, to download it again.
            if model.isDownloaded {
                RowMenu(title: model.shortDisplayName) {
                    if isImportedFile {
                        Button("Locate File…", action: locateFile)
                        Button("Remove from List", role: .destructive, action: remove)
                    } else {
                        Button("Delete…", role: .destructive, action: deleteFiles)
                    }
                }
            } else if let partialDownload {
                partialDownloadMenu(partialDownload)
            } else {
                removeMenu
            }

        case .downloading(let progress):
            HStack(spacing: 10) {
                // How much has arrived, once the size is known.
                if let size = progress.sizeText {
                    Text(size)
                        .font(.mayuCaption)
                        .monospacedDigit()
                        .foregroundStyle(Color.mayuTertiary)
                        .lineLimit(1)
                        .fixedSize()
                }

                ProgressView(value: min(max(progress.fraction, 0), 1))
                    .tint(Color.mayuInk)
                    .frame(width: 90)

                Text(progress.fraction.formatted(.percent.precision(.fractionLength(0))))
                    .font(.mayuCaption)
                    .monospacedDigit()
                    .foregroundStyle(Color.mayuSecondary)
                    .frame(width: 36, alignment: .trailing)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Downloading")

            IconButton("Stop downloading", systemImage: "xmark", size: 24, action: cancelDownload)

        case .loading, .unloading:
            HStack(spacing: 8) {
                InlineSpinner()
                Text(state == .loading ? "Loading" : "Unloading")
                    .foregroundStyle(Color.mayuSecondary)
            }

        case .downloaded:
            UseModelButton(isInUse: isInUse, use: use)

            RowMenu(title: model.shortDisplayName) {
                if canLoad {
                    if model.isLoaded {
                        Button("Unload from Memory", action: unload)
                    } else {
                        Button("Load into Memory", action: load)
                    }

                    Divider()
                }

                if isImportedFile {
                    Button("Remove from List", role: .destructive, action: remove)
                } else {
                    Button("Delete…", role: .destructive, action: deleteFiles)
                }
            }
        }
    }

    private func partialDownloadMenu(_ progress: DownloadProgress) -> some View {
        RowMenu(title: model.shortDisplayName) {
            Button("Delete Downloaded Part…", role: .destructive) {
                deletePartialDownload(progress.completedBytes.formatted(ByteCountFormatStyle(style: .file)))
            }

            if isRemovable {
                Button("Remove from List", role: .destructive, action: remove)
            }
        }
    }

    @ViewBuilder
    private var removeMenu: some View {
        if isRemovable {
            RowMenu(title: model.shortDisplayName) {
                Button("Remove from List", role: .destructive, action: remove)
            }
        }
    }
}
