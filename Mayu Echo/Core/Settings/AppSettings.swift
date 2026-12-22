import Foundation
import Combine
import SwiftUI

enum AppColorScheme: String, CaseIterable, Identifiable {
    case system = "System"
    case dark = "Dark"
    case light = "Light"

    var id: String {
        rawValue
    }

    var swiftUIColorScheme: ColorScheme? {
        switch self {
        case .system:
            return nil
        case .dark:
            return .dark
        case .light:
            return .light
        }
    }
}

@MainActor
final class AppSettings: ObservableObject {
    private enum Key {
        static let preferredProvider = "mayu.settings.preferredProvider.v1"
        static let selectedModelID = "mayu.settings.selectedModelID.v1"
        static let generationOptions = "mayu.settings.generationOptions.v1"
        static let hasUpdatedReplyLimits = "mayu.settings.hasUpdatedReplyLimits.v1"
        static let autoLoadSelectedModel = "mayu.settings.autoLoadSelectedModel.v1"
        static let keepModelLoaded = "mayu.settings.keepModelLoaded.v1"
        static let preferDownloadedModels = "mayu.settings.preferDownloadedModels.v1"
        static let confirmBeforeDownloads = "mayu.settings.confirmBeforeDownloads.v1"
        static let includeProjectContext = "mayu.settings.includeProjectContext.v1"
        static let contextTokenBudget = "mayu.settings.contextTokenBudget.v1"
        static let includeGitChanges = "mayu.settings.includeGitChanges.v1"
        static let allowTerminalCommands = "mayu.settings.allowTerminalCommands.v1"
        static let allowWebAccess = "mayu.settings.allowWebAccess.v1"
        static let requireTerminalConfirmation = "mayu.settings.requireTerminalConfirmation.v1"
        static let agentMode = "mayu.settings.agentMode.v1"
        static let verifyEditsByBuilding = "mayu.settings.verifyEditsByBuilding.v1"
        static let commandAllowlist = "mayu.settings.commandAllowlist.v1"
        static let userRules = "mayu.settings.userRules.v1"
        static let notifyWhenFinished = "mayu.settings.notifyWhenFinished.v1"
        static let showNotifications = "mayu.settings.showNotifications.v1"
        static let playSoundWhenDone = "mayu.settings.playSoundWhenDone.v1"
        static let colorScheme = "mayu.settings.colorScheme.v1"
        static let recentModels = "mayu.settings.recentModels.v1"
        static let localContextSize = LocalContextSize.key
        static let autoCompact = "mayu.settings.autoCompact.v1"
        static let allowParallelAgents = "mayu.settings.allowParallelAgents.v1"
        static let suggestCode = "mayu.settings.suggestCode.v1"
    }

    private let defaults: UserDefaults

    @Published var preferredProvider: LLMModel.Provider {
        didSet {
            defaults.set(preferredProvider.rawValue, forKey: Key.preferredProvider)
        }
    }

    @Published var selectedModelID: LLMModel.ID? {
        didSet {
            defaults.set(selectedModelID, forKey: Key.selectedModelID)

            if let selectedModelID, selectedModelID != oldValue {
                recentModels = RecentModels.using(selectedModelID, in: recentModels)
            }
        }
    }

    /// The models at the top of the model menu, in the order they keep there.
    @Published private(set) var recentModels: [RecentModels.Entry] {
        didSet {
            if let data = try? JSONEncoder().encode(recentModels) {
                defaults.set(data, forKey: Key.recentModels)
            }
        }
    }

    @Published var generationOptions: LLMGenerationOptions {
        didSet {
            saveGenerationOptions()
        }
    }

    @Published var autoLoadSelectedModel: Bool {
        didSet {
            defaults.set(autoLoadSelectedModel, forKey: Key.autoLoadSelectedModel)
        }
    }

    @Published var keepModelLoaded: Bool {
        didSet {
            defaults.set(keepModelLoaded, forKey: Key.keepModelLoaded)
        }
    }

    @Published var preferDownloadedModels: Bool {
        didSet {
            defaults.set(preferDownloadedModels, forKey: Key.preferDownloadedModels)
        }
    }

    @Published var confirmBeforeDownloads: Bool {
        didSet {
            defaults.set(confirmBeforeDownloads, forKey: Key.confirmBeforeDownloads)
        }
    }

    @Published var includeProjectContext: Bool {
        didSet {
            defaults.set(includeProjectContext, forKey: Key.includeProjectContext)
        }
    }

    /// Whether the agent may run helper agents at the same time for big jobs.
    @Published var allowParallelAgents: Bool {
        didSet {
            defaults.set(allowParallelAgents, forKey: Key.allowParallelAgents)
        }
    }

    /// Whether the file editor suggests what to type next, accepted with Tab.
    @Published var suggestCode: Bool {
        didSet {
            defaults.set(suggestCode, forKey: Key.suggestCode)
        }
    }

    /// Whether to summarize earlier messages when a chat nearly fills the context window.
    @Published var autoCompact: Bool {
        didSet {
            defaults.set(autoCompact, forKey: Key.autoCompact)
        }
    }

    /// The context window for models on this Mac, or nil for Auto.
    @Published var localContextSize: Int? {
        didSet {
            if let localContextSize {
                defaults.set(localContextSize, forKey: Key.localContextSize)
            } else {
                defaults.removeObject(forKey: Key.localContextSize)
            }
        }
    }

    /// The sizes the project overview can be, in tokens.
    static let projectOverviewSizes = [8_192, 16_384, 32_768, 65_536]
    /// Enough for most projects' files and rules. It's sent with every message, so a bigger
    /// one costs more on API models, and on a 32K model on this Mac it leaves the chat room.
    static let defaultProjectOverviewSize = 16_384

    /// The size on offer closest to `tokens`. Older versions let it be any multiple of 4,096.
    static func projectOverviewSize(near tokens: Int) -> Int {
        projectOverviewSizes.min { first, second in
            let firstGap = abs(first - tokens)
            let secondGap = abs(second - tokens)
            return firstGap != secondGap ? firstGap < secondGap : first > second
        } ?? defaultProjectOverviewSize
    }

    /// The most the project overview (its files, rules and Git status) can take, in tokens.
    @Published var contextTokenBudget: Int {
        didSet {
            defaults.set(contextTokenBudget, forKey: Key.contextTokenBudget)
        }
    }

    @Published var includeGitChanges: Bool {
        didSet {
            defaults.set(includeGitChanges, forKey: Key.includeGitChanges)
        }
    }

    /// Lets models search the web and open pages.
    @Published var allowWebAccess: Bool {
        didSet {
            defaults.set(allowWebAccess, forKey: Key.allowWebAccess)
        }
    }

    @Published var allowTerminalCommands: Bool {
        didSet {
            defaults.set(allowTerminalCommands, forKey: Key.allowTerminalCommands)
        }
    }

    @Published var requireTerminalConfirmation: Bool {
        didSet {
            defaults.set(requireTerminalConfirmation, forKey: Key.requireTerminalConfirmation)
        }
    }

    /// Commands the agent may run without asking. Each entry matches from the start of a
    /// command, one whole word at a time (see `CommandPolicy`).
    @Published var commandAllowlist: [String] {
        didSet {
            defaults.set(commandAllowlist, forKey: Key.commandAllowlist)
        }
    }

    /// Instructions added to every chat.
    @Published var userRules: String {
        didSet {
            defaults.set(userRules, forKey: Key.userRules)
        }
    }

    /// Bounce the Dock icon when the agent finishes or needs approval in the background.
    @Published var notifyWhenFinished: Bool {
        didSet {
            defaults.set(notifyWhenFinished, forKey: Key.notifyWhenFinished)
        }
    }

    /// A macOS notification when a reply is ready or needs approval, while the app is in
    /// the background.
    @Published var showNotifications: Bool {
        didSet {
            defaults.set(showNotifications, forKey: Key.showNotifications)
        }
    }

    @Published var playSoundWhenDone: Bool {
        didSet {
            defaults.set(playSoundWhenDone, forKey: Key.playSoundWhenDone)
        }
    }

    /// How autonomously the agent applies file edits and runs terminal commands.
    @Published var agentMode: AgentMode {
        didSet {
            defaults.set(agentMode.rawValue, forKey: Key.agentMode)
        }
    }

    /// Whether the agent is told to build/test after editing and fix what it broke.
    @Published var verifyEditsByBuilding: Bool {
        didSet {
            defaults.set(verifyEditsByBuilding, forKey: Key.verifyEditsByBuilding)
        }
    }

    @Published var colorScheme: AppColorScheme {
        didSet {
            defaults.set(colorScheme.rawValue, forKey: Key.colorScheme)
        }
    }

    /// The reply limit each level used to set.
    private static let previousReplyLimits: [LLMGenerationOptions.Intelligence: Int] = [
        .low: 1_024, .medium: 4_096, .high: 8_192, .max: 12_288
    ]

    /// Replaces a saved reply limit with its level's new one, unless the user chose their own.
    /// This only happens once, so they can still choose an old value later.
    private static func updatingReplyLimit(
        in options: LLMGenerationOptions,
        defaults: UserDefaults
    ) -> LLMGenerationOptions {
        guard !defaults.bool(forKey: Key.hasUpdatedReplyLimits) else {
            return options
        }

        defaults.set(true, forKey: Key.hasUpdatedReplyLimits)

        guard options.maxTokens == previousReplyLimits[options.intelligence] else {
            return options
        }

        var updated = options
        updated.maxTokens = options.intelligence.generationPreset.maxTokens

        if let data = try? JSONEncoder().encode(updated) {
            defaults.set(data, forKey: Key.generationOptions)
        }

        return updated
    }

    init(defaults: UserDefaults = AppEnvironment.defaults) {
        self.defaults = defaults

        if let providerValue = defaults.string(forKey: Key.preferredProvider),
           let provider = LLMModel.Provider(rawValue: providerValue) {
            preferredProvider = provider
        } else {
            preferredProvider = .mlx
        }

        let savedModelID = defaults.string(forKey: Key.selectedModelID)
        selectedModelID = savedModelID
        recentModels = defaults.data(forKey: Key.recentModels)
            .flatMap { try? JSONDecoder().decode([RecentModels.Entry].self, from: $0) }
            ?? savedModelID.map { [RecentModels.Entry(id: $0, lastUsed: Date())] }
            ?? []

        if let data = defaults.data(forKey: Key.generationOptions),
           let options = try? JSONDecoder().decode(LLMGenerationOptions.self, from: data) {
            generationOptions = Self.updatingReplyLimit(in: options, defaults: defaults)
        } else {
            generationOptions = LLMGenerationOptions()
            defaults.set(true, forKey: Key.hasUpdatedReplyLimits)
        }

        autoLoadSelectedModel = defaults.object(forKey: Key.autoLoadSelectedModel) as? Bool ?? true
        keepModelLoaded = defaults.object(forKey: Key.keepModelLoaded) as? Bool ?? true
        preferDownloadedModels = defaults.object(forKey: Key.preferDownloadedModels) as? Bool ?? true
        confirmBeforeDownloads = defaults.object(forKey: Key.confirmBeforeDownloads) as? Bool ?? true
        includeProjectContext = defaults.object(forKey: Key.includeProjectContext) as? Bool ?? true
        contextTokenBudget = defaults.object(forKey: Key.contextTokenBudget).flatMap { $0 as? Int }.map(Self.projectOverviewSize(near:))
            ?? Self.defaultProjectOverviewSize
        localContextSize = LocalContextSize.chosen(in: defaults)
        autoCompact = defaults.object(forKey: Key.autoCompact) as? Bool ?? true
        allowParallelAgents = defaults.object(forKey: Key.allowParallelAgents) as? Bool ?? true
        suggestCode = defaults.object(forKey: Key.suggestCode) as? Bool ?? true
        includeGitChanges = defaults.object(forKey: Key.includeGitChanges) as? Bool ?? true
        allowTerminalCommands = defaults.object(forKey: Key.allowTerminalCommands) as? Bool ?? true
        allowWebAccess = defaults.object(forKey: Key.allowWebAccess) as? Bool ?? true
        requireTerminalConfirmation = defaults.object(forKey: Key.requireTerminalConfirmation) as? Bool ?? true
        commandAllowlist = defaults.stringArray(forKey: Key.commandAllowlist) ?? []
        userRules = defaults.string(forKey: Key.userRules) ?? ""
        notifyWhenFinished = defaults.object(forKey: Key.notifyWhenFinished) as? Bool ?? true
        showNotifications = defaults.object(forKey: Key.showNotifications) as? Bool ?? false
        playSoundWhenDone = defaults.object(forKey: Key.playSoundWhenDone) as? Bool ?? false
        agentMode = defaults.string(forKey: Key.agentMode).flatMap(AgentMode.init(rawValue:)) ?? .manual
        verifyEditsByBuilding = defaults.object(forKey: Key.verifyEditsByBuilding) as? Bool ?? true
        colorScheme = defaults.string(forKey: Key.colorScheme).flatMap(AppColorScheme.init(rawValue:)) ?? .system
    }

    func selectProvider(_ provider: LLMModel.Provider, availableModels: [LLMModel]) {
        preferredProvider = provider

        // Resolve the *exact* current selection (not the provider-based fallback, which
        // would already match `provider` now that it's set and hide a stale selection).
        let currentModel = selectedModelID.flatMap { id in
            availableModels.first { $0.id == id }
        }

        guard currentModel?.provider != provider else {
            return
        }

        // One that's ready to use, if there is one.
        let offered = availableModels.filter { $0.provider == provider }
        selectedModelID = (offered.first(where: \.isDownloaded) ?? offered.first)?.id
    }

    func allowCommand(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)

        if !trimmed.isEmpty, !commandAllowlist.contains(trimmed) {
            commandAllowlist.append(trimmed)
        }
    }

    func selectModel(_ model: LLMModel) {
        preferredProvider = model.provider
        selectedModelID = model.id
    }

    /// The models at the top of the model menu, from the ones that are ready.
    func quickModels(from models: [LLMModel]) -> [LLMModel] {
        RecentModels.quickModels(recents: recentModels, ready: models)
    }

    func selectedModel(in models: [LLMModel]) -> LLMModel? {
        if let selectedModelID, let model = models.model(savedAs: selectedModelID) {
            return model
        }

        // Only fall back within the active provider. Never cross to another provider's
        // first model — doing so would flip `preferredProvider` and bounce an engine that
        // simply has no models available (e.g. API with no connection configured).
        let offered = models.filter { $0.provider == preferredProvider }
        return offered.first(where: \.isDownloaded) ?? offered.first
    }

    private func saveGenerationOptions() {
        guard let data = try? JSONEncoder().encode(generationOptions) else {
            return
        }

        defaults.set(data, forKey: Key.generationOptions)
    }
}

/// The few models at the top of the model menu, so switching between favourites takes one
/// click or a number key. Each keeps its place, so its number doesn't change: a new model
/// takes the place of the one used longest ago.
nonisolated enum RecentModels {
    static let limit = 4

    struct Entry: Codable, Hashable, Sendable {
        let id: LLMModel.ID
        var lastUsed: Date
    }

    static func using(_ id: LLMModel.ID, in entries: [Entry], at date: Date = Date()) -> [Entry] {
        var entries = entries

        if let index = entries.firstIndex(where: { $0.id == id }) {
            entries[index].lastUsed = date
        } else if entries.count < limit {
            entries.append(Entry(id: id, lastUsed: date))
        } else if let oldest = entries.indices.min(by: { entries[$0].lastUsed < entries[$1].lastUsed }) {
            entries[oldest] = Entry(id: id, lastUsed: date)
        }

        return entries
    }

    /// The recent models that are ready, topped up with other ready models so the list is
    /// full from the start.
    static func quickModels(recents: [Entry], ready: [LLMModel]) -> [LLMModel] {
        let byID = Dictionary(ready.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var models = recents.compactMap { byID[$0.id] }

        for model in ready where models.count < limit && !models.contains(where: { $0.id == model.id }) {
            models.append(model)
        }

        return models
    }
}
