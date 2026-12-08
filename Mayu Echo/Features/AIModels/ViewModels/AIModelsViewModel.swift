import Foundation
import Combine

@MainActor
final class AIModelsViewModel: ObservableObject {
    /// One model library for the whole app. The Models screen is rebuilt each time it's shown,
    /// so downloads in progress must outlive it, or a second download could start for the same files.
    static let shared = AIModelsViewModel()

    @Published private(set) var models: [LLMModel]
    @Published private(set) var downloadStates: [LLMModel.ID: ModelDownloadState] = [:]
    @Published private(set) var addModelError: String?

    private let downloader: HuggingFaceModelDownloader
    private let engine: LocalAIEngineRouter

    init(
        models: [LLMModel]? = nil,
        downloader: HuggingFaceModelDownloader? = nil,
        engine: LocalAIEngineRouter? = nil
    ) {
        let resolvedDownloader = downloader ?? HuggingFaceModelDownloader()
        self.downloader = resolvedDownloader
        self.engine = engine ?? LocalAIEngineRouter.shared
        self.models = (models ?? LLMModelCatalog.allModels).map {
            Self.resolvedModel($0, downloader: resolvedDownloader)
        }
    }

    func state(for model: LLMModel) -> ModelDownloadState {
        downloadStates[model.id] ?? (model.isDownloaded ? .downloaded : .notDownloaded)
    }

    func refresh() {
        Task { [weak self] in
            guard let self else {
                return
            }

            guard let providerModels = try? await engine.availableModels() else {
                models = LLMModelCatalog.allModels.map {
                    Self.resolvedModel($0, downloader: self.downloader)
                }
                return
            }

            // The engines already resolved every local model, so the catalog only fills in
            // anything they left out (API models need no resolving). The engines' catalogs never
            // mark models as loaded, so ask which ones are in memory.
            var merged = LLMModelCatalog.mergedModels(defaults: providerModels, custom: LLMModelCatalog.allModels)
            for index in merged.indices where merged[index].provider != .api {
                merged[index].isLoaded = await engine.isLoaded(merged[index])
            }
            models = merged
        }
    }

    func download(_ model: LLMModel) {
        guard case .downloading = state(for: model) else {
            startDownload(model)
            return
        }
    }

    func deleteDownloadedModel(_ model: LLMModel) {
        guard state(for: model) == .downloaded else {
            return
        }

        // A file added from elsewhere stays where it is. Without it in the list, there's no
        // entry left offering a download that can't work.
        guard model.bookmarkData == nil else {
            removeCustomModel(model)
            return
        }

        Task { [weak self] in
            guard let self else {
                return
            }

            // Unload first, so its memory is freed. llama.cpp maps the file, so its disk space
            // isn't freed until it's unloaded either.
            try? await engine.unload(model: model)

            do {
                switch model.provider {
                case .mlx:
                    try downloader.deleteDownloadedModel(model)
                    markDeleted(modelID: model.id)
                case .llamaCpp:
                    try downloader.deleteGGUFModel(model)
                    markDeleted(modelID: model.id)
                case .api:
                    break
                }
            } catch {
                downloadStates[model.id] = .failed(error.localizedDescription)
            }
        }
    }

    func load(_ model: LLMModel) {
        downloadStates[model.id] = .loading

        Task { [weak self] in
            guard let self else {
                return
            }

            do {
                try await engine.load(model: model)
                markLoaded(modelID: model.id, isLoaded: true)
                downloadStates[model.id] = .downloaded
                refresh()
            } catch {
                downloadStates[model.id] = .failed(error.localizedDescription)
            }
        }
    }

    func unload(_ model: LLMModel) {
        downloadStates[model.id] = .unloading

        Task { [weak self] in
            guard let self else {
                return
            }

            do {
                try await engine.unload(model: model)
                markLoaded(modelID: model.id, isLoaded: false)
                downloadStates[model.id] = .downloaded
                refresh()
            } catch {
                downloadStates[model.id] = .failed(error.localizedDescription)
            }
        }
    }

    func removeCustomModel(_ model: LLMModel) {
        guard isCustomModel(model), !isDownloading(model) else {
            return
        }

        let engine = engine
        Task { try? await engine.unload(model: model) }

        do {
            switch model.provider {
            case .mlx:
                try downloader.deleteDownloadedModel(model)
            case .llamaCpp:
                try downloader.deleteGGUFModel(model)
            case .api:
                break
            }
            models.removeAll { $0.id == model.id }
            downloadStates[model.id] = nil
            persistCustomModels()
            addModelError = nil
        } catch {
            downloadStates[model.id] = .failed(error.localizedDescription)
        }
    }

    func isCustomModel(_ model: LLMModel) -> Bool {
        !LLMModel.defaultManagedModels.contains { $0.id == model.id }
    }

    @discardableResult
    func addModel(fromHuggingFaceInput input: String) -> Bool {
        do {
            let repository = try LLMModelCatalog.repository(fromHuggingFaceInput: input)
            let model = LLMModel.customHuggingFaceModel(repository: repository)

            guard !models.contains(where: { $0.repository.caseInsensitiveCompare(model.repository) == .orderedSame }) else {
                addModelError = "This model is already in the list."
                return false
            }

            models.append(downloader.modelWithLocalStatus(model))
            persistCustomModels()
            addModelError = nil
            return true
        } catch {
            addModelError = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func addLocalGGUFModel(from url: URL) -> Bool {
        let fileName = url.lastPathComponent
        guard fileName.lowercased().hasSuffix(".gguf") else {
            addModelError = "The selected file is not a .gguf model."
            return false
        }

        var model = LLMModel.customLlamaCppModel(name: fileName, localPath: url.path)
        // Without this, the file can't be opened after the app is relaunched.
        model.bookmarkData = try? url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        guard !models.contains(where: { $0.id == model.id }) else {
            addModelError = "This model is already in your library."
            return false
        }

        models.append(model)
        downloadStates[model.id] = .downloaded
        persistCustomModels()
        addModelError = nil
        return true
    }

    /// Downloads under way, so each can be stopped.
    private var downloadTasks: [LLMModel.ID: Task<Void, Never>] = [:]

    /// Stops a download. Starting it again carries on with what's missing.
    func cancelDownload(_ model: LLMModel) {
        downloadTasks[model.id]?.cancel()
    }

    private func startDownload(_ model: LLMModel) {
        downloadStates[model.id] = .downloading(progress: 0)

        downloadTasks[model.id] = Task { [weak self] in
            guard let self else {
                return
            }

            defer { downloadTasks[model.id] = nil }

            do {
                switch model.provider {
                case .mlx:
                    let localURL = try await downloader.download(model: model) { progress in
                        self.updateDownloadProgress(progress, for: model.id)
                    }
                    markDownloaded(
                        modelID: model.id,
                        resolvedModel: downloader.modelWithLocalStatus(model),
                        fallbackLocalPath: localURL.path
                    )
                case .llamaCpp:
                    let localURL = try await downloader.downloadGGUF(model: model) { progress in
                        self.updateDownloadProgress(progress, for: model.id)
                    }
                    markDownloaded(
                        modelID: model.id,
                        resolvedModel: downloader.ggufModelWithLocalStatus(model),
                        fallbackLocalPath: localURL.path
                    )
                case .api:
                    markDownloaded(modelID: model.id, resolvedModel: model, fallbackLocalPath: "")
                }
                downloadStates[model.id] = .downloaded
                refresh()
            } catch where error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled {
                downloadStates[model.id] = .notDownloaded
            } catch {
                downloadStates[model.id] = .failed(error.localizedDescription)
            }
        }
    }

    /// The screen shows whole percents, so only publish when that changes. Ignores updates
    /// that arrive after the download has finished.
    private func updateDownloadProgress(_ progress: Double, for modelID: LLMModel.ID) {
        guard case .downloading(let current) = downloadStates[modelID] else {
            return
        }

        guard Int(current * 100) != Int(progress * 100) else {
            return
        }

        downloadStates[modelID] = .downloading(progress: progress)
    }

    private func markDownloaded(
        modelID: LLMModel.ID,
        resolvedModel: LLMModel,
        fallbackLocalPath: String
    ) {
        guard let index = models.firstIndex(where: { $0.id == modelID }) else {
            return
        }

        models[index] = resolvedModel
        if resolvedModel.provider == .mlx || resolvedModel.provider == .llamaCpp {
            models[index].localPath = resolvedModel.localPath ?? fallbackLocalPath
        }
        models[index].isDownloaded = true
    }

    private func markLoaded(modelID: LLMModel.ID, isLoaded: Bool) {
        guard let index = models.firstIndex(where: { $0.id == modelID }) else {
            return
        }

        models[index].isLoaded = isLoaded
    }

    private func markDeleted(modelID: LLMModel.ID) {
        guard let index = models.firstIndex(where: { $0.id == modelID }) else {
            return
        }

        models[index].localPath = nil
        models[index].isDownloaded = false
        models[index].isLoaded = false
        downloadStates[modelID] = .notDownloaded
        persistCustomModels()
    }

    private func persistCustomModels() {
        let defaultIDs = Set(LLMModel.defaultManagedModels.map(\.id))
        let customModels = models
            .filter { !defaultIDs.contains($0.id) && $0.provider != .api }
            .map { model in
                var storedModel = model
                if model.provider == .mlx {
                    storedModel.localPath = nil
                    storedModel.isDownloaded = false
                }
                storedModel.isLoaded = false
                return storedModel
            }

        LLMModelCatalog.saveCustomModels(customModels)
    }

    private func isDownloading(_ model: LLMModel) -> Bool {
        if case .downloading = state(for: model) {
            return true
        }

        return false
    }

    private static func resolvedModel(_ model: LLMModel, downloader: HuggingFaceModelDownloader) -> LLMModel {
        switch model.provider {
        case .mlx:
            return downloader.modelWithLocalStatus(model)
        case .llamaCpp:
            return downloader.ggufModelWithLocalStatus(model)
        case .api:
            return model
        }
    }
}

enum ModelDownloadState: Equatable {
    case notDownloaded
    case downloading(progress: Double)
    case loading
    case unloading
    case downloaded
    case failed(String)
}
