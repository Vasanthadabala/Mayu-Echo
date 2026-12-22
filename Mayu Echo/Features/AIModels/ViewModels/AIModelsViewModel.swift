import Foundation
import Combine

@MainActor
final class AIModelsViewModel: ObservableObject {
    /// One model library for the whole app. The Models screen is rebuilt each time it's shown,
    /// so downloads in progress must outlive it, or a second download could start for the same files.
    static let shared = AIModelsViewModel()

    @Published private(set) var models: [LLMModel]
    @Published private(set) var downloadStates: [LLMModel.ID: ModelDownloadState] = [:]
    /// What stopped downloads left on disk, so they can be resumed or deleted.
    @Published private(set) var partialDownloads: [LLMModel.ID: DownloadProgress] = [:]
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
        refreshPartialDownloads()
    }

    func state(for model: LLMModel) -> ModelDownloadState {
        if let state = downloadStates[model.id] {
            return state
        }

        if model.isDownloaded {
            return .downloaded
        }

        return partialDownloads[model.id].map(ModelDownloadState.stopped) ?? .notDownloaded
    }

    /// Looks on disk for what stopped downloads left.
    func refreshPartialDownloads() {
        var found: [LLMModel.ID: DownloadProgress] = [:]

        for model in models where !model.isDownloaded && model.provider != .api {
            found[model.id] = downloader.partialDownload(of: model)
        }

        if partialDownloads != found {
            partialDownloads = found
        }
    }

    /// Deletes what a stopped download left, freeing its space.
    func deletePartialDownload(_ model: LLMModel) {
        switch state(for: model) {
        case .stopped: break
        // One that failed leaves the same behind.
        case .failed where !model.isDownloaded: break
        default: return
        }

        do {
            try downloader.deletePartialDownload(of: model)
            partialDownloads[model.id] = nil
            downloadStates[model.id] = nil
        } catch {
            downloadStates[model.id] = .failed(error.localizedDescription)
        }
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
            refreshPartialDownloads()
        }
    }

    func download(_ model: LLMModel) {
        guard case .downloading = state(for: model) else {
            startDownload(model)
            return
        }
    }

    func deleteDownloadedModel(_ model: LLMModel) {
        // Also one that's on disk but failed to load: deleting it is how to start over.
        let isFailedLoad = if case .failed = state(for: model) { model.isDownloaded } else { false }

        guard state(for: model) == .downloaded || isFailedLoad else {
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

        guard let bookmark = bookmark(for: url) else {
            return false
        }

        model.bookmarkData = bookmark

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

    /// Points an added model at its file again, after it was moved somewhere its bookmark
    /// couldn't follow, or replaced.
    @discardableResult
    func locateGGUFFile(of model: LLMModel, at url: URL) -> Bool {
        guard let index = models.firstIndex(where: { $0.id == model.id }) else {
            return false
        }

        guard url.pathExtension.lowercased() == "gguf" else {
            addModelError = "The selected file is not a .gguf model."
            return false
        }

        guard let bookmark = bookmark(for: url) else {
            return false
        }

        var found = models[index]
        found.localPath = url.path
        found.bookmarkData = bookmark
        models[index] = downloader.ggufModelWithLocalStatus(found)
        downloadStates[model.id] = nil
        persistCustomModels()
        addModelError = nil
        return true
    }

    /// Without this, the file can't be opened after the app is relaunched, so it's not worth
    /// adding. Sets `addModelError` if it can't be made.
    private func bookmark(for url: URL) -> Data? {
        do {
            return try url.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        } catch {
            addModelError = "Mayu Echo can’t keep access to \(url.lastPathComponent) after it quits: \(error.localizedDescription)"
            return nil
        }
    }

    /// Downloads under way, so each can be stopped.
    private var downloadTasks: [LLMModel.ID: Task<Void, Never>] = [:]

    /// Stops a download. Starting it again carries on with what's missing.
    func cancelDownload(_ model: LLMModel) {
        downloadTasks[model.id]?.cancel()
    }

    private func startDownload(_ model: LLMModel) {
        downloadStates[model.id] = .downloading(partialDownloads[model.id] ?? DownloadProgress(fraction: 0))
        partialDownloads[model.id] = nil

        downloadTasks[model.id] = Task { [weak self] in
            guard let self else {
                return
            }

            defer { downloadTasks[model.id] = nil }

            do {
                try await downloadRetrying(model)
                downloadStates[model.id] = .downloaded
                refresh()
            } catch where error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled {
                // What arrived stays, so it can be resumed or deleted.
                downloadStates[model.id] = nil
                partialDownloads[model.id] = downloader.partialDownload(of: model)
            } catch {
                downloadStates[model.id] = .failed(error.localizedDescription)
                partialDownloads[model.id] = downloader.partialDownload(of: model)
            }
        }
    }

    /// How many tries in a row may get nothing before a download is reported as failed.
    private static let maximumDownloadRetries = 5

    /// Downloads a model, carrying on when the connection drops. Models take long enough to
    /// download that a dropped connection is to be expected.
    private func downloadRetrying(_ model: LLMModel) async throws {
        var retries = 0
        var arrived = downloader.partialDownload(of: model)?.completedBytes ?? 0

        while true {
            do {
                return try await downloadOnce(model)
            } catch where HuggingFaceModelDownloader.isWorthRetrying(error) && !Task.isCancelled {
                let nowArrived = downloader.partialDownload(of: model)?.completedBytes ?? 0

                // Any progress starts the count again.
                retries = nowArrived > arrived ? 1 : retries + 1
                arrived = nowArrived

                guard retries <= Self.maximumDownloadRetries else {
                    throw error
                }

                try await Task.sleep(for: .seconds(NetworkRetry.delay(beforeRetry: retries)))
            }
        }
    }

    private func downloadOnce(_ model: LLMModel) async throws {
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
    }

    /// The screen shows whole percents and sizes to a tenth, so only publish when what it
    /// shows changes. Ignores updates that arrive after the download has finished.
    private func updateDownloadProgress(_ progress: DownloadProgress, for modelID: LLMModel.ID) {
        guard case .downloading(let current) = downloadStates[modelID] else {
            return
        }

        guard Int(current.fraction * 100) != Int(progress.fraction * 100)
                || current.sizeText != progress.sizeText else {
            return
        }

        downloadStates[modelID] = .downloading(progress)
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
    case downloading(DownloadProgress)
    /// A download was stopped partway. What arrived is on disk, to resume or delete.
    case stopped(DownloadProgress)
    case loading
    case unloading
    case downloaded
    case failed(String)
}
