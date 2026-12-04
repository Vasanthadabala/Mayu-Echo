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
        static let requireTerminalConfirmation = "mayu.settings.requireTerminalConfirmation.v1"
        static let agentMode = "mayu.settings.agentMode.v1"
        static let verifyEditsByBuilding = "mayu.settings.verifyEditsByBuilding.v1"
        static let commandAllowlist = "mayu.settings.commandAllowlist.v1"
        static let userRules = "mayu.settings.userRules.v1"
        static let notifyWhenFinished = "mayu.settings.notifyWhenFinished.v1"
        static let colorScheme = "mayu.settings.colorScheme.v1"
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
        .low: 1_024, .medium: 4_096, .high: 8_192, .extraHigh: 12_288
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

        selectedModelID = defaults.string(forKey: Key.selectedModelID)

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
        contextTokenBudget = defaults.object(forKey: Key.contextTokenBudget) as? Int ?? 32_768
        includeGitChanges = defaults.object(forKey: Key.includeGitChanges) as? Bool ?? true
        allowTerminalCommands = defaults.object(forKey: Key.allowTerminalCommands) as? Bool ?? true
        requireTerminalConfirmation = defaults.object(forKey: Key.requireTerminalConfirmation) as? Bool ?? true
        commandAllowlist = defaults.stringArray(forKey: Key.commandAllowlist) ?? []
        userRules = defaults.string(forKey: Key.userRules) ?? ""
        notifyWhenFinished = defaults.object(forKey: Key.notifyWhenFinished) as? Bool ?? true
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

        selectedModelID = availableModels.first { $0.provider == provider }?.id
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

    func selectedModel(in models: [LLMModel]) -> LLMModel? {
        if let selectedModelID,
           let model = models.first(where: { $0.id == selectedModelID }) {
            return model
        }

        // Only fall back within the active provider. Never cross to another provider's
        // first model — doing so would flip `preferredProvider` and bounce an engine that
        // simply has no models available (e.g. API with no connection configured).
        return models.first { $0.provider == preferredProvider }
    }

    private func saveGenerationOptions() {
        guard let data = try? JSONEncoder().encode(generationOptions) else {
            return
        }

        defaults.set(data, forKey: Key.generationOptions)
    }
}
