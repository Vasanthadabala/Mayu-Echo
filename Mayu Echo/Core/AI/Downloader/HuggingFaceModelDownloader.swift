import Foundation

nonisolated final class HuggingFaceModelDownloader {
    private let baseURL = URL(string: "https://huggingface.co")!
    private let apiBaseURL = URL(string: "https://huggingface.co/api/models")!
    private let fileManager: FileManager
    private let revision: String

    init(fileManager: FileManager = .default, revision: String = "main") {
        self.fileManager = fileManager
        self.revision = revision
    }

    static var mlxModelsDirectoryURL: URL {
        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return applicationSupport
            .appendingPathComponent("Mayu Echo", isDirectory: true)
            .appendingPathComponent("AI Models", isDirectory: true)
    }

    static var ggufModelsDirectoryURL: URL {
        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return applicationSupport
            .appendingPathComponent("Mayu Echo", isDirectory: true)
            .appendingPathComponent("GGUF Models", isDirectory: true)
    }

    static func totalDownloadedModelsSize() -> String {
        let fileManager = FileManager.default
        var totalBytes: Int64 = 0

        for dir in [mlxModelsDirectoryURL, ggufModelsDirectoryURL] {
            if let enumerator = fileManager.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) {
                for case let fileURL as URL in enumerator {
                    if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                        totalBytes += Int64(size)
                    }
                }
            }
        }

        guard totalBytes > 0 else {
            return "0 MB"
        }

        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useGB, .useMB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: totalBytes)
    }

    func modelWithLocalStatus(_ model: LLMModel) -> LLMModel {
        var resolvedModel = model
        let directory = localDirectory(for: model)
        let isDownloaded = fileManager.fileExists(atPath: completionMarkerURL(for: model).path)

        resolvedModel.localPath = isDownloaded ? directory.path : nil
        resolvedModel.isDownloaded = isDownloaded

        if let config = config(in: directory) {
            resolvedModel.contextLength = config.contextLength ?? model.contextLength
            resolvedModel.memory = isDownloaded
                ? ModelMemory(modelBytes: weightsSize(in: directory), bytesPerToken: config.bytesPerToken)
                : nil
        }

        return resolvedModel
    }

    private func weightsSize(in directory: URL) -> Int {
        let files = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey]
        )

        return (files ?? [])
            .filter { $0.pathExtension == "safetensors" }
            .reduce(0) { $0 + fileSize(of: $1) }
    }

    private func fileSize(of url: URL) -> Int {
        (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
    }

    func download(
        model: LLMModel,
        progress: @MainActor @escaping (DownloadProgress) -> Void
    ) async throws -> URL {
        let directory = localDirectory(for: model)

        if fileManager.fileExists(atPath: completionMarkerURL(for: model).path) {
            await progress(.finished)
            return directory
        }

        let info = try await fetchModelInfo(repository: model.repository)
        guard info.hasSafetensors else {
            throw HuggingFaceDownloadError.notMLXModel(model.repository)
        }
        let files = info.downloadableFiles

        guard !files.isEmpty else {
            throw HuggingFaceDownloadError.emptyRepository(model.repository)
        }

        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        await progress(DownloadProgress(fraction: 0.02))

        let totalDownloadSize = files.reduce(Int64(0)) { partialResult, file in
            partialResult + file.progressSize
        }
        recordTotalSize(totalDownloadSize, in: directory)
        var completedDownloadSize: Int64 = 0

        for file in files {
            try Task.checkCancellation()

            let filename = file.filename
            let destinationURL = localFileURL(for: filename, in: directory)
            if fileManager.fileExists(atPath: destinationURL.path) {
                completedDownloadSize += file.progressSize
                await progress(downloadProgress(completedBytes: completedDownloadSize, totalBytes: totalDownloadSize))
                continue
            }

            let sourceURL = resolveURL(repository: model.repository, filename: filename)
            let completedSizeBeforeFile = completedDownloadSize
            try fileManager.createDirectory(
                at: destinationURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )

            let partialURL = partialFileURL(for: destinationURL)
            if try finalizeCompletedPartialFile(
                destinationURL: destinationURL,
                partialURL: partialURL,
                expectedSize: file.size
            ) {
                completedDownloadSize += file.progressSize
                await progress(downloadProgress(completedBytes: completedDownloadSize, totalBytes: totalDownloadSize))
                continue
            }

            let response = try await downloadFile(
                from: sourceURL,
                destinationURL: destinationURL,
                partialURL: partialURL,
                expectedSize: file.size
            ) { downloadedBytes in
                Task { @MainActor in
                    progress(
                        self.downloadProgress(
                            completedBytes: completedSizeBeforeFile + min(downloadedBytes, file.progressSize),
                            totalBytes: totalDownloadSize
                        )
                    )
                }
            }
            try validate(response: response, filename: filename)
            completedDownloadSize += file.progressSize
            await progress(downloadProgress(completedBytes: completedDownloadSize, totalBytes: totalDownloadSize))
        }

        try writeManifest(info: info, model: model, files: files.map(\.filename), directory: directory)
        await progress(DownloadProgress(fraction: 1, completedBytes: totalDownloadSize, totalBytes: totalDownloadSize))
        return directory
    }

    // MARK: - Stopped downloads

    /// What a download that was stopped left on disk, or nil if it left nothing worth showing.
    /// The total is known once a download has started since this was added.
    func partialDownload(of model: LLMModel) -> DownloadProgress? {
        guard model.bookmarkData == nil, let (directory, marker) = downloadLocation(for: model),
              fileManager.fileExists(atPath: directory.path),
              !fileManager.fileExists(atPath: marker.path) else {
            return nil
        }

        let bytes = filesSize(in: directory)

        // A few small files, like its settings, aren't worth offering to resume or delete.
        guard bytes >= Self.smallestPartialDownload else {
            return nil
        }

        let total = (try? String(contentsOf: directory.appendingPathComponent(Self.sizeFileName), encoding: .utf8))
            .flatMap { Int64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .flatMap { $0 > 0 ? $0 : nil }

        return DownloadProgress(
            fraction: total.map { min(Double(bytes) / Double($0), 1) } ?? 0,
            completedBytes: bytes,
            totalBytes: total
        )
    }

    /// Deletes what a stopped download left. A finished download is left alone.
    func deletePartialDownload(of model: LLMModel) throws {
        guard model.bookmarkData == nil, let (directory, marker) = downloadLocation(for: model),
              fileManager.fileExists(atPath: directory.path),
              !fileManager.fileExists(atPath: marker.path) else {
            return
        }

        try fileManager.removeItem(at: directory)
    }

    /// Whether a download that failed this way may get through if it's tried again, carrying on
    /// from what arrived.
    static func isWorthRetrying(_ error: Error) -> Bool {
        if case HuggingFaceDownloadError.badResponse(_, let statusCode) = error {
            return RemoteAPIEngine.mayPass(statusCode: statusCode)
        }

        return NetworkRetry.isTransient(error)
    }

    /// Less than this is only a model's small files, not part of its weights.
    static let smallestPartialDownload: Int64 = 1_000_000
    /// Holds a download's total size, so a stopped one can say how much of it is there.
    private static let sizeFileName = ".download-size"

    private func downloadLocation(for model: LLMModel) -> (directory: URL, marker: URL)? {
        switch model.provider {
        case .mlx:
            return (localDirectory(for: model), completionMarkerURL(for: model))
        case .llamaCpp:
            return (ggufDirectory(for: model), ggufCompletionMarkerURL(for: model))
        case .api:
            return nil
        }
    }

    private func recordTotalSize(_ bytes: Int64?, in directory: URL) {
        guard let bytes, bytes > 0 else {
            return
        }

        try? Data(String(bytes).utf8).write(to: directory.appendingPathComponent(Self.sizeFileName), options: .atomic)
    }

    /// Every file in the folder, partly downloaded ones included.
    private func filesSize(in directory: URL) -> Int64 {
        let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey]

        guard let files = fileManager.enumerator(at: directory, includingPropertiesForKeys: keys) else {
            return 0
        }

        var total: Int64 = 0

        for case let file as URL in files {
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else {
                continue
            }

            total += Int64(values.fileSize ?? 0)
        }

        return total
    }

    func deleteDownloadedModel(_ model: LLMModel) throws {
        let directory = localDirectory(for: model)

        guard fileManager.fileExists(atPath: directory.path) else {
            return
        }

        try fileManager.removeItem(at: directory)
    }

    // MARK: - GGUF (llama.cpp) single-file models

    func ggufModelWithLocalStatus(_ model: LLMModel) -> LLMModel {
        // An imported file can only be checked and read with the access its bookmark gives.
        model.withLocalFileAccess { resolvedGGUFModel(model) }
    }

    private func resolvedGGUFModel(_ model: LLMModel) -> LLMModel {
        var resolved = model
        let isComplete = fileManager.fileExists(atPath: ggufCompletionMarkerURL(for: model).path)
        var fileURL = isComplete ? ggufFileURL(for: model) : nil

        // A .gguf file the user added from elsewhere on disk has no marker here; keep its path.
        if fileURL == nil,
           let imported = model.importedFileURL,
           imported.pathExtension.lowercased() == "gguf",
           fileManager.fileExists(atPath: imported.path) {
            fileURL = imported
        }

        // An added file that's missing keeps its path. It may only be on a disk that isn't
        // connected, and without a path it would look like a model to download.
        resolved.localPath = fileURL?.path ?? (model.bookmarkData == nil ? nil : model.localPath)
        resolved.isDownloaded = fileURL != nil

        if let fileURL, let header = GGUFHeader(fileAt: fileURL) {
            resolved.contextLength = header.contextLength ?? model.contextLength
            resolved.memory = ModelMemory(
                modelBytes: fileSize(of: fileURL),
                bytesPerToken: header.bytesPerToken
            )
        }

        return resolved
    }

    func ggufFileURL(for model: LLMModel) -> URL? {
        let directory = ggufDirectory(for: model)

        guard let files = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ) else {
            return nil
        }

        return files.first { $0.pathExtension.lowercased() == "gguf" }
    }

    func deleteGGUFModel(_ model: LLMModel) throws {
        let directory = ggufDirectory(for: model)

        guard fileManager.fileExists(atPath: directory.path) else {
            return
        }

        try fileManager.removeItem(at: directory)
    }

    func downloadGGUF(
        model: LLMModel,
        progress: @MainActor @escaping (DownloadProgress) -> Void
    ) async throws -> URL {
        if fileManager.fileExists(atPath: ggufCompletionMarkerURL(for: model).path),
           let existing = ggufFileURL(for: model) {
            await progress(.finished)
            return existing
        }

        await progress(DownloadProgress(fraction: 0.01))

        let info = try await fetchModelInfo(repository: model.repository)
        let candidates = info.siblings.filter { sibling in
            let name = sibling.rfilename.lowercased()
            return name.hasSuffix(".gguf") && !name.contains("-of-")
        }

        guard let chosen = preferredGGUF(from: candidates) else {
            throw HuggingFaceDownloadError.emptyRepository(model.repository)
        }

        let directory = ggufDirectory(for: model)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        let destinationURL = directory.appendingPathComponent(chosen.rfilename)
        let expectedSize = chosen.downloadSize
        recordTotalSize(expectedSize, in: directory)

        let partialURL = partialFileURL(for: destinationURL)
        // A partial file that already has every byte (the app quit before moving it) only needs
        // moving into place. Resuming it would ask for an empty range, which the server rejects.
        if !fileManager.fileExists(atPath: destinationURL.path),
           try !finalizeCompletedPartialFile(
               destinationURL: destinationURL,
               partialURL: partialURL,
               expectedSize: expectedSize
           ) {
            let sourceURL = resolveURL(repository: model.repository, filename: chosen.rfilename)

            let response = try await downloadFile(
                from: sourceURL,
                destinationURL: destinationURL,
                partialURL: partialURL,
                expectedSize: expectedSize
            ) { downloadedBytes in
                Task { @MainActor in
                    progress(DownloadProgress(
                        fraction: self.progressValue(
                            completedBytes: downloadedBytes,
                            totalBytes: expectedSize ?? max(downloadedBytes, 1)
                        ),
                        completedBytes: downloadedBytes,
                        totalBytes: expectedSize
                    ))
                }
            }

            try validate(response: response, filename: chosen.rfilename)
        }

        try Data().write(to: ggufCompletionMarkerURL(for: model), options: .atomic)
        await progress(DownloadProgress(fraction: 1, completedBytes: expectedSize ?? 0, totalBytes: expectedSize))
        return destinationURL
    }

    private func preferredGGUF(from candidates: [HuggingFaceModelInfo.Sibling]) -> HuggingFaceModelInfo.Sibling? {
        let priorities = ["q4_k_m", "q4_k_s", "q4_0", "q5_k_m", "q8_0"]

        for keyword in priorities {
            if let match = candidates.first(where: { $0.rfilename.lowercased().contains(keyword) }) {
                return match
            }
        }

        return candidates.first
    }

    private var ggufModelsDirectory: URL {
        let applicationSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return applicationSupport
            .appendingPathComponent("Mayu Echo", isDirectory: true)
            .appendingPathComponent("GGUF Models", isDirectory: true)
    }

    private func ggufDirectory(for model: LLMModel) -> URL {
        ggufModelsDirectory
            .appendingPathComponent(model.repository.replacingOccurrences(of: "/", with: "--"), isDirectory: true)
    }

    private func ggufCompletionMarkerURL(for model: LLMModel) -> URL {
        ggufDirectory(for: model).appendingPathComponent(".download-complete")
    }

    private func fetchModelInfo(repository: String) async throws -> HuggingFaceModelInfo {
        let url = modelAPIURL(repository: repository)
        let (data, response) = try await URLSession.shared.data(from: url)
        try validate(response: response, filename: repository)

        do {
            return try JSONDecoder().decode(HuggingFaceModelInfo.self, from: data)
        } catch {
            throw HuggingFaceDownloadError.invalidModelInfo(repository)
        }
    }

    private func writeManifest(
        info: HuggingFaceModelInfo,
        model: LLMModel,
        files: [String],
        directory: URL
    ) throws {
        let manifest = HuggingFaceModelManifest(
            repository: model.repository,
            revision: revision,
            sha: info.sha,
            downloadedAt: Date(),
            files: files
        )
        let data = try JSONEncoder.prettyPrinted.encode(manifest)
        try data.write(to: manifestURL(for: model), options: .atomic)
        try Data().write(to: completionMarkerURL(for: model), options: .atomic)
    }

    private func validate(response: URLResponse, filename: String) throws {
        guard let httpResponse = response as? HTTPURLResponse else {
            return
        }

        guard (200..<300).contains(httpResponse.statusCode) else {
            throw HuggingFaceDownloadError.badResponse(filename, httpResponse.statusCode)
        }
    }

    private func downloadFile(
        from sourceURL: URL,
        destinationURL: URL,
        partialURL: URL,
        expectedSize: Int64?,
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws -> URLResponse {
        guard ActiveDownloads.shared.begin(partialURL.path) else {
            throw HuggingFaceDownloadError.alreadyDownloading(destinationURL.lastPathComponent)
        }
        defer { ActiveDownloads.shared.end(partialURL.path) }

        let resumeOffset = try resumablePartialSize(at: partialURL, expectedSize: expectedSize)
        var request = URLRequest(url: sourceURL)

        if resumeOffset > 0 {
            request.setValue("bytes=\(resumeOffset)-", forHTTPHeaderField: "Range")
        }

        let delegate = HuggingFaceResumableDownloadDelegate(
            partialURL: partialURL,
            destinationURL: destinationURL,
            fileManager: fileManager,
            resumeOffset: resumeOffset,
            expectedSize: expectedSize,
            progress: progress
        )
        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1

        let session = URLSession(
            configuration: .default,
            delegate: delegate,
            delegateQueue: delegateQueue
        )

        defer {
            session.finishTasksAndInvalidate()
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(continuation: continuation)
                let task = session.dataTask(with: request)
                delegate.setTask(task)
                task.resume()
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    private func finalizeCompletedPartialFile(
        destinationURL: URL,
        partialURL: URL,
        expectedSize: Int64?
    ) throws -> Bool {
        guard let expectedSize,
              fileManager.fileExists(atPath: partialURL.path) else {
            return false
        }

        let partialSize = try fileSize(at: partialURL)

        guard partialSize >= expectedSize else {
            return false
        }

        if partialSize > expectedSize {
            try fileManager.removeItem(at: partialURL)
            return false
        }

        if fileManager.fileExists(atPath: destinationURL.path) {
            try fileManager.removeItem(at: destinationURL)
        }

        try fileManager.moveItem(at: partialURL, to: destinationURL)
        return true
    }

    private func resumablePartialSize(at partialURL: URL, expectedSize: Int64?) throws -> Int64 {
        guard fileManager.fileExists(atPath: partialURL.path) else {
            return 0
        }

        let partialSize = try fileSize(at: partialURL)

        if let expectedSize, partialSize > expectedSize {
            try fileManager.removeItem(at: partialURL)
            return 0
        }

        return max(partialSize, 0)
    }

    private func fileSize(at url: URL) throws -> Int64 {
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }

    private func downloadProgress(completedBytes: Int64, totalBytes: Int64) -> DownloadProgress {
        DownloadProgress(
            fraction: progressValue(completedBytes: completedBytes, totalBytes: totalBytes),
            completedBytes: completedBytes,
            totalBytes: totalBytes
        )
    }

    private func progressValue(completedBytes: Int64, totalBytes: Int64) -> Double {
        guard totalBytes > 0 else {
            return 1
        }

        return min(max(Double(completedBytes) / Double(totalBytes), 0), 1)
    }

    private func modelAPIURL(repository: String) -> URL {
        let url = apiBaseURL.appending(pathComponents: repositoryPathComponents(repository))
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "blobs", value: "true")
        ]

        return components?.url ?? url
    }

    private func resolveURL(repository: String, filename: String) -> URL {
        baseURL.appending(pathComponents: repositoryPathComponents(repository) + ["resolve", revision] + filePathComponents(filename))
    }

    private func localDirectory(for model: LLMModel) -> URL {
        modelsDirectory
            .appendingPathComponent(model.repository.replacingOccurrences(of: "/", with: "--"), isDirectory: true)
    }

    private var modelsDirectory: URL {
        let applicationSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return applicationSupport
            .appendingPathComponent("Mayu Echo", isDirectory: true)
            .appendingPathComponent("AI Models", isDirectory: true)
    }

    private func manifestURL(for model: LLMModel) -> URL {
        localDirectory(for: model).appendingPathComponent("mayu-model-manifest.json")
    }

    private func completionMarkerURL(for model: LLMModel) -> URL {
        localDirectory(for: model).appendingPathComponent(".download-complete")
    }

    private func partialFileURL(for destinationURL: URL) -> URL {
        destinationURL.appendingPathExtension("download")
    }

    private func localFileURL(for filename: String, in directory: URL) -> URL {
        filePathComponents(filename).reduce(directory) { partialURL, component in
            partialURL.appendingPathComponent(component)
        }
    }

    private func config(in directory: URL) -> HuggingFaceModelConfig? {
        let configURL = directory.appendingPathComponent("config.json")

        guard fileManager.fileExists(atPath: configURL.path),
              let data = try? Data(contentsOf: configURL) else {
            return nil
        }

        return try? JSONDecoder().decode(HuggingFaceModelConfig.self, from: data)
    }

    private func repositoryPathComponents(_ repository: String) -> [String] {
        repository
            .split(separator: "/")
            .map(String.init)
    }

    private func filePathComponents(_ filename: String) -> [String] {
        filename
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}

private nonisolated struct HuggingFaceModelInfo: Decodable {
    let sha: String?
    let siblings: [Sibling]

    /// Whether the repository has weights MLX can load.
    var hasSafetensors: Bool {
        siblings.contains { $0.rfilename.lowercased().hasSuffix(".safetensors") }
    }

    /// The files an MLX model needs. Repositories often also carry the same weights in other
    /// formats (GGUF, PyTorch, ONNX), which MLX can't use and can add tens of gigabytes.
    var downloadableFiles: [DownloadFile] {
        let unusedExtensions: Set<String> = [
            "gguf", "bin", "pt", "pth", "ckpt", "onnx", "onnx_data", "h5", "msgpack", "ot", "tflite", "mlmodel",
        ]
        let unusedFolders = ["original/", "onnx/", "coreml/", "openvino/"]

        return siblings
            .filter { !$0.rfilename.hasSuffix("/") }
            .filter { sibling in
                let name = sibling.rfilename.lowercased()
                let fileExtension = (name as NSString).pathExtension
                return !unusedExtensions.contains(fileExtension)
                    && !unusedFolders.contains { name.hasPrefix($0) }
            }
            .map { sibling in
                DownloadFile(
                    filename: sibling.rfilename,
                    size: sibling.downloadSize
                )
            }
    }

    nonisolated struct Sibling: Decodable {
        let rfilename: String
        let size: Int64?
        let lfs: LFS?

        var downloadSize: Int64? {
            lfs?.size ?? size
        }
    }

    nonisolated struct LFS: Decodable {
        let size: Int64?
    }
}

/// Partial files being written right now, across every downloader, so two downloads of the
/// same model never write into the same file at once.
private nonisolated final class ActiveDownloads: @unchecked Sendable {
    static let shared = ActiveDownloads()

    private let lock = NSLock()
    private var paths = Set<String>()

    func begin(_ path: String) -> Bool {
        lock.withLock { paths.insert(path).inserted }
    }

    func end(_ path: String) {
        lock.withLock { _ = paths.remove(path) }
    }
}

/// How far a download has got: the share done, and how many bytes of how many.
nonisolated struct DownloadProgress: Equatable, Sendable {
    /// From 0 to 1.
    var fraction: Double
    var completedBytes: Int64 = 0
    /// Nil until the size is known.
    var totalBytes: Int64?

    static let finished = DownloadProgress(fraction: 1)

    /// "3.4 GB of 15.4 GB downloaded", or "3.4 GB downloaded" without the total, for a
    /// download that was stopped.
    var stoppedText: String {
        sizeText.map { "\($0) downloaded" } ?? "\(completedBytes.formatted(ByteCountFormatStyle(style: .file))) downloaded"
    }

    /// "1.2 GB of 15.4 GB", or nil before the size is known.
    var sizeText: String? {
        guard let totalBytes, totalBytes > 1 else {
            return nil
        }

        let style = ByteCountFormatStyle(style: .file)
        return "\(min(completedBytes, totalBytes).formatted(style)) of \(totalBytes.formatted(style))"
    }
}

private nonisolated struct DownloadFile {
    let filename: String
    let size: Int64?

    var progressSize: Int64 {
        max(size ?? 1, 1)
    }
}

private nonisolated struct HuggingFaceModelManifest: Encodable {
    let repository: String
    let revision: String
    let sha: String?
    let downloadedAt: Date
    let files: [String]
}

nonisolated struct HuggingFaceModelConfig: Decodable {
    let maxPositionEmbeddings: Int?
    let modelMaxLength: Int?
    let maxSequenceLength: Int?
    let slidingWindow: Int?
    let useSlidingWindow: Bool?
    let layers: Int?
    let heads: Int?
    let keyValueHeads: Int?
    let headSize: Int?
    let hiddenSize: Int?

    /// How much memory each token of context needs.
    var bytesPerToken: Int? {
        ModelMemory.bytesPerToken(
            layers: layers,
            keyValueHeads: keyValueHeads ?? heads,
            headSize: headSize ?? hiddenSize.flatMap { size in
                heads.flatMap { $0 > 0 ? size / $0 : nil }
            }
        )
    }

    var contextLength: Int? {
        if let modelMaxLength, modelMaxLength > 0 {
            return modelMaxLength
        }

        if let maxSequenceLength, maxSequenceLength > 0 {
            return maxSequenceLength
        }

        if useSlidingWindow == true, let slidingWindow, slidingWindow > 0 {
            return slidingWindow
        }

        return maxPositionEmbeddings
    }

    enum CodingKeys: String, CodingKey {
        case maxPositionEmbeddings = "max_position_embeddings"
        case modelMaxLength = "model_max_length"
        case maxSequenceLength = "max_sequence_length"
        case slidingWindow = "sliding_window"
        case useSlidingWindow = "use_sliding_window"
        case layers = "num_hidden_layers"
        case heads = "num_attention_heads"
        case keyValueHeads = "num_key_value_heads"
        case headSize = "head_dim"
        case hiddenSize = "hidden_size"
    }
}

private nonisolated enum HuggingFaceDownloadError: LocalizedError {
    case badResponse(String, Int)
    case emptyRepository(String)
    case invalidModelInfo(String)
    case incompleteFile(String)
    case missingDownloadedFile
    case alreadyDownloading(String)
    case notMLXModel(String)

    var errorDescription: String? {
        switch self {
        case .alreadyDownloading(let filename):
            return "\(filename) is already downloading."
        case .notMLXModel(let repository):
            return "\(repository) has no MLX weights (.safetensors files), so it can't run with MLX."
        case .badResponse(let name, 401):
            return "Hugging Face has no public model with \(name). It may be misspelled, or be private, or ask you to sign in and accept its terms first. Mayu Echo can only download public models."
        case .badResponse(let name, 403):
            return "Hugging Face asks you to accept this model’s terms before downloading \(name). Mayu Echo can only download models that don’t."
        case .badResponse(let name, 404):
            return "Hugging Face couldn’t find \(name). It may have been moved or removed."
        case .badResponse(let name, let statusCode):
            return "Hugging Face couldn’t send \(name) (HTTP \(statusCode)). Try again in a while."
        case .emptyRepository(let repository):
            return "No downloadable files were found for \(repository)."
        case .invalidModelInfo(let repository):
            return "Could not read model info for \(repository)."
        case .incompleteFile(let filename):
            return "\(filename) did not finish downloading."
        case .missingDownloadedFile:
            return "The downloaded file could not be prepared."
        }
    }
}

private final class HuggingFaceResumableDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let partialURL: URL
    private let destinationURL: URL
    private let fileManager: FileManager
    private let resumeOffset: Int64
    private let expectedSize: Int64?
    private let progress: @Sendable (Int64) -> Void
    private let lock = NSLock()
    private var isCancelled = false
    private var continuation: CheckedContinuation<URLResponse, Error>?
    private var task: URLSessionDataTask?
    private var response: URLResponse?
    private var fileHandle: FileHandle?
    private var baseBytesWritten: Int64 = 0
    private var bytesWrittenInRequest: Int64 = 0
    private var lastReportedBytes: Int64 = 0
    private var deferredError: Error?

    /// Data arrives in small chunks, tens of thousands per model. Reporting each one would flood
    /// the main thread, so report about every 0.25% of the file (at least 4 MB).
    private var progressStep: Int64 {
        max((expectedSize ?? 0) / 400, 4 * 1_024 * 1_024)
    }

    init(
        partialURL: URL,
        destinationURL: URL,
        fileManager: FileManager,
        resumeOffset: Int64,
        expectedSize: Int64?,
        progress: @escaping @Sendable (Int64) -> Void
    ) {
        self.partialURL = partialURL
        self.destinationURL = destinationURL
        self.fileManager = fileManager
        self.resumeOffset = resumeOffset
        self.expectedSize = expectedSize
        self.progress = progress
    }

    func start(continuation: CheckedContinuation<URLResponse, Error>) {
        lock.withLock {
            self.continuation = continuation
        }
    }

    func setTask(_ task: URLSessionDataTask) {
        let wasCancelled = lock.withLock {
            self.task = task
            return isCancelled
        }

        // Cancelled before there was a task to cancel. Without this, the whole file, perhaps
        // gigabytes, would download anyway.
        if wasCancelled {
            task.cancel()
        }
    }

    func cancel() {
        let currentTask = lock.withLock {
            isCancelled = true
            return task
        }

        currentTask?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        do {
            let statusCode = (response as? HTTPURLResponse)?.statusCode
            if let statusCode, !(200..<300).contains(statusCode) {
                lock.withLock {
                    deferredError = HuggingFaceDownloadError.badResponse(destinationURL.lastPathComponent, statusCode)
                }
                completionHandler(.cancel)
                return
            }

            let shouldRestart = resumeOffset > 0 && statusCode == 200
            let baseBytes = shouldRestart ? 0 : resumeOffset

            if shouldRestart, fileManager.fileExists(atPath: partialURL.path) {
                try fileManager.removeItem(at: partialURL)
            }

            if !fileManager.fileExists(atPath: partialURL.path) {
                fileManager.createFile(atPath: partialURL.path, contents: nil)
            }

            let handle = try FileHandle(forWritingTo: partialURL)
            try handle.seekToEnd()

            lock.withLock {
                self.response = response
                self.fileHandle = handle
                self.baseBytesWritten = baseBytes
                self.bytesWrittenInRequest = 0
                self.lastReportedBytes = baseBytes
            }

            progress(baseBytes)
            completionHandler(.allow)
        } catch {
            lock.withLock {
                deferredError = error
            }
            completionHandler(.cancel)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        var shouldCancel = false
        var shouldReport = false
        let update = lock.withLock {
            do {
                try fileHandle?.write(contentsOf: data)
                bytesWrittenInRequest += Int64(data.count)
            } catch {
                deferredError = error
                shouldCancel = true
            }

            let written = baseBytesWritten + bytesWrittenInRequest
            if written - lastReportedBytes >= progressStep {
                lastReportedBytes = written
                shouldReport = true
            }
            return written
        }

        if shouldCancel {
            dataTask.cancel()
        }

        if shouldReport {
            progress(update)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        closeFileHandle()

        if let error = lock.withLock({ deferredError }) {
            complete(.failure(error))
            return
        }

        if let error {
            complete(.failure(error))
            return
        }

        guard let response = lock.withLock({ response ?? task.response }) else {
            complete(.failure(HuggingFaceDownloadError.missingDownloadedFile))
            return
        }

        do {
            try validateAndMovePartialFile()
            complete(.success(response))
        } catch {
            complete(.failure(error))
        }
    }

    private func validateAndMovePartialFile() throws {
        if let expectedSize {
            let attributes = try fileManager.attributesOfItem(atPath: partialURL.path)
            let partialSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0

            // A bigger file is as wrong as a smaller one: it means bytes were written twice.
            guard partialSize == expectedSize else {
                throw HuggingFaceDownloadError.incompleteFile(partialURL.lastPathComponent)
            }
        }

        if fileManager.fileExists(atPath: destinationURL.path) {
            try fileManager.removeItem(at: destinationURL)
        }

        try fileManager.moveItem(at: partialURL, to: destinationURL)
    }

    private func closeFileHandle() {
        let handle = lock.withLock {
            let handle = fileHandle
            fileHandle = nil
            return handle
        }

        do {
            try handle?.close()
        } catch {
            lock.withLock {
                deferredError = deferredError ?? error
            }
        }
    }

    private func complete(_ result: Result<URLResponse, Error>) {
        let continuation = lock.withLock {
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }

        guard let continuation else {
            return
        }

        switch result {
        case .success(let value):
            continuation.resume(returning: value)
        case .failure(let error):
            continuation.resume(throwing: error)
        }
    }
}

private nonisolated extension JSONEncoder {
    static var prettyPrinted: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}

private nonisolated extension URL {
    func appending(pathComponents components: [String]) -> URL {
        components.reduce(self) { partialURL, component in
            partialURL.appendingPathComponent(component)
        }
    }
}
