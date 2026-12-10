import Foundation

/// How much a model on this Mac can keep in mind at once, chosen in Settings › Context. Auto
/// uses the most the model supports and memory allows, up to 32K (16K for GGUF models): a
/// bigger window makes every reply slower to start. A size chosen by hand is used as it is,
/// up to what the model supports, even if it might not fit, since the person chose it.
nonisolated enum LocalContextSize {
    static let key = "mayu.settings.localContextSize.v1"
    static let choices = [8_192, 16_384, 32_768, 65_536, 131_072]

    /// The size chosen in Settings, or nil for Auto.
    static var chosen: Int? {
        chosen(in: AppEnvironment.defaults)
    }

    static func chosen(in defaults: UserDefaults) -> Int? {
        let value = defaults.integer(forKey: key)
        return choices.contains(value) ? value : nil
    }

    /// "8K", "128K".
    static func label(_ size: Int) -> String {
        "\(size / 1_024)K"
    }

    /// A warning about a size chosen by hand, shown under the picker. Nil for Auto, which
    /// always fits, and when there's nothing to warn about.
    static func note(for models: [LLMModel], chosen: Int?, physicalMemory: UInt64) -> String? {
        guard let chosen else {
            return nil
        }

        let local = models.filter { $0.provider != .api && $0.isDownloaded }
        var sentences: [String] = []
        let tooBig = local.filter { model in
            let size = model.workingContextLength(physicalMemory: physicalMemory, chosen: chosen)
            return model.memory?.fits(contextLength: size, physicalMemory: physicalMemory) == false
        }

        if !tooBig.isEmpty {
            let names = tooBig.map(\.displayName).formatted(.list(type: .and))
            sentences.append("\(names) may not fit in this Mac’s memory at \(label(chosen)), so replies could slow down or fail.")
        }

        if chosen > 32_768 {
            sentences.append("Bigger windows take longer to read before each reply.")
        }

        return sentences.isEmpty ? nil : sentences.joined(separator: " ")
    }
}
