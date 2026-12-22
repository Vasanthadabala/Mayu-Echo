import Foundation

nonisolated struct LLMModel: Identifiable, Codable, Hashable, Sendable {
    let id: String
    var displayName: String
    var provider: Provider
    var repository: String
    var localPath: String?
    var contextLength: Int
    var isDownloaded: Bool
    var isLoaded: Bool
    var isRecommendedForCoding: Bool
    var apiProviderConfigID: String?
    /// Known once a model is on this Mac.
    var memory: ModelMemory?
    /// For a .gguf file the user added from elsewhere on disk. The sandbox only lets the app
    /// open a file chosen in an open panel until it quits; this keeps that access.
    var bookmarkData: Data?

    init(
        id: String,
        displayName: String,
        provider: Provider = .mlx,
        repository: String,
        localPath: String? = nil,
        contextLength: Int = 0,
        isDownloaded: Bool = false,
        isLoaded: Bool = false,
        isRecommendedForCoding: Bool = false,
        apiProviderConfigID: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.provider = provider
        self.repository = repository
        self.localPath = localPath
        self.contextLength = contextLength
        self.isDownloaded = isDownloaded
        self.isLoaded = isLoaded
        self.isRecommendedForCoding = isRecommendedForCoding
        self.apiProviderConfigID = apiProviderConfigID
    }

    enum Provider: String, Codable, CaseIterable, Hashable, Sendable {
        case mlx = "MLX"
        case llamaCpp = "llama.cpp"
        case api = "API"
    }

    enum CodingKeys: String, CodingKey {
        case id
        case displayName
        case provider
        case repository
        case localPath
        case contextLength
        case isDownloaded
        case isLoaded
        case isRecommendedForCoding
        case apiProviderConfigID
        case bookmarkData
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        id = try container.decode(String.self, forKey: .id)
        displayName = try container.decode(String.self, forKey: .displayName)
        provider = try container.decodeIfPresent(Provider.self, forKey: .provider) ?? .mlx
        repository = try container.decode(String.self, forKey: .repository)
        localPath = try container.decodeIfPresent(String.self, forKey: .localPath)
        contextLength = try container.decodeIfPresent(Int.self, forKey: .contextLength) ?? 0
        isDownloaded = try container.decodeIfPresent(Bool.self, forKey: .isDownloaded) ?? false
        isLoaded = try container.decodeIfPresent(Bool.self, forKey: .isLoaded) ?? false
        isRecommendedForCoding = try container.decodeIfPresent(Bool.self, forKey: .isRecommendedForCoding) ?? false
        apiProviderConfigID = try container.decodeIfPresent(String.self, forKey: .apiProviderConfigID)
        bookmarkData = try container.decodeIfPresent(Data.self, forKey: .bookmarkData)
        // Read from the model's files each time, instead of being saved.
        memory = nil
    }
}

nonisolated extension LLMModel {
    /// The name without the parts that are the same for nearly every model ("4-bit",
    /// "GGUF", "Instruct"). The row already says whether it's MLX or llama.cpp.
    var shortDisplayName: String {
        [" Instruct 4-bit", " Instruct GGUF", " Instruct", " 4-bit", " GGUF"].reduce(displayName) {
            $0.replacingOccurrences(of: $1, with: "")
        }
    }

    /// Where a model file the user added from elsewhere is now. Its bookmark follows it when
    /// it's moved or renamed, which the saved path doesn't.
    var importedFileURL: URL? {
        var isStale = false

        if let bookmarkData, let url = try? URL(
            resolvingBookmarkData: bookmarkData,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) {
            return url
        }

        return localPath.map { URL(fileURLWithPath: $0) }
    }

    /// Runs `body` with access to a model file the user added from elsewhere on disk, which the
    /// sandbox blocks after a relaunch. Other models need no access, so it just runs `body`.
    func withLocalFileAccess<T>(_ body: () throws -> T) rethrows -> T {
        var isStale = false

        guard let bookmarkData,
              let url = try? URL(
                  resolvingBookmarkData: bookmarkData,
                  options: .withSecurityScope,
                  relativeTo: nil,
                  bookmarkDataIsStale: &isStale
              ),
              url.startAccessingSecurityScopedResource() else {
            return try body()
        }

        defer { url.stopAccessingSecurityScopedResource() }
        return try body()
    }

    static let defaultWorkingContextLength = 32_768
    /// Used for API models when the connection doesn't say. Hosted models almost always
    /// support at least this much.
    static let defaultAPIContextLength = 128_000
    /// llama.cpp sets aside memory for the whole context when it loads a model, so it gets
    /// less than MLX, which uses more only as a chat grows.
    private static let maximumLlamaCppContextLength = 16_384
    /// Used until a model's memory needs are known.
    private static let defaultLlamaCppContextLength = 8_192

    /// How much context a request can really use. API models use their full window. Models
    /// on this Mac use the size chosen in Settings, or, on Auto, what should fit in its memory.
    var workingContextLength: Int {
        workingContextLength(physicalMemory: ProcessInfo.processInfo.physicalMemory, chosen: LocalContextSize.chosen)
    }

    /// - Parameter chosen: The size chosen for models on this Mac, or nil for Auto.
    func workingContextLength(physicalMemory: UInt64, chosen: Int? = nil) -> Int {
        let largest: Int
        let defaultLength: Int

        switch provider {
        case .api:
            return contextLength > 0 ? contextLength : Self.defaultAPIContextLength
        case .llamaCpp:
            largest = Self.maximumLlamaCppContextLength
            defaultLength = Self.defaultLlamaCppContextLength
        case .mlx:
            largest = Self.defaultWorkingContextLength
            defaultLength = Self.defaultWorkingContextLength
        }

        let supported = contextLength > 0 ? contextLength : .max

        if let chosen {
            return min(chosen, supported)
        }

        return memory?.contextLength(upTo: min(largest, supported), physicalMemory: physicalMemory)
            ?? min(defaultLength, supported)
    }

    // MLX runs the newest Qwen models, and Inkling 2. Each one is for a different amount of
    // memory.

    /// For Macs with 8 GB or more.
    static let qwen35_4B4Bit = LLMModel(
        id: "qwen35-4b-4bit",
        displayName: "Qwen3.5 4B 4-bit",
        repository: "mlx-community/Qwen3.5-4B-4bit"
    )

    /// For Macs with 16 GB or more.
    static let qwen35_9B4Bit = LLMModel(
        id: "qwen35-9b-4bit",
        displayName: "Qwen3.5 9B 4-bit",
        repository: "mlx-community/Qwen3.5-9B-4bit",
        isRecommendedForCoding: true
    )

    /// For Macs with 32 GB or more. The best answers, but slower than the 35B, which uses
    /// only 3B parameters for each token.
    static let qwen38_27B4Bit = LLMModel(
        id: "qwen38-27b-4bit",
        displayName: "Qwen3.8 27B 4-bit",
        repository: "mlx-community/Qwen3.8-27B-4bit",
        isRecommendedForCoding: true
    )

    /// For Macs with 32 GB or more.
    static let qwen36_35BA3B4Bit = LLMModel(
        id: "qwen36-35b-a3b-4bit",
        displayName: "Qwen3.6 35B-A3B 4-bit",
        repository: "mlx-community/Qwen3.6-35B-A3B-4bit",
        isRecommendedForCoding: true
    )

    /// For Macs with 32 GB or more. Thinking Machines' 26B model, which uses about 3B
    /// parameters for each token and runs its middle layers three times over. About 17 GB.
    static let inkling2Mini4Bit = LLMModel(
        id: "inkling-2-mini-4bit",
        displayName: "Inkling 2 Mini 4-bit",
        repository: "mlx-community/Inkling-2-Mini-4bit",
        isRecommendedForCoding: true
    )

    static let defaultMLXModels: [LLMModel] = [
        .qwen35_4B4Bit,
        .qwen35_9B4Bit,
        .qwen38_27B4Bit,
        .qwen36_35BA3B4Bit,
        .inkling2Mini4Bit
    ]

    // The llama.cpp built into LLM.swift predates Qwen3.5 and Gemma 4, so its models are
    // from the Qwen3 family.

    static let llamaCppQwen3_4B = LLMModel(
        id: "llamacpp-qwen3-4b-instruct-2507-gguf",
        displayName: "Qwen3 4B Instruct GGUF",
        provider: .llamaCpp,
        repository: "unsloth/Qwen3-4B-Instruct-2507-GGUF",
        contextLength: 262_144
    )

    static let llamaCppQwen3Coder30B = LLMModel(
        id: "llamacpp-qwen3-coder-30b-a3b-instruct-gguf",
        displayName: "Qwen3 Coder 30B-A3B GGUF",
        provider: .llamaCpp,
        repository: "unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF",
        contextLength: 262_144,
        isRecommendedForCoding: true
    )

    static let defaultLlamaCppModels: [LLMModel] = [
        .llamaCppQwen3_4B,
        .llamaCppQwen3Coder30B
    ]

    /// Built-in models that newer ones replaced. Copies already on this Mac stay in the
    /// library as added models (see `LLMModelCatalog.keepDownloadedRetiredModels`), so they
    /// can still be used, or deleted to free the space.
    static let retiredManagedModels: [LLMModel] = [
        LLMModel(
            id: "qwen25-coder-7b-instruct-4bit",
            displayName: "Qwen2.5 Coder 7B Instruct 4-bit",
            repository: "mlx-community/Qwen2.5-Coder-7B-Instruct-4bit",
            isRecommendedForCoding: true
        ),
        LLMModel(
            id: "qwen25-coder-14b-instruct-4bit",
            displayName: "Qwen2.5 Coder 14B Instruct 4-bit",
            repository: "mlx-community/Qwen2.5-Coder-14B-Instruct-4bit",
            isRecommendedForCoding: true
        ),
        LLMModel(
            id: "llamacpp-llama-3-2-3b-instruct-gguf",
            displayName: "Llama 3.2 3B Instruct GGUF",
            provider: .llamaCpp,
            repository: "bartowski/Llama-3.2-3B-Instruct-GGUF",
            contextLength: 131_072
        ),
        LLMModel(
            id: "llamacpp-qwen2-5-coder-7b-instruct-gguf",
            displayName: "Qwen2.5 Coder 7B Instruct GGUF",
            provider: .llamaCpp,
            repository: "bartowski/Qwen2.5-Coder-7B-Instruct-GGUF",
            contextLength: 32_768,
            isRecommendedForCoding: true
        )
    ]

    static let defaultManagedModels: [LLMModel] = defaultMLXModels + defaultLlamaCppModels

    static func customHuggingFaceModel(repository: String) -> LLMModel {
        let normalizedRepository = repository.trimmingCharacters(in: .whitespacesAndNewlines)
        let slug = normalizedRepository.split(separator: "/").last.map(String.init) ?? normalizedRepository
        let displayName = slug
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")

        return LLMModel(
            id: "hf-\(normalizedRepository.stableModelIDComponent)",
            displayName: displayName,
            repository: normalizedRepository,
            isRecommendedForCoding: normalizedRepository.lowercased().isCodingModelRepository
        )
    }

    static func customLlamaCppModel(name: String, localPath: String? = nil) -> LLMModel {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)

        return LLMModel(
            id: "llamacpp-\(trimmedName.stableModelIDComponent)",
            displayName: trimmedName.displayModelName,
            provider: .llamaCpp,
            repository: trimmedName,
            localPath: localPath,
            isDownloaded: localPath != nil,
            isRecommendedForCoding: trimmedName.lowercased().isCodingModelRepository
        )
    }
}

nonisolated enum LLMModelCatalog {
    private static let customModelsStorageKey = "mayu.customHuggingFaceModels.v1"

    static var allModels: [LLMModel] {
        mergedModels(
            defaults: LLMModel.defaultManagedModels,
            custom: customModels() + APIProviderCatalog.allModels
        )
    }

    static func customModels() -> [LLMModel] {
        guard let data = AppEnvironment.defaults.data(forKey: customModelsStorageKey),
              let models = try? JSONDecoder().decode([LLMModel].self, from: data) else {
            return []
        }

        return models
    }

    /// Keeps retired built-in models that are on this Mac in the library, as added models.
    /// Without this, they'd disappear from the list while their files still took up space.
    /// Safe to run on every launch: it only adds what's downloaded and not already there.
    ///
    /// - Parameter isDownloaded: Whether a model's files are on this Mac.
    static func keepDownloadedRetiredModels(isDownloaded: (LLMModel) -> Bool) {
        var custom = customModels()
        let missing = LLMModel.retiredManagedModels.filter { retired in
            !custom.contains { $0.id == retired.id } && isDownloaded(retired)
        }

        guard !missing.isEmpty else {
            return
        }

        custom.append(contentsOf: missing)
        saveCustomModels(custom)
    }

    static func saveCustomModels(_ models: [LLMModel]) {
        guard let data = try? JSONEncoder().encode(models) else {
            return
        }

        AppEnvironment.defaults.set(data, forKey: customModelsStorageKey)
    }

    static func repository(fromHuggingFaceInput input: String) throws -> String {
        let trimmedInput = input.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedInput.isEmpty else {
            throw HuggingFaceModelReferenceError.emptyInput
        }

        if let repository = repositoryFromURL(trimmedInput) {
            return repository
        }

        if isRepositoryID(trimmedInput) {
            return normalizedRepository(trimmedInput)
        }

        throw HuggingFaceModelReferenceError.invalidInput
    }

    static func mergedModels(defaults: [LLMModel], custom: [LLMModel]) -> [LLMModel] {
        var seenIDs = Set<String>()
        var merged: [LLMModel] = []

        for model in defaults + custom where seenIDs.insert(model.id).inserted {
            merged.append(model)
        }

        return merged
    }

    private static func repositoryFromURL(_ input: String) -> String? {
        let rawURL = input.contains("://") ? input : "https://\(input)"

        guard let components = URLComponents(string: rawURL),
              let host = components.host?.lowercased(),
              host == "huggingface.co" || host == "www.huggingface.co" || host == "hf.co" else {
            return nil
        }

        var pathComponents = components.path
            .split(separator: "/")
            .map(String.init)

        if pathComponents.first == "api", pathComponents.dropFirst().first == "models" {
            pathComponents.removeFirst(2)
        }

        guard pathComponents.count >= 2 else {
            return nil
        }

        let owner = pathComponents[0]
        let model = pathComponents[1]
        return normalizedRepository("\(owner)/\(model)")
    }

    private static func isRepositoryID(_ input: String) -> Bool {
        let components = input.split(separator: "/")
        guard components.count == 2 else {
            return false
        }

        return components.allSatisfy { component in
            !component.isEmpty && !component.contains(" ") && !component.contains(":")
        }
    }

    private static func normalizedRepository(_ repository: String) -> String {
        repository
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}

nonisolated enum HuggingFaceModelReferenceError: LocalizedError {
    case emptyInput
    case invalidInput

    var errorDescription: String? {
        switch self {
        case .emptyInput:
            return "Paste a Hugging Face model URL or repository id."
        case .invalidInput:
            return "Use a Hugging Face model URL like https://huggingface.co/mlx-community/Qwen3.5-9B-4bit."
        }
    }
}

private nonisolated extension String {
    var stableModelIDComponent: String {
        lowercased()
            .map { character -> Character in
                character.isLetter || character.isNumber ? character : "-"
            }
            .reduce(into: "") { partialResult, character in
                if character == "-", partialResult.last == "-" {
                    return
                }

                partialResult.append(character)
            }
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    var isCodingModelRepository: Bool {
        contains("coder") ||
        contains("code") ||
        contains("codestral") ||
        contains("starcoder") ||
        contains("deepseek-coder")
    }

    var displayModelName: String {
        split(separator: "/").last.map(String.init) ?? self
    }
}
