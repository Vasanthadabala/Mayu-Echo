import Foundation

/// How much a model on this Mac can keep in mind at once, chosen in Settings › Context. Auto
/// picks the most that fits in memory, up to 32K. A size chosen by hand is used as it is,
/// even if it might not fit, since the person chose it.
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

    /// What the choice means for the models downloaded on this Mac, shown under the picker.
    /// Nil if there's nothing worth saying.
    static func note(for models: [LLMModel], chosen: Int?, physicalMemory: UInt64) -> String? {
        let local = models.filter { $0.provider != .api && $0.isDownloaded }

        guard let chosen else {
            guard !local.isEmpty else {
                return nil
            }

            let sizes = local.map { model in
                "\(model.displayName) \(label(model.workingContextLength(physicalMemory: physicalMemory, chosen: nil)))"
            }
            return "On this Mac, Auto gives \(sizes.formatted(.list(type: .and)))."
        }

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
