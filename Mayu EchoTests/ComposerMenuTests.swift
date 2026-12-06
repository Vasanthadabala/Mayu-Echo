import AppKit
import Foundation
import Testing
@testable import Mayu_Echo

@MainActor
struct ComposerMenuTests {
    private func model(_ id: String, provider: LLMModel.Provider = .api) -> LLMModel {
        LLMModel(id: id, displayName: id.capitalized, provider: provider, repository: id, isDownloaded: true)
    }

    private let noActions = ModelMenuBuilder.Actions(choose: { _ in }, setIntelligence: { _ in }, manageModels: {})

    // MARK: - Recent models

    @Test func recentModelsKeepTheirPlaces() {
        let start = Date(timeIntervalSince1970: 0)
        var recents: [RecentModels.Entry] = []

        for (offset, id) in ["a", "b", "c", "d"].enumerated() {
            recents = RecentModels.using(id, in: recents, at: start + Double(offset))
        }

        // Using one again doesn't move it.
        recents = RecentModels.using("a", in: recents, at: start + 10)
        #expect(recents.map(\.id) == ["a", "b", "c", "d"])

        // A new one takes the place of the one used longest ago, which is now b.
        recents = RecentModels.using("e", in: recents, at: start + 11)
        #expect(recents.map(\.id) == ["a", "e", "c", "d"])
    }

    @Test func quickModelsSkipModelsThatArentReadyAndFillUp() {
        let ready = ["a", "b", "c", "d", "e"].map { model($0) }
        let recents = ["gone", "c"].map { RecentModels.Entry(id: $0, lastUsed: Date()) }

        #expect(RecentModels.quickModels(recents: recents, ready: ready).map(\.id) == ["c", "a", "b", "d"])
        #expect(RecentModels.quickModels(recents: [], ready: Array(ready.prefix(2))).map(\.id) == ["a", "b"])
    }

    @Test func choosingAModelRemembersIt() throws {
        let defaults = try #require(UserDefaults(suiteName: "ComposerMenuTests.\(UUID().uuidString)"))
        let settings = AppSettings(defaults: defaults)
        settings.selectModel(model("x"))
        settings.selectModel(model("y"))

        #expect(settings.recentModels.map(\.id) == ["x", "y"])
        #expect(AppSettings(defaults: defaults).recentModels.map(\.id) == ["x", "y"])
    }

    // MARK: - Model menu

    @Test func modelMenuListsRecentModelsWithNumberKeys() throws {
        let quick = ["a", "b", "c"].map { model($0) }
        let others = [model("local", provider: .mlx), model("d")]
        let menu = ModelMenuBuilder.make(
            selectedID: "b",
            quickModels: quick,
            readyModels: quick + others,
            intelligence: .high,
            groupName: { $0.provider == .api ? "OpenRouter" : "On this Mac" },
            actions: noActions
        )

        let items = menu.items
        #expect(items.prefix(3).map(\.title) == ["A", "B", "C"])
        #expect(items.prefix(3).map(\.keyEquivalent) == ["1", "2", "3"])
        #expect(items.prefix(3).allSatisfy { $0.keyEquivalentModifierMask.isEmpty })
        #expect(items.prefix(3).map(\.state) == [.off, .on, .off])

        let intelligence = try #require(menu.item(withTitle: "Intelligence"))
        #expect(intelligence.badge?.stringValue == "High")

        let more = try #require(menu.item(withTitle: "More models")?.submenu)
        let titles = more.items.filter { !$0.isSeparatorItem }.map(\.title)
        #expect(titles == ["On this Mac", "Local", "OpenRouter", "D"])
        #expect(menu.items.last?.title == "Manage Models…")
    }

    @Test func modelMenuLeavesOutMoreModelsWhenAllAreListed() {
        let quick = ["a", "b"].map { model($0) }
        let menu = ModelMenuBuilder.make(
            selectedID: "a",
            quickModels: quick,
            readyModels: quick,
            intelligence: .medium,
            actions: noActions
        )

        #expect(menu.item(withTitle: "More models") == nil)
    }

    @Test func intelligenceMenuExplainsTheLevels() throws {
        var chosen: LLMGenerationOptions.Intelligence?
        let menu = ModelMenuBuilder.intelligenceMenu(selection: .high) { chosen = $0 }

        // A note, then every level.
        #expect(menu.items.first?.view != nil)
        let levels = Array(menu.items.dropFirst())
        // Medium and Max end with their badge.
        let names = levels.map { $0.title.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\u{FFFC}"))) }
        #expect(names == ["Low", "Medium", "High", "Max"])
        #expect(levels.map(\.state) == [.off, .off, .on, .off])
        #expect(levels[1].attributedTitle?.string.hasPrefix("Medium") == true)
        #expect(levels[1].attributedTitle?.containsAttachments == true)
        #expect(levels[3].attributedTitle?.containsAttachments == true)
        #expect(levels[2].attributedTitle == nil)

        let low = try #require(levels.first as? ActionMenuItem)
        _ = low.target?.perform(low.action)
        #expect(chosen == .low)
    }

    @Test func fourLevelsWithTheirReplyLimits() throws {
        #expect(LLMGenerationOptions.Intelligence.allCases.map(\.rawValue) == ["Low", "Medium", "High", "Max"])
        #expect(LLMGenerationOptions.Intelligence.allCases.map(\.generationPreset.maxTokens) == [8_192, 32_768, 65_536, 128_000])

        // Extra, from older versions, opens as High.
        let saved = try JSONDecoder().decode(LLMGenerationOptions.self, from: Data(#"{"temperature":0.16,"topP":0.91,"maxTokens":98304,"repetitionPenalty":1.045,"intelligence":"Extra"}"#.utf8))
        #expect(saved.intelligence == .high)

        let limits = LLMGenerationOptions.Intelligence.allCases.map(\.generationPreset.maxTokens)
        #expect(limits == limits.sorted())
    }

    @Test func levelNotesFollowTheKindOfModel() {
        let levels = LLMGenerationOptions.Intelligence.allCases

        // Gemini's thinking stops at high, so Max says so and isn't marked as costly.
        #expect(IntelligenceNotes.note(for: .max, family: .gemini) == "Same as High on Gemini")
        #expect(!IntelligenceNotes.isCostly(.max, family: .gemini))
        #expect(IntelligenceNotes.isCostly(.max, family: .api))

        // MLX models only think from High up.
        #expect(IntelligenceNotes.note(for: .low, family: .local) == "No thinking")
        #expect(IntelligenceNotes.note(for: .high, family: .local) == "Thinks first")

        // GGUF models only change how long replies can be, so there's nothing to say.
        #expect(levels.allSatisfy { IntelligenceNotes.note(for: $0, family: .gguf) == nil })

        // No reply sizes in the notes.
        for family in [IntelligenceNotes.Family.local, .gemini, .api] {
            #expect(levels.allSatisfy { IntelligenceNotes.note(for: $0, family: family)?.contains("K") == false })
        }

        #expect(IntelligenceNotes.family(of: model("m", provider: .mlx), isGoogleGemini: false) == .local)
        #expect(IntelligenceNotes.family(of: model("g", provider: .llamaCpp), isGoogleGemini: false) == .gguf)
        #expect(IntelligenceNotes.family(of: model("x"), isGoogleGemini: true) == .gemini)
        #expect(IntelligenceNotes.family(of: model("x"), isGoogleGemini: false) == .api)
    }

    @Test func intelligenceMenuShowsNotesForTheModel() {
        let menu = ModelMenuBuilder.intelligenceMenu(selection: .medium, family: .gemini) { _ in }
        let levels = Array(menu.items.dropFirst())

        #expect(levels.map(\.subtitle) == LLMGenerationOptions.Intelligence.allCases.map { IntelligenceNotes.note(for: $0, family: .gemini) })
        // No cost badge on Gemini's Max, since it costs the same as High.
        #expect(levels[3].attributedTitle == nil)
    }

    // MARK: - Mode menu

    @Test func modeMenuShowsWhatEachModeDoes() throws {
        var chosen: AgentMode?
        let menu = ModeMenuBuilder.make(selection: .auto, choose: { chosen = $0 }, openSettings: {})

        #expect(menu.items.first?.isSectionHeader == true)
        let modes = menu.items.filter { $0 is ActionMenuItem && !$0.title.hasSuffix("…") }
        #expect(modes.map(\.title) == AgentMode.allCases.map(\.title))
        #expect(modes.map(\.subtitle) == AgentMode.allCases.map(\.subtitle))
        #expect(modes.map(\.keyEquivalent) == ["1", "2", "3", "4", "5"])
        #expect(modes.map(\.state) == AgentMode.allCases.map { $0 == .auto ? .on : .off })

        let plan = try #require(modes[1] as? ActionMenuItem)
        _ = plan.target?.perform(plan.action)
        #expect(chosen == .plan)
        #expect(menu.items.last?.title == "Command Approval Settings…")
    }
}
